import Foundation
import Testing
@testable import BasilIntegrations

struct ProgressSoundTests {
    @Test func soundsOnEveryChangeOfTheWholePercentage() {
        var steps = ProgressSoundSteps()
        let a = UUID(), b = UUID()
        #expect(steps.percent(for: a, fraction: 0, elapsed: 0) == nil)
        #expect(steps.percent(for: a, fraction: 0.004, elapsed: 0.5) == nil)
        #expect(steps.percent(for: a, fraction: 0.011, elapsed: 1.1) == 1)
        #expect(steps.percent(for: a, fraction: 0.019, elapsed: 1.5) == nil)
        #expect(steps.percent(for: a, fraction: 0.4, elapsed: 40) == 40)
        #expect(steps.percent(for: a, fraction: nil, elapsed: 41) == nil)
        #expect(steps.percent(for: a, fraction: 0.99, elapsed: 99) == 99)
        // 100 percent is left to the completion sound.
        #expect(steps.percent(for: a, fraction: 1, elapsed: 100) == nil)
        // A new item part way sounds once past its first second; going back (a second pass) sounds too.
        #expect(steps.percent(for: b, fraction: 0.25, elapsed: 2) == 25)
        #expect(steps.percent(for: b, fraction: 0.1, elapsed: 3) == 10)
    }

    @Test func quickOperationsStaySilent() {
        var steps = ProgressSoundSteps()
        let a = UUID()
        // Done within a second: every report falls in the quiet first second.
        for (i, f) in [0.1, 0.5, 0.9, 1.0].enumerated() {
            #expect(steps.percent(for: a, fraction: f, elapsed: Double(i) * 0.2) == nil)
        }
        // Past the first second but about to end (1.2 s in, 95 percent: 0.06 s left): silent.
        let b = UUID()
        #expect(steps.percent(for: b, fraction: 0.95, elapsed: 1.2) == nil)
        #expect(steps.percent(for: b, fraction: 0.99, elapsed: 1.25) == nil)
        // Past the first second with time left: sounds, and keeps sounding to the end.
        let c = UUID()
        #expect(steps.percent(for: c, fraction: 0.3, elapsed: 0.6) == nil)
        #expect(steps.percent(for: c, fraction: 0.5, elapsed: 1.0) == 50)
        #expect(steps.percent(for: c, fraction: 0.98, elapsed: 1.9) == 98)
        // Once stopped, late reports for it are silent.
        steps.stopped(c)
        #expect(steps.percent(for: c, fraction: 0.99, elapsed: 2) == nil)
    }

    @Test func sparkleIsShortQuietAndRisesInPitch() {
        let low = ProgressSparkle.samples(percent: 0), high = ProgressSparkle.samples(percent: 100)
        #expect(low.count == Int(0.07 * 44_100))
        let peak = low.map(abs).max() ?? 0
        #expect(peak > 0.03 && peak < 0.15)
        #expect(abs(low.last ?? 1) < 0.001)
        #expect(ProgressSparkle.frequency(percent: 100) == 4 * ProgressSparkle.frequency(percent: 0))
        #expect(low != high)
        #expect(ProgressSparkle.samples(percent: 50) == ProgressSparkle.samples(percent: 50))
    }
}
