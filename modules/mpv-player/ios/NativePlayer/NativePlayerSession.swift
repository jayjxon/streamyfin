import ExpoModulesCore
import UIKit
#if os(iOS) && !targetEnvironment(macCatalyst)
import GoogleCast
#endif

enum PlayerDismissReason: String {
	case closeButton
	case programmatic
	case playbackEnded
	case error
}

internal final class NoPresenterException: Exception, @unchecked Sendable {
	override var reason: String {
		"Could not find a view controller to present the native player from"
	}
}

/// One presentation lifecycle of the native player: owns the engine, the view
/// controller and the view model, and funnels every dismissal path through a
/// single teardown ordering (see dismiss(reason:completion:)).
final class NativePlayerSession {
	private(set) var engine: ChromeEngine
	/// The screen of a local engine; nil for one without, whose surface paths do not run.
	private var rendering: RenderingEngine? { engine as? RenderingEngine }
	let viewModel = PlayerViewModel()
	/// The engine the session was built with: the one the picture comes back to. Nil when that
	/// engine has no screen, where no hand-off starts.
	private let localEngine: ChromeEngine?
	/// The config the player was last given: the AirPlay hand-off and the return load from it.
	private var currentConfig: PlayerPresentConfigRecord?
	#if os(iOS) && !targetEnvironment(macCatalyst)
	/// The route the picture is on, while a hand-off is in flight or has committed.
	private var airPlay: AirPlayEngine?
	private let airPlayFollower = AirPlayFollower()
	/// The stream request this player last sent JS for a route. A request answers a route that
	/// was picked meanwhile, so its id, not its arrival, says whether it still belongs here.
	private var airPlayRequest = 0
	#endif

	private var viewController: NativePlayerViewController?
	private let emit: (String, [String: Any]) -> Void
	private let onTornDown: () -> Void
	private let presenterProvider: () -> UIViewController?
	private var isDismissing = false
	private var backgroundObserver: NSObjectProtocol?

	init(
		engine: ChromeEngine,
		emit: @escaping (String, [String: Any]) -> Void,
		onTornDown: @escaping () -> Void,
		presenterProvider: @escaping () -> UIViewController? = { nil }
	) {
		self.engine = engine
		self.localEngine = engine is RenderingEngine ? engine : nil
		self.emit = emit
		self.onTornDown = onTornDown
		self.presenterProvider = presenterProvider

		viewModel.engine = engine
		viewModel.emit = emit
		viewModel.onDismissRequested = { [weak self] reason in
			self?.dismiss(reason: reason)
		}
		engine.delegate = viewModel
		backgroundObserver = NotificationCenter.default.addObserver(
			forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
		) { [weak self] _ in self?.viewModel.syncPlayDidEnterBackground() }
	}

	deinit {
		if let backgroundObserver { NotificationCenter.default.removeObserver(backgroundObserver) }
	}

	// MARK: - Presentation

	func present(config: PlayerPresentConfigRecord, promise: Promise) throws {
		#if os(iOS) && !targetEnvironment(macCatalyst)
		OutputPickerPresenter.shared.dismissForPlayer()
		#endif
		guard let presenter = resolvePresenter() else {
			throw NoPresenterException()
		}

		try engine.start()

		viewModel.apply(config: config)
		#if os(iOS) && !targetEnvironment(macCatalyst)
		if viewModel.capabilities.cast { followCast() }
		#endif

		let vc = NativePlayerViewController(
			engine: engine,
			viewModel: viewModel,
			lockLandscape: config.ui.orientationLock == "landscape"
		)
		vc.modalPresentationStyle = .fullScreen
		vc.modalTransitionStyle = .crossDissolve
		#if os(iOS)
		vc.modalPresentationCapturesStatusBarAppearance = true
		#endif
		viewController = vc

		// Kick the stream load off immediately so it races the rotation wait
		// and the presentation fade instead of waiting for them.
		startStream(config: config)
		#if os(iOS) && !targetEnvironment(macCatalyst)
		// After the first stream: a hand-off reads the config this recorded, and a route already
		// picked before the player opened would otherwise be seen with nothing to load from.
		if viewModel.capabilities.cast { followAirPlay() }
		#endif

		presentAfterRotation(
			vc,
			from: presenter,
			waitingForLandscape: config.ui.orientationLock == "landscape",
			promise: promise
		)
	}

