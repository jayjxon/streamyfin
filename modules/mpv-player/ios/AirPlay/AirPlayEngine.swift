#if os(iOS) && !targetEnvironment(macCatalyst)
import AVFoundation
import MediaPlayer

/// Plays an item on an AirPlay route behind the TransportEngine and QueueEngine faces.
///
/// AirPlay video is not a protocol the app speaks: the picture leaves the phone only as an
/// AVPlayer's external playback, which is why this engine exists at all — mpv draws into an
/// AVSampleBufferDisplayLayer, and a layer of sample buffers has no route to hand anything to.
/// So the two engines take turns in one session: this one holds the item while the picture is on
/// the route, and the local engine comes back when it leaves.
///
/// It has no screen: it does not conform to `RenderingEngine`, so the chrome reads it as an
/// engine that plays somewhere else and drops zoom, brightness, PiP and the decoder rows — the
/// same shape `CastEngine` has. The phone keeps the clock, the pause, the seek and the position,
/// unlike a Cast receiver, so the chrome stays live.
///
/// Main thread only, like the player it belongs to.
final class AirPlayEngine: ChromeEngine {
  /// The route took the picture: the session stops the local engine.
  var onHandOffCommitted: ((AirPlayEngine) -> Void)?
  /// The route took the audio alone: the session gives the local engine back.
  var onHandOffRefused: ((AirPlayEngine, String) -> Void)?
  /// A committed route went away: the session gives the local engine back.
  var onRouteEnded: ((AirPlayEngine) -> Void)?

  static let headersMessage =
    "This stream needs request headers that AirPlay cannot send"

  /// Whether a route can be offered for this stream.
  ///
  /// AVPlayer sends no custom headers: `AVURLAsset`'s own key for them is not public API. A
  /// Jellyfin server answers `RequiredHttpHeaders` for a source when it sits behind a proxy that
  /// demands them, and those are the only headers the app ever adds — so a config that carries
  /// none is playable on a route, whatever the server looks like, and one that carries any is
  /// refused rather than played without them.
  static func canTake(_ config: VideoLoadConfig) -> Bool {
    (config.headers ?? [:]).isEmpty
  }

  weak var delegate: PlayerEngineDelegate?
  private(set) var intendedPlayState = false

  private let player = AVPlayer()
  private var item: AVPlayerItem?
  private var handoff = AirPlayHandoff()
  /// Set once the route took the picture: only then does the sound follow it, and only then does
  /// this engine report pause and loading. Until the commit the local engine is the player the
  /// chrome shows, and a hand-off that is refused must leave that state exactly as it found it.
  private var committed = false
  /// Whether the hand-off resumes once the route has the picture: a paused player still plays
  /// for the length of the confirmation, because external playback only activates for a player
  /// that is playing.
  private var playAfterCommit = true
  private var timeObserver: Any?
  private var observers: [NSKeyValueObservation] = []
  private var endObserver: NSObjectProtocol?
  private var cancelWindow: (() -> Void)?
  private var commands: RemoteCommands?
  private var metadata: [String: String] = [:]
  private var speed = 1.0
  private var skipForward = 30.0
  private var skipBackward = 10.0
  private var subtitleGroup: AVMediaSelectionGroup?
  private var audioGroup: AVMediaSelectionGroup?
  /// The manifest's renditions by the id the bridge names them with, from 1.
  private var subtitleOptions: [(Int, AVMediaSelectionOption)] = []
  private var audioOptions: [(Int, AVMediaSelectionOption)] = []
  private var reportedLoading: Bool?
  private var reportedPause: Bool?

  // MARK: - TransportEngine

  func start() throws {
    // The session's category and its AirPlay route are what make the hand-off possible. Nothing
    // here touches `AVAudioSession`: changing the category drops the route the user just picked.
    PlayerAudioSession.shared.activate()
    player.allowsExternalPlayback = true
    player.automaticallyWaitsToMinimizeStalling = true
    makeCommands()
  }

