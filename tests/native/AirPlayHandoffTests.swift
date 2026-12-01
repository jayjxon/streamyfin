import Foundation

// The hand-off rules: a route commits only once the picture arrives, and a route that takes the
// audio alone is given back. Foundation only, so swiftc alone runs this
// (scripts/ios/test-airplay.sh).
@main
enum AirPlayHandoffTests {
  static func main() {
    var cases = 0
    func expect(_ step: AirPlayHandoff.Step, _ expected: AirPlayHandoff.Step, _ what: String) {
      cases += 1
      precondition(step == expected, "\(what) returned \(step)")
    }

    // A route that shows the picture: pending, then commit, and it stays committed.
    do {
      var handoff = AirPlayHandoff()
      handoff.began()
      precondition(handoff.phase == .pending)
      expect(handoff.externalPlayback(true), .commit, "picture before the window")
      precondition(handoff.phase == .active)
      // The window closing after the picture arrived changes nothing: it is cancelled with the
      // commit, but a late timer must not take the route away.
      expect(handoff.windowElapsed(), .none, "window after the commit")
      precondition(handoff.phase == .active)
      cases += 1
    }

    // A route that takes the audio alone: the window closes with no picture and refuses it.
    do {
      var handoff = AirPlayHandoff()
      handoff.began()
      expect(handoff.externalPlayback(false), .none, "no picture before the window")
      precondition(handoff.phase == .pending)
      expect(handoff.windowElapsed(), .refuse(AirPlayHandoff.noVideo), "window with no picture")
      precondition(handoff.phase == .idle)
      // The AVPlayer's late activation, after the refusal, must not take the picture: the local
      // engine is playing again by then.
      expect(handoff.externalPlayback(true), .none, "picture after the refusal")
      cases += 1
    }

    // The route goes away after it committed: the engine ends.
    do {
      var handoff = AirPlayHandoff()
      handoff.began()
      _ = handoff.externalPlayback(true)
      expect(handoff.externalPlayback(false), .end, "picture lost")
      precondition(handoff.phase == .idle)
      // Already idle: a second loss ends nothing.
      expect(handoff.externalPlayback(false), .none, "second loss")
      cases += 1
    }

    // The user picks another output before the picture arrives: refused, not ended, because nothing
    // of this route was ever committed.
    do {
      var handoff = AirPlayHandoff()
      handoff.began()
      expect(handoff.routeLost(), .refuse(AirPlayHandoff.noVideo), "route lost while pending")
      cases += 1
    }

    // The user picks another output while the picture is up: ended.
    do {
      var handoff = AirPlayHandoff()
      handoff.began()
      _ = handoff.externalPlayback(true)
      expect(handoff.routeLost(), .end, "route lost while active")
      cases += 1
    }

    // A hand-off that never began does nothing, whatever it hears: an AVPlayer created for the
    // session (a resumed one) reports its external state on start.
    do {
      var handoff = AirPlayHandoff()
      expect(handoff.externalPlayback(true), .none, "picture with no hand-off")
      expect(handoff.externalPlayback(false), .none, "no picture with no hand-off")
      expect(handoff.windowElapsed(), .none, "window with no hand-off")
      expect(handoff.routeLost(), .none, "route lost with no hand-off")
      cases += 1
    }

    // A second hand-off after a refused one starts from pending again.
    do {
      var handoff = AirPlayHandoff()
      handoff.began()
      _ = handoff.windowElapsed()
      handoff.began()
      precondition(handoff.phase == .pending)
      expect(handoff.externalPlayback(true), .commit, "second hand-off")
      cases += 1
    }

    // A positive confirmation window: the engine gives the AVPlayer real time to reach the route.
    cases += 1
    precondition(AirPlayHandoff.confirmWindowMs >= 1_000, "the confirmation window is too short")

    print("PASS: airplay handoff (\(cases) cases)")
  }
}