	#if os(iOS) && !targetEnvironment(macCatalyst)
	// The Cast button's glyph follows the receiver, and its sheet hands the video off: the sheet closes, then the view
	// model pauses here and asks JS to send the item. Remote opens the receiver's controls over the player, as the
	// app's sheet does.
	private func followCast() {
		viewModel.followCast()
		viewModel.onOutputSheetRequested = { [weak viewModel] anchor in
			guard let viewModel else { return }
			let presenter = OutputPickerPresenter.shared
			presenter.strings = OutputPickerStrings(viewModel.outputPickerStrings)
			presenter.present(
				anchor: anchor, playingHere: viewModel.metadata?.title, handOff: true,
				onHandOff: { [weak viewModel] in viewModel?.requestCastHandOff() }
			) {
				GCKCastContext.sharedInstance().presentDefaultExpandedMediaControls()
			}
		}
	}
	#endif

	// MARK: - AirPlay

	#if os(iOS) && !targetEnvironment(macCatalyst)
	/// Watches the app's audio session for the route the sheet's picker leaves the app on. AirPlay is
	/// not discovered the way a receiver is — no API lists routes — so this sees the route the player
	/// is on, and the picker stays the only way to choose one.
	private func followAirPlay() {
		airPlayFollower.onRoute = { [weak self] route in self?.handOffToAirPlay(route) }
		airPlayFollower.onRouteLost = { [weak self] in self?.airPlay?.routeLost() }
		airPlayFollower.start()
	}

	/// The route is there: the item is loaded into an AVPlayer that allows external playback. Only the
	/// picture arriving on the route commits the hand-off (AirPlayHandoff), and until then the local
	/// engine still plays, muted, so a route that carries the audio alone costs a pause in the sound
	/// and nothing else. A stream that needs request headers is never offered: AVPlayer cannot send
	/// them, and the route would open a stream the server refuses.
	private func handOffToAirPlay(_ route: String) {
		guard !isDismissing, airPlay == nil, !viewModel.isSyncPlayActive,
			let localEngine, let config = currentConfig,
			engine === localEngine,
			// Picture in picture is the phone's own picture: the route takes it away.
			rendering?.isPictureInPictureActive() != true,
			// A stream AVPlayer cannot open here may still be transcodeable, so the URL is not
			// this side's to decide. What is: the source has to be one JS can negotiate with a
			// server, and an offline download — an empty session — is not.
			config.stream.negotiableStream
		else { return }
		Logger.shared.log("AirPlay hand-off to \(route)", type: "Player")
		requestAirPlayStream(position: viewModel.position, autoplay: viewModel.isPlaying)
	}

	/// Asks JS for a stream the route can play, where the phone now is. The answer arrives as
	/// `startAirPlay` — an AVPlayer opens what the server negotiated for this profile (a direct
	/// play when the file fits, a transcode when it does not), so nothing here guesses codecs.
	private func requestAirPlayStream(position: Double, autoplay: Bool) {
		airPlayRequest += 1
		emit("onAirPlayStreamRequested", [
			"requestId": airPlayRequest, "positionSec": position, "autoplay": autoplay,
		])
	}

	/// JS answered with a stream: the engine takes the picture over. Another item while a route
	/// plays loads into the engine that holds it, so a next episode is one swap, not two.
	func startAirPlay(_ stream: StartAirPlayRecord) {
		guard !isDismissing, stream.requestId == airPlayRequest,
			let url = URL(string: stream.url), (stream.headers ?? [:]).isEmpty
		else { return }
		let config = VideoLoadConfig(
			url: url, headers: nil, startPosition: stream.startPositionSec,
			autoplay: stream.autoplay
		)
		if let airPlay {
			airPlay.loadVideo(config: config, force: true)
			return
		}
		guard let localEngine else { return }
		let airPlay = AirPlayEngine()
		airPlay.delegate = viewModel
		airPlay.onHandOffCommitted = { [weak self] engine in self?.commitAirPlay(engine) }
		airPlay.onHandOffRefused = { [weak self] engine, _ in self?.abandonAirPlay(engine) }
		airPlay.onRouteEnded = { [weak self] engine in self?.returnFromAirPlay(engine) }
		self.airPlay = airPlay
		viewModel.engine = airPlay
		viewController?.replaceEngine(airPlay)
		do {
			try airPlay.start()
		} catch {
			abandonAirPlay(airPlay)
			return
		}
		var metadata: [String: String] = [:]
		if let title = viewModel.metadata?.title { metadata["title"] = title }
		if let subtitle = viewModel.metadata?.subtitle { metadata["artist"] = subtitle }
		if !metadata.isEmpty { airPlay.setNowPlayingMetadata(metadata) }
		// Only this phone's output is muted: the route is about to carry the sound itself.
		localEngine.setMute(true)
		airPlay.loadVideo(config: config, force: true)
	}