  private func makeCommands() {
    commands?.removeAll()
    commands = RemoteCommands(
      forward: skipForward, backward: skipBackward,
      play: { [weak self] in self?.play() },
      pause: { [weak self] in self?.pause() },
      toggle: { [weak self] in
        guard let self else { return }
        self.intendedPlayState ? self.pause() : self.play()
      },
      seek: { [weak self] position in self?.seekTo(position: position, exact: false) },
      skip: { [weak self] forwards in
        guard let self else { return }
        self.seekBy(offset: forwards ? self.skipForward : -self.skipBackward)
      }
    )
  }

  func loadVideo(config: VideoLoadConfig, force: Bool) {
    guard Self.canTake(config) else {
      delegate?.engine(self, didFailWithError: Self.headersMessage)
      return
    }
    teardownPlayback()
    let item = AVPlayerItem(asset: AVURLAsset(url: config.url))
    self.item = item
    item.externalMetadata = Self.externalMetadata(metadata)
    observe(item)
    player.replaceCurrentItem(with: item)
    // Muted until the picture arrives: while the route is only being tried, the local engine
    // still owns the sound, and the route's own audio starts at the commit.
    player.isMuted = true
    committed = false
    handoff.began()
    intendedPlayState = config.autoplay
    playAfterCommit = config.autoplay
    if let start = config.startPosition, start > 0 { seekTo(position: start, exact: false) }
    // Playing even for a paused hand-off: external playback only activates for a playing player,
    // and the commit pauses again what the user had paused here.
    player.play()
    if player.isExternalPlaybackActive {
      // The route already holds the picture — another item on a route this engine kept. There is
      // no window to wait on: the KVO would never fire again, and the window would take a
      // working route away a second later.
      committed = true
      player.isMuted = false
      handoff.began()
      _ = handoff.externalPlayback(true)
      reportedPause = nil
      reportedLoading = nil
      reportPause()
    } else {
      startWindow()
    }
  }

  func play() {
    intendedPlayState = true
    player.play()
    reportPause()
  }

  func pause() {
    intendedPlayState = false
    player.pause()
    reportPause()
  }

  func destroy() {
    teardownPlayback()
    commands?.removeAll()
    commands = nil
    MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    committed = false
    delegate = nil
    onHandOffCommitted = nil
    onHandOffRefused = nil
    onRouteEnded = nil
  }

  func shutdown() {
    // The route is the app's, not this engine's: the local engine that follows keeps the
    // session's category as it is.
    destroy()
    PlayerAudioSession.shared.tearDown()
  }

  func seekTo(position: Double, exact: Bool) {
    let time = CMTime(seconds: position, preferredTimescale: 600)
    let tolerance = exact ? CMTime.zero : CMTime(seconds: 1, preferredTimescale: 600)
    player.seek(to: time, toleranceBefore: tolerance, toleranceAfter: tolerance)
  }

  func seekBy(offset: Double) {
    seekTo(position: max(0, getCurrentPosition() + offset), exact: false)
  }

  // The system's own transports: the lock screen, Control Center and the route's remote. They
  // act on this engine directly rather than through the delegate, whose default forwards them
  // back here — a round trip that would loop once the chrome holds this engine.

  func requestSeek(to position: Double) {
    seekTo(position: position, exact: false)
  }

  func requestPlaying(_ playing: Bool) {
    if playing { play() } else { pause() }
  }

  func requestSeek(by offset: Double) {
    seekBy(offset: offset)
  }

  func setSpeed(speed: Double) {
    self.speed = speed
    // The picture is on the route: its own rate is the one the user picks, and a phone set to
    // 2× must not race it.
    if intendedPlayState { player.rate = Float(speed) }
  }

  var canChangeSpeed: Bool { true }

  func setMute(_ muted: Bool) {
    // A route that has not taken the picture yet keeps the phone's sound with the local engine.
    player.isMuted = committed ? muted : true
  }

  func getSpeed() -> Double { speed }

  func isPaused() -> Bool { !intendedPlayState }

  func getCurrentPosition() -> Double {
    let seconds = player.currentTime().seconds
    return seconds.isFinite ? max(0, seconds) : 0
  }

