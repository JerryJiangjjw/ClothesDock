import Foundation
import Testing
@testable import ClothesDock

struct HoverMotionTests {
    @Test @MainActor func crossingAdjacentSlotsDoesNotRepeatedlyRestartWave() {
        let motion = ClotheslineMotion()
        let start = Date(timeIntervalSinceReferenceDate: 100)
        motion.trigger(at: 0.5, date: start)
        for index in 1...10 {
            motion.trigger(at: index.isMultiple(of: 2) ? 0.5 : 0.53, date: start.addingTimeInterval(Double(index) * 0.02))
        }
        #expect(motion.pulse == start)
        #expect(motion.focus == 0.5)
        motion.trigger(at: 0.53, date: start.addingTimeInterval(0.4))
        #expect(motion.pulse == start.addingTimeInterval(0.4))
    }
    @Test @MainActor func clickAndDistantHoverStillRespondImmediately() {
        let motion = ClotheslineMotion()
        let start = Date(timeIntervalSinceReferenceDate: 100)
        motion.trigger(at: 0.2, date: start)
        motion.trigger(at: 0.7, date: start.addingTimeInterval(0.05))
        #expect(motion.focus == 0.7)
        motion.trigger(at: 0.71, launch: true, date: start.addingTimeInterval(0.1))
        #expect(motion.pulse == start.addingTimeInterval(0.1))
        #expect(motion.strength == 1.4)
    }

    @Test @MainActor func causalWaveSuperposesSmoothlyWithoutTeleportingDistantIcons() {
        let motion = ClotheslineMotion()
        let t0 = Date(timeIntervalSinceReferenceDate: 200)

        // Record baseline ambient state right before a trigger at x = 0.2.
        let beforeDispNear = motion.displacement(at: 0.2, date: t0, enabled: true)
        let beforeDispFar = motion.displacement(at: 0.8, date: t0, enabled: true)
        let beforeAngleFar = motion.angle(at: 0.8, date: t0, enabled: true)

        motion.trigger(at: 0.2, launch: true, date: t0)

        // Zero instantaneous jump at t0 anywhere on the rope.
        #expect(abs(motion.displacement(at: 0.2, date: t0, enabled: true) - beforeDispNear) < 0.0001)
        #expect(abs(motion.displacement(at: 0.8, date: t0, enabled: true) - beforeDispFar) < 0.0001)
        #expect(abs(motion.angle(at: 0.8, date: t0, enabled: true) - beforeAngleFar) < 0.0001)

        // At t0 + 0.12s, the focal icon (0.2) is swinging while the distant icon (0.8, travel time ~0.36s) has not yet been hit by the wavefront.
        let early = t0.addingTimeInterval(0.12)
        let ambientOnlyMotion = ClotheslineMotion()
        #expect(abs(motion.displacement(at: 0.2, date: early, enabled: true) - ambientOnlyMotion.displacement(at: 0.2, date: early, enabled: true)) > 4.0)
        #expect(abs(motion.displacement(at: 0.8, date: early, enabled: true) - ambientOnlyMotion.displacement(at: 0.8, date: early, enabled: true)) < 0.0001)

        // Triggering a second icon at x = 0.75 superposes without snapping the already-moving icon at x = 0.2!
        let t1 = t0.addingTimeInterval(0.25)
        let dispBeforeSecond = motion.displacement(at: 0.2, date: t1, enabled: true)
        let angleBeforeSecond = motion.angle(at: 0.2, date: t1, enabled: true)
        motion.trigger(at: 0.75, launch: false, date: t1)
        #expect(abs(motion.displacement(at: 0.2, date: t1, enabled: true) - dispBeforeSecond) < 0.0001)
        #expect(abs(motion.angle(at: 0.2, date: t1, enabled: true) - angleBeforeSecond) < 0.0001)

        // Clothespin articulation stays coupled between rope slope and icon pendulum angle, and wind gusts keep rope endpoints anchored.
        let clipTheta = motion.clipAngle(at: 0.2, date: early, enabled: true)
        let iconTheta = motion.angle(at: 0.2, date: early, enabled: true)
        #expect(abs(clipTheta) > 1.0 && abs(clipTheta) < abs(iconTheta))

        motion.gust = GustState(start: t0, fromStart: true)
        let midGust = t0.addingTimeInterval(2.0)
        #expect(motion.displacement(at: 0, date: midGust, enabled: true) == 0)
        #expect(abs(motion.displacement(at: 1, date: midGust, enabled: true)) < 0.00001)
    }
}