	/// The picture is on the route: the local engine gives the decoder back. `destroy()` keeps the
	/// instance loadable for the return and leaves the audio session and the remote command targets
	/// alone — `shutdown()` would take the route down with it.
	private func commitAirPlay(_ engine: AirPlayEngine) {
		guard engine === airPlay else { return }
		localEngine?.pause()
		localEngine?.destroy()
	}

	/// The route took the audio alone, or the player could not start on it: the local engine comes
	/// back exactly where it was, since it never stopped.
	private func abandonAirPlay(_ engine: AirPlayEngine) {
		guard engine === airPlay else { return }
		airPlay = nil
		engine.onHandOffCommitted = nil
		engine.onHandOffRefused = nil
		engine.onRouteEnded = nil
		engine.destroy()
		guard let localEngine else { return }
		viewModel.engine = localEngine
		viewController?.replaceEngine(localEngine)
		localEngine.setMute(false)
		if viewModel.isPlaying { localEngine.play() }
	}

	/// The route went away: the picture comes back here where the route left it, paused when it was
	/// paused there.
	private func returnFromAirPlay(_ engine: AirPlayEngine) {
		guard engine === airPlay, let config = currentConfig else { return }
		let position = engine.getCurrentPosition()
		let wasPlaying = !engine.isPaused()
		airPlay = nil
		engine.onHandOffCommitted = nil
		engine.onHandOffRefused = nil
		engine.onRouteEnded = nil
		engine.destroy()
		guard let localEngine else { return }
		viewModel.engine = localEngine
		viewController?.replaceEngine(localEngine)
		localEngine.setMute(false)
		startStream(
			config: config, force: true, startPositionOverride: position,
			autoplayOverride: wasPlaying
		)
	}

	/// The player goes: the route's player lets go of the item, and the local engine a commit left
	/// idle is shut down with the session.
	private func stopAirPlay() {
		// A request on its way is no longer this player's: the answer is dropped.
		airPlayRequest += 1
		airPlayFollower.stop()
		guard let airPlay else { return }
		self.airPlay = nil
		airPlay.destroy()
		if let localEngine, !(engine === localEngine) { localEngine.shutdown() }
	}
	#endif