  func getDuration() -> Double {
    guard let duration = item?.duration.seconds, duration.isFinite else { return 0 }
    return max(0, duration)
  }

  func setNowPlayingMetadata(_ metadata: [String: String], artworkHeaders: [String: String]?) {
    self.metadata = metadata
    item?.externalMetadata = Self.externalMetadata(metadata)
    updateNowPlayingInfo()
  }

  func setSkipIntervals(forward: Double, backward: Double) {
    // Only the intervals change: the route and the session stay as they are.
    skipForward = forward
    skipBackward = backward
    guard commands != nil else { return }
    makeCommands()
  }

  func getSubtitleTracks(completion: @escaping ([[String: Any]]) -> Void) {
    guard let group = subtitleGroup else { return completion([]) }
    let selected = item?.currentMediaSelection.selectedMediaOption(in: group)
    completion(
      subtitleOptions.map { entry in
        var track: [String: Any] = ["id": entry.0, "selected": selected?.isEqual(entry.1) == true]
        if let title = entry.1.displayName, !title.isEmpty { track["title"] = title }
        if let language = entry.1.extendedLanguageTag { track["lang"] = language }
        // Nothing here is a sidecar file: every rendition came with the manifest.
        track["external"] = false
        return track
      }
    )
  }

  func setSubtitleTrack(_ trackId: Int) {
    guard let group = subtitleGroup,
      let option = subtitleOptions.first(where: { $0.0 == trackId })?.1
    else { return }
    item?.select(option, in: group)
  }

  func disableSubtitles() {
    guard let group = subtitleGroup else { return }
    item?.select(nil, in: group)
  }

  func getCurrentSubtitleTrack(completion: @escaping (Int) -> Void) {
    guard let group = subtitleGroup,
      let selected = item?.currentMediaSelection.selectedMediaOption(in: group)
    else { return completion(0) }
    completion(subtitleOptions.first(where: { $0.1.isEqual(selected) })?.0 ?? 0)
  }

  func addSubtitleFile(url: String, select: Bool) {
    // An AVPlayer takes no sidecar: a subtitle file is not a rendition of the manifest. The
    // session's local engine still fetches these, so nothing is lost when the picture returns.
    Logger.shared.log("AirPlay takes no sidecar subtitle (\(url))", type: "Warn")
  }

  func getAudioTracks(completion: @escaping ([[String: Any]]) -> Void) {
    guard let group = audioGroup else { return completion([]) }
    let selected = item?.currentMediaSelection.selectedMediaOption(in: group)
    completion(
      audioOptions.map { entry in
        var track: [String: Any] = ["id": entry.0, "selected": selected?.isEqual(entry.1) == true]
        if let title = entry.1.displayName, !title.isEmpty { track["title"] = title }
        if let language = entry.1.extendedLanguageTag { track["lang"] = language }
        return track
      }
    )
  }

  func setAudioTrack(_ trackId: Int) {
    guard let group = audioGroup,
      let option = audioOptions.first(where: { $0.0 == trackId })?.1
    else { return }
    item?.select(option, in: group)
  }

  func getCurrentAudioTrack(completion: @escaping (Int) -> Void) {
    guard let group = audioGroup,
      let selected = item?.currentMediaSelection.selectedMediaOption(in: group)
    else { return completion(0) }
    completion(audioOptions.first(where: { $0.1.isEqual(selected) })?.0 ?? 0)
  }

  // The four below are mpv's own processing: an AVPlayer has no filter chain to reach. They are
  // deliberately silent rather than refused, because the session re-applies them to the local
  // engine when the picture comes back.

  func setAudioDelay(_ seconds: Double) {}
  func setVolumeBoost(_ percent: Int) {}
  func setDialogueBoost(_ enabled: Bool) {}
  func setMonoDownmix(_ enabled: Bool) {}

  // MARK: - The route

