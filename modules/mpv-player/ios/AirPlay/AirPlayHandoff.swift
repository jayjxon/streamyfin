import Foundation

/// The decision a hand-off to an AirPlay route makes, apart from AVFoundation.
///
/// A picked route does not say what it can carry: a HomePod, a speaker group and an Apple TV all
/// arrive as one AirPlay output of the audio session, and no API answers whether a route has a
/// screen. The picture is the answer. The engine loads the item into an AVPlayer that allows
/// external playback, plays it muted, and only the arrival of that picture — `isExternalPlaybackActive`
/// — commits the hand-off. A window bounds the wait, because a route that never takes the picture
/// would otherwise leave the player muted on a phone screen with the local engine stopped.
///
/// Values only, no AVFoundation and no clock: the engine feeds it what it observes and its own
/// timer, so the rules are checked by `swiftc` alone (tests/native/AirPlayHandoffTests.swift).
struct AirPlayHandoff: Equatable {
  /// Why a route was given back: it took the audio and never the picture.
  static let noVideo = "This AirPlay route cannot show video"
  /// How long the picture has to arrive before the route counts as audio only. The AVPlayer starts
  /// its playback as soon as the item is ready, so this covers a slow first segment, not a stall.
  static let confirmWindowMs = 2_000.0

  /// `pending`: an AVPlayer is trying the route. `active`: the picture is there.
  enum Phase: Equatable {
    case idle
    case pending
    case active
  }

  /// What the caller does next. `commit` takes the picture over; `refuse` and `end` give it back,
  /// the first with a reason for the user, the second because the route went away.
  enum Step: Equatable {
    case none
    case commit
    case refuse(String)
    case end
  }

  private(set) var phase: Phase = .idle

  /// A hand-off asked for a route: the engine loads its AVPlayer and starts the window.
  mutating func began() {
    phase = .pending
  }

  /// The AVPlayer's external playback changed. True commits a pending hand-off; false ends a
  /// committed one, and says nothing about a pending one — its window decides that.
  mutating func externalPlayback(_ active: Bool) -> Step {
    switch phase {
    case .pending:
      guard active else { return .none }
      phase = .active
      return .commit
    case .active:
      guard !active else { return .none }
      phase = .idle
      return .end
    case .idle:
      // A route taken over by another app, or an AVPlayer that never committed: nothing was held.
      return .none
    }
  }

  /// The window closed: a pending hand-off that never saw the picture is refused.
  mutating func windowElapsed() -> Step {
    guard phase == .pending else { return .none }
    phase = .idle
    return .refuse(Self.noVideo)
  }

  /// The route left the app — the user picked another output, the TV went away. A pending hand-off
  /// is refused like an audio-only route; a committed one ends.
  mutating func routeLost() -> Step {
    switch phase {
    case .pending:
      phase = .idle
      return .refuse(Self.noVideo)
    case .active:
      phase = .idle
      return .end
    case .idle:
      return .none
    }
  }

  /// A destroyed engine starts again from nothing.
  mutating func reset() {
    phase = .idle
  }
}
