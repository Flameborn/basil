import Foundation
import Testing
@testable import BasilIntegrations

struct ProgressSoundTests {
    @Test func soundsOnEveryChangeOfTheWholePercentage() {
        var steps = ProgressSoundSteps()
        let a = UUID(), b = UUID()
        #expect(steps.percent(for: a, fraction: 0) == nil)
        #expect(steps.percent(for: a, fraction: 0.004) == nil)
        #expect(steps.percent(for: a, fraction: 0.011) == 1)
        #expect(steps.percent(for: a, fraction: 0.019) == nil)
        #expect(steps.percent(for: a, fraction: 0.4) == 40)
        #expect(steps.percent(for: a, fraction: nil) == nil)
        #expect(steps.percent(for: a, fraction: 1) == 100)
        // A new item starting part way sounds at once; going back (a second pass) sounds too.
        #expect(steps.percent(for: b, fraction: 0.25) == 25)
        #expect(steps.percent(for: b, fraction: 0.1) == 10)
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