  /// The AirPlay route left the app: the follower saw no output, or another one.
  func routeLost() {
    switch handoff.routeLost() {
    case .end:
      player.pause()
      intendedPlayState = false
      onRouteEnded?(self)
    case let .refuse(reason):
      onHandOffRefused?(self, reason)
    default:
      break
    }
  }

  private func startWindow() {
    cancelWindow?()
    let work = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.cancelWindow = nil
      guard case let .refuse(reason) = self.handoff.windowElapsed() else { return }
      self.player.pause()
      self.intendedPlayState = false
      self.onHandOffRefused?(self, reason)
    }
    // A commit drops its work item rather than scheduling against it: a late timer must never
    // take a route away once the picture is there.
    cancelWindow = { work.cancel() }
    DispatchQueue.main.asyncAfter(
      deadline: .now() + AirPlayHandoff.confirmWindowMs / 1000, execute: work
    )
  }

  private func externalPlayback(_ active: Bool) {
    switch handoff.externalPlayback(active) {
    case .commit:
      cancelWindow?()
      cancelWindow = nil
      committed = true
      player.isMuted = false
      if !playAfterCommit {
        intendedPlayState = false
        player.pause()
      }
      // The chrome held the local engine's state until now: the first report is this engine's.
      reportedPause = nil
      reportedLoading = nil
      reportPause()
      if intendedPlayState { player.rate = Float(speed) }
      onHandOffCommitted?(self)
    case .end:
      player.pause()
      intendedPlayState = false
      reportPause()
      onRouteEnded?(self)
    case let .refuse(reason):
      onHandOffRefused?(self, reason)
    case .none:
      break
    }
  }

  // MARK: - Playback

  private func observe(_ item: AVPlayerItem) {
    observers.append(
      item.observe(\.status, options: [.new]) { [weak self] item, _ in
        guard let self else { return }
        switch item.status {
        case .readyToPlay:
          self.reportReady()
        case .failed:
          let message = item.error?.localizedDescription ?? "The AirPlay player could not play the stream"
          self.delegate?.engine(self, didFailWithError: message)
        default:
          break
        }
      }
    )
    observers.append(
      player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
        guard let self else { return }
        self.reportLoading(player.timeControlStatus == .waitingToPlayAtSpecifiedRate)
      }
    )
    observers.append(
      player.observe(\.isExternalPlaybackActive, options: [.new]) { [weak self] player, _ in
        guard let self else { return }
        self.externalPlayback(player.isExternalPlaybackActive)
      }
    )
    timeObserver = player.addPeriodicTimeObserver(
      forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main
    ) { [weak self] _ in
      self?.reportProgress()
    }
    endObserver = NotificationCenter.default.addObserver(
      forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
    ) { [weak self] _ in
      guard let self else { return }
      self.intendedPlayState = false
      self.player.pause()
      self.reportPause()
      self.delegate?.engineDidReachEnd(self)
    }
  }

  private func reportReady() {
    guard let asset = item?.asset else { return }
    subtitleGroup = asset.mediaSelectionGroup(forMediaCharacteristic: .legible)
    audioGroup = asset.mediaSelectionGroup(forMediaCharacteristic: .audible)
    subtitleOptions = (subtitleGroup?.options ?? []).enumerated().map { ($0.offset + 1, $0.element) }
    audioOptions = (audioGroup?.options ?? []).enumerated().map { ($0.offset + 1, $0.element) }
    delegate?.engine(self, didBecomeReadyToSeek: true)
    delegate?.engine(self, didBecomeTracksReady: true)
    reportLoading(false)
    reportProgress()
  }

  private func reportLoading(_ loading: Bool) {
    guard committed, loading != reportedLoading else { return }
    reportedLoading = loading
    delegate?.engine(self, didChangeLoading: loading)
  }

  private func reportPause() {
    guard committed else { return }
    let paused = !intendedPlayState
    guard paused != reportedPause else { return }
    reportedPause = paused
    delegate?.engine(self, didChangePause: paused)
    updateNowPlayingInfo()
  }

  private func reportProgress() {
    guard item != nil else { return }
    delegate?.engine(
      self, didUpdateProgress: getCurrentPosition(), duration: getDuration(),
      cacheSeconds: cachedSeconds()
    )
    updateNowPlayingInfo()
  }

  private func cachedSeconds() -> Double {
    guard let range = item?.loadedTimeRanges.last?.timeRangeValue else { return 0 }
    let end = CMTimeGetSeconds(CMTimeRangeGetEnd(range))
    guard end.isFinite else { return 0 }
    return max(0, end - getCurrentPosition())
  }

  private func updateNowPlayingInfo() {
    var info: [String: Any] = [
      MPNowPlayingInfoPropertyElapsedPlaybackTime: getCurrentPosition(),
      MPNowPlayingInfoPropertyPlaybackRate: intendedPlayState ? speed : 0,
    ]
    if let title = metadata["title"] { info[MPMediaItemPropertyTitle] = title }
    if let artist = metadata["artist"] { info[MPMediaItemPropertyArtist] = artist }
    let duration = getDuration()
    if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
    MPNowPlayingInfoCenter.default().nowPlayingInfo = info
  }

  private func teardownPlayback() {
    cancelWindow?()
    cancelWindow = nil
    observers.forEach { $0.invalidate() }
    observers.removeAll()
    if let timeObserver { player.removeTimeObserver(timeObserver) }
    timeObserver = nil
    if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
    endObserver = nil
    player.pause()
    player.replaceCurrentItem(with: nil)
    item = nil
    subtitleGroup = nil
    audioGroup = nil
    subtitleOptions = []
    audioOptions = []
    reportedLoading = nil
    reportedPause = nil
    handoff.reset()
  }

  /// What an Apple TV's own plate shows while the picture is on the route: it reads the item,
  /// not `MPNowPlayingInfoCenter`, so these have to be on it before the hand-off.
  private static func externalMetadata(_ metadata: [String: String]) -> [AVMetadataItem] {
    var items: [AVMutableMetadataItem] = []
    if let title = metadata["title"] {
      let item = AVMutableMetadataItem()
      item.identifier = .commonIdentifierTitle
      item.value = title as NSString
      items.append(item)
    }
    if let artist = metadata["artist"] {
      let item = AVMutableMetadataItem()
      item.identifier = .commonIdentifierDescription
      item.value = artist as NSString
      items.append(item)
    }
    return items
  }
}

