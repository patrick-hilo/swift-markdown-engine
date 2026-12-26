import Foundation
import Testing
@testable import MarkdownEngine

struct PerfTraceTests {
    @MainActor
    @Test func backgroundParsesCannotJoinOrCloseTheEditorFrame() {
        guard PerfTrace.enabled, Thread.isMainThread else { return }
        let workerRan = DispatchSemaphore(value: 0)
        let detailRan = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        PerfTrace.begin(docLength: 13)
        defer { PerfTrace.end() }

        // Hold the frame open without mutating it on main. The old tracer
        // deterministically recorded the worker's note even without a race.
        Thread.detachNewThread {
            defer { finished.signal() }
            PerfTrace.begin(docLength: 99)
            PerfTrace.note { detailRan.signal(); return "non-editor thread" }
            PerfTrace.accumulate("worker") { workerRan.signal() }
            PerfTrace.checkpoint("worker")
            PerfTrace.measure("worker") { workerRan.signal() }
            PerfTrace.end()
        }
        let completed = finished.wait(timeout: .now() + 3)
        #expect(completed == .success)
        guard completed == .success else { return }
        #expect(detailRan.wait(timeout: .now()) == .timedOut)
        #expect(workerRan.wait(timeout: .now()) == .success)
        #expect(workerRan.wait(timeout: .now()) == .success)
        #expect(workerRan.wait(timeout: .now()) == .timedOut)
        var retained = false
        PerfTrace.note { retained = true; return "editor thread" }
        #expect(retained)
    }
}
