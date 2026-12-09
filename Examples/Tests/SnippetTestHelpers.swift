/// Whether `condition` holds within `limit`, checking every 5 ms.
func eventually(
    within limit: Duration = .seconds(30), _ condition: @Sendable () async -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + limit
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        if Task.isCancelled {
            // `Task.sleep` throws immediately on a cancelled task without
            // sleeping or yielding, which spins a cooperative thread for the
            // full deadline. Sleep in a detached (uncancelled) task instead.
            await Task.detached { try? await Task.sleep(for: .milliseconds(5)) }.value
        } else {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
    return await condition()
}
