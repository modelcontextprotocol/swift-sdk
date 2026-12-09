/// Whether `condition` holds within `limit`, checking every 5 ms.
func eventually(
    within limit: Duration = .seconds(30), _ condition: @Sendable () async -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + limit
    let startedCancelled = Task.isCancelled
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        if startedCancelled {
            // `Task.sleep` throws immediately on a cancelled task without
            // sleeping or yielding, which spins a cooperative thread for the
            // full deadline. Sleep in a detached (uncancelled) task instead.
            await Task.detached {
                do { try await Task.sleep(for: .milliseconds(5)) } catch {}
            }.value
        } else {
            do {
                try await Task.sleep(for: .milliseconds(5))
            } catch {
                break
            }
        }
    }
    return await condition()
}
