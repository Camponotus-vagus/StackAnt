import Foundation
import StackAntCore
import Testing
@testable import StackAntIO

/// A child tool must not outlive the app: quitting runs atexit handlers but cancels no Task,
/// so the runner keeps its own list of live children and kills them at exit.
@Suite("ProcessRunner exit cleanup")
struct ReviewProcessTests {
    @Test func exitHookKillsLiveChildren() async throws {
        let task = Task {
            try await ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["29.75"]) { _ in }
        }
        var waited = 0
        let mine: @Sendable ([String]) -> Bool = { $0 == ["29.75"] }
        while ProcessRunner.liveChildren(matching: mine) == 0 && waited < 100 {
            try await Task.sleep(for: .milliseconds(20))
            waited += 1
        }
        #expect(ProcessRunner.liveChildren(matching: mine) == 1)
        let t0 = ContinuousClock.now
        // Other suites run tools in parallel; only this test's child is killed.
        ProcessRunner.killLiveChildren(matching: mine)
        let result = try await task.value
        #expect(result.terminatedBySignal)
        #expect(ContinuousClock.now - t0 < .seconds(3))
        #expect(ProcessRunner.liveChildren(matching: mine) == 0)
    }
}