	/// The JS coordinator locks the window to landscape (expo-screen-orientation)
	/// right before calling present, which starts rotating the whole app.
	/// Presenting while that rotation is in flight makes UIKit run a second
	/// rotation pass for the incoming landscape-only VC (a visible double
	/// rotate) and can leave the overlay laid out with portrait safe-area
	/// insets (top bar sitting too low). Wait until the scene reports
	/// landscape, then one extra beat for the rotation animation to finish,
	/// and present into a settled window.
	private func presentAfterRotation(
		_ vc: NativePlayerViewController,
		from presenter: UIViewController,
		waitingForLandscape: Bool,
		promise: Promise
	) {
		#if os(tvOS)
		// No interface orientation on tvOS — present immediately.
		presenter.present(vc, animated: true) {
			promise.resolve()
		}
		#else
		guard waitingForLandscape, presenter.view.window?.windowScene != nil,
			!SceneGeometry.interfaceOrientation(for: presenter.view).isLandscape
		else {
			presenter.present(vc, animated: true) {
				promise.resolve()
			}
			return
		}

		// ~1.5s at 30Hz before giving up and presenting anyway (the VC's own
		// landscape mask then rotates as part of the presentation, as before).
		var attemptsLeft = 45
		func poll() {
			if SceneGeometry.interfaceOrientation(for: presenter.view).isLandscape || attemptsLeft <= 0 {
				// interfaceOrientation flips at the START of the rotation
				// animation — the beat lets the animation land first.
				DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
					// The session can die during the wait (load error, app
					// reload) — presenting then would put a zombie player over
					// a shut-down engine.
					guard let self, !self.isDismissing, self.viewController === vc else {
						promise.resolve()
						return
					}
					presenter.present(vc, animated: true) {
						promise.resolve()
					}
				}
			} else {
				attemptsLeft -= 1
				DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 30.0) {
					poll()
				}
			}
		}
		poll()
		#endif
	}

	/// In-place stream swap while presented: track/bitrate re-negotiation and
	/// episode changes. The renderer replaces the current file on the live mpv
	/// handle — no destroy/restart dance is needed on this path.
	func load(config: PlayerPresentConfigRecord) {
		viewModel.prepareForReload()
		viewModel.apply(config: config)
		currentConfig = config
		#if os(iOS) && !targetEnvironment(macCatalyst)
		if airPlay != nil {
			// The route holds the picture: the new item goes there too, and the phone keeps out
			// of the decoding. Loading it here would give the AVPlayer a stream negotiated for
			// mpv, and the item would fail on the route.
			requestAirPlayStream(
				position: config.stream.startPositionSec ?? 0, autoplay: config.stream.autoplay
			)
			return
		}
		// A stream that brings the Cast button needs its sheet: a player presented with a downloaded file had none.
		if viewModel.capabilities.cast && viewModel.onOutputSheetRequested == nil {
			followCast()
			followAirPlay()
		}
		#endif
		startStream(config: config, force: true)
	}

	private func startStream(
		config: PlayerPresentConfigRecord, force: Bool = false,
		startPositionOverride: Double? = nil, autoplayOverride: Bool? = nil
	) {
		currentConfig = config
		guard var loadConfig = config.stream.toVideoLoadConfig() else { return }
		// The return from an AirPlay route loads the same item where the route left it, and paused
		// when it was paused there.
		if let startPositionOverride { loadConfig.startPosition = startPositionOverride }
		if let autoplayOverride { loadConfig.autoplay = autoplayOverride }
		engine.loadVideo(config: loadConfig, force: force)
		rendering?.setPictureInPictureAutoStartEnabled(config.ui.allowPip)
		engine.setSkipIntervals(forward: viewModel.seekForwardSec, backward: viewModel.seekBackwardSec)
		// Written on every swap, not only on a change: mpv's speed property
		// persists on the handle across loadfile, so an in-place swap from a 2×
		// stream to a 1× config must write 1.0 or the old speed carries over.
		// An engine that cannot change speed is left alone; mpv always can.
		if viewModel.capabilities.speed {
			let speed = config.syncPlay == nil ? config.ui.initialPlaybackSpeed : 1.0
			engine.setSpeed(speed: speed)
			viewModel.speed = speed
		}
		// Same persistence rule as speed: sync offsets and gain survive on
		// the mpv handle across loadfile, so write the view model's current
		// values on every swap (apply() resets them when the item changes).
		rendering?.setSubtitleDelay(viewModel.subtitleDelay)
		engine.setAudioDelay(viewModel.audioDelay)
		engine.setVolumeBoost(viewModel.volumeBoostPercent)
		engine.setDialogueBoost(viewModel.dialogueBoostEnabled)
		engine.setMonoDownmix(viewModel.monoAudioEnabled)
		if let style = config.subtitleStyle {
			applySubtitleStyle(style)
		}
		// Zoom survives in-place swaps (layer gravity), but the subtitle
		// position compensation depends on the NEW video's aspect ratio.
		viewModel.applyZoomState()
		if let metadata = config.metadata {
			applyNowPlayingMetadata(metadata)
		}
	}

	private func applySubtitleStyle(_ style: SubtitleStyleRecord) {
		guard let rendering else { return }
		if let marginY = style.marginY { rendering.setSubtitleMarginY(marginY) }
		if let alignX = style.alignX { rendering.setSubtitleAlignX(alignX) }
		if let alignY = style.alignY { rendering.setSubtitleAlignY(alignY) }

		var appearance: [String: Any] = [:]
		if let color = style.color { appearance["color"] = color }
		if let font = style.font { appearance["font"] = font }
		if let background = style.background { appearance["background"] = background }
		if let padding = style.backgroundPadding { appearance["backgroundPadding"] = padding }
		if !appearance.isEmpty { rendering.setSubtitleStyle(config: appearance) }

		if let assOverride = style.assOverride { rendering.setSubtitleAssOverride(assOverride) }
	}

	func applyNowPlayingMetadata(_ metadata: MetadataRecord) {
		var dict: [String: String] = [:]
		if let title = metadata.title { dict["title"] = title }
		if let subtitle = metadata.subtitle { dict["artist"] = subtitle }
		if let artworkUri = metadata.artworkUri { dict["artworkUri"] = artworkUri }
		if !dict.isEmpty {
			engine.setNowPlayingMetadata(dict, artworkHeaders: metadata.artworkHeaders)
		}
	}

	private func resolvePresenter() -> UIViewController? {
		if let fromContext = presenterProvider(), fromContext.presentedViewController == nil {
			return fromContext
		}
		// Fallback: walk the key window's presented chain.
		var top = SceneGeometry.keyWindow()?.rootViewController
		while let presented = top?.presentedViewController, !presented.isBeingDismissed {
			top = presented
		}
		return top
	}

	// MARK: - Teardown

	/// Every dismissal path (close button, programmatic dismiss(), EOF
	/// auto-close, fatal error) funnels through here. Ordering matters:
	/// 1. stop UI timers, 2. disarm/stop PiP, 3. emit onDismiss from a
	/// coherent position snapshot BEFORE engine teardown so JS reports the
	/// final progress correctly, 4. dismiss the VC, 5. shut the engine down
	/// in the completion so the last frame stays up during the fade.
	func dismiss(reason: PlayerDismissReason, completion: (() -> Void)? = nil) {
		guard !isDismissing else {
			completion?()
			return
		}
		isDismissing = true

		viewModel.willTeardown()
		#if os(iOS) && !targetEnvironment(macCatalyst)
		// The player's dismissal takes the sheet it opened down too, without telling the sheet.
		OutputPickerPresenter.shared.releasePlayerSheet()
		stopAirPlay()
		#endif
		rendering?.setPictureInPictureAutoStartEnabled(false)
		if rendering?.isPictureInPictureActive() == true {
			rendering?.stopPictureInPicture()
		}

		// The engine's own duration reads 0 on a route whose item has not loaded yet, and the
		// view model has kept the value every tick carried: a dismissal during the hand-off's
		// window must not report a zero-length playback.
		let duration = viewModel.duration > 0 ? viewModel.duration : engine.getDuration()
		// Read the position off the view model, not the engine: the engine's
		// cache starts at 0 and only fills on mpv's first time-pos callback, so
		// an exit before that reports 0 and loses the resume point — the
		// reported bug. `position` is seeded with the stream's start position,
		// written by every authoritative tick and synchronously by every seek,
		// and never by the display link or a scrub, so it is exactly what the
		// last onProgress carried, or the target of a seek made since. Android
		// reads its authoritativePosition the same way.
		emit("onDismiss", [
			"positionSec": viewModel.position,
			"durationSec": duration,
			"reason": reason.rawValue,
		])

		let finish = { [weak self] in
			guard let self else { return }
			// shutdown() performs mpv_terminate_destroy on a background queue
			// (renderer.stop()) and hands the audio session back — never
			// reorder this to before the VC dismissal completes.
			self.engine.shutdown()
			self.viewController = nil
			self.onTornDown()
			completion?()
		}

		if let vc = viewController, let presenter = vc.presentingViewController {
			presenter.dismiss(animated: true) {
				// The landscape lock died with the VC, but iOS never re-reads
				// the hierarchy's supported orientations on its own after a
				// dismissal — the JS-side expo-screen-orientation unlock runs
				// on onDismiss, while this VC is still up, so its
				// re-evaluation resolves against our landscape mask. Without
				// this the app stays stuck in landscape until some navigation
				// forces a re-evaluation.
				#if os(iOS)
				presenter.setNeedsUpdateOfSupportedInterfaceOrientations()
				#endif
				finish()
			}
		} else {
			finish()
		}
	}

	/// Synchronous teardown for module destruction (app reload). No events —
	/// the JS side is going away with us.
	func teardownImmediately() {
		guard !isDismissing else { return }
		isDismissing = true
		viewModel.willTeardown()
		#if os(iOS) && !targetEnvironment(macCatalyst)
		OutputPickerPresenter.shared.releasePlayerSheet()
		stopAirPlay()
		#endif
		let presenter = viewController?.presentingViewController
		presenter?.dismiss(animated: false)
		#if os(iOS)
		presenter?.setNeedsUpdateOfSupportedInterfaceOrientations()
		#endif
		engine.shutdown()
		viewController = nil
	}
}
