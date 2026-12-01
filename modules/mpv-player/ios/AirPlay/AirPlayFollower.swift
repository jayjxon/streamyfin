#if os(iOS) && !targetEnvironment(macCatalyst)
import AVFoundation

/// Watches the app's audio session for the AirPlay route the user picked.
///
/// AirPlay is not discoverable the way a Cast receiver is: no API lists routes, and
/// `AVRoutePickerView` — the sheet's row — is the only way to show one. So this sees the single
/// route the app is on, read through `PlayerAudioSession` because every `AVAudioSession` getter
/// is a synchronous call to the audio server. Main thread only.
final class AirPlayFollower {
  /// An AirPlay output appeared: the route's name.
  var onRoute: ((String) -> Void)?
  /// The app left its AirPlay output, or lost it.
  var onRouteLost: (() -> Void)?

  private var token: NSObjectProtocol?
  private var route: String?

  func start() {
    guard token == nil else { return }
    token = NotificationCenter.default.addObserver(
      forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
    ) { [weak self] _ in self?.read() }
    read()
  }

  func stop() {
    if let token { NotificationCenter.default.removeObserver(token) }
    token = nil
    route = nil
    onRoute = nil
    onRouteLost = nil
  }

  private func read() {
    PlayerAudioSession.shared.airPlayOutputName { [weak self] name in
      guard let self, self.token != nil, name != self.route else { return }
      self.route = name
      if let name {
        self.onRoute?(name)
      } else {
        self.onRouteLost?()
      }
    }
  }
}
#endif