/// The lock screen's, Control Center's and the route's remote commands, added here and removed
/// again without touching the targets the local engine installed: `removeTarget(nil)` would take
/// those with it, and mpv keeps its own for the moment the picture comes back.
private final class RemoteCommands {
  private var pairs: [(MPRemoteCommand, Any)] = []

  init(
    forward: Double, backward: Double,
    play: @escaping () -> Void, pause: @escaping () -> Void, toggle: @escaping () -> Void,
    seek: @escaping (Double) -> Void, skip: @escaping (Bool) -> Void
  ) {
    let center = MPRemoteCommandCenter.shared()
    // Registered through a local array: a method of this class would capture self inside init.
    var registered: [(MPRemoteCommand, Any)] = []
    func register(
      _ command: MPRemoteCommand,
      _ handler: @escaping (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus
    ) {
      registered.append((command, command.addTarget(handler: handler)))
    }
    register(center.playCommand) { _ in
      play()
      return .success
    }
    register(center.pauseCommand) { _ in
      pause()
      return .success
    }
    register(center.togglePlayPauseCommand) { _ in
      toggle()
      return .success
    }
    center.skipForwardCommand.preferredIntervals = [NSNumber(value: forward)]
    center.skipBackwardCommand.preferredIntervals = [NSNumber(value: backward)]
    register(center.skipForwardCommand) { _ in
      skip(true)
      return .success
    }
    register(center.skipBackwardCommand) { _ in
      skip(false)
      return .success
    }
    register(center.changePlaybackPositionCommand) { event in
      guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
      seek(event.positionTime)
      return .success
    }
    pairs = registered
  }

  func removeAll() {
    for (command, target) in pairs { command.removeTarget(target) }
    pairs.removeAll()
  }
}
#endif
