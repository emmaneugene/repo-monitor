/// A counting semaphore; waiters are served in arrival order.
public actor AsyncLimiter {
    private var limit: Int
    private var active = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(limit: Int) {
        precondition(limit > 0, "limit must be positive")
        self.limit = limit
    }

    public func setLimit(_ newLimit: Int) {
        precondition(newLimit > 0, "limit must be positive")
        limit = newLimit
        resumeWaiters()
    }

    public func run<T: Sendable>(_ work: @Sendable () async -> T) async -> T {
        await acquire()
        let result = await work()
        active -= 1
        resumeWaiters()
        return result
    }

    private func acquire() async {
        if active < limit {
            active += 1
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func resumeWaiters() {
        while active < limit, !waiters.isEmpty {
            active += 1
            waiters.removeFirst().resume()
        }
    }
}
