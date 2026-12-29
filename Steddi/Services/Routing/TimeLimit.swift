import Foundation

@MainActor
enum TimeLimit {

    /// The work's result, or nil once the limit passes. Work that runs over is left to finish;
    /// cancelling the caller cancels it.
    static func value<Value: Sendable>(
        within seconds: Double,
        of work: @escaping @MainActor () async -> Value?
    ) async -> Value? {
        let running = Task { await work() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Value?, Never>) in
                let answer = FirstAnswer(continuation)
                let timer = Task {
                    try? await Task.sleep(for: .seconds(seconds))
                    answer.give(nil)
                }
                Task {
                    let value = await running.value
                    answer.give(value)
                    timer.cancel()
                }
            }
        } onCancel: {
            running.cancel()
        }
    }

    @MainActor
    private final class FirstAnswer<Value: Sendable> {
        private var continuation: CheckedContinuation<Value?, Never>?

        init(_ continuation: CheckedContinuation<Value?, Never>) {
            self.continuation = continuation
        }

        func give(_ value: Value?) {
            continuation?.resume(returning: value)
            continuation = nil
        }
    }
}
