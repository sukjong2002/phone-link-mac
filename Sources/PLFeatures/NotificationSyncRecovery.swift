import Foundation

public struct NotificationSyncRecovery: Sendable {
    public private(set) var lastSuccess: Date?
    public private(set) var isDelayed = false
    private var consecutiveFailures = 0
    private var reconnectAttempts = 0
    private var reconnectAfter: ContinuousClock.Instant?

    public init() {}

    public mutating func beginSession() {
        consecutiveFailures = 0
    }

    public mutating func recordSuccess(at date: Date = .now) {
        lastSuccess = date
        isDelayed = false
        consecutiveFailures = 0
        reconnectAttempts = 0
        reconnectAfter = nil
    }

    public mutating func recordFailure(recoverable: Bool) {
        isDelayed = true
        consecutiveFailures = recoverable ? min(consecutiveFailures + 1, 2) : 0
    }

    public func needsReconnect(at now: ContinuousClock.Instant) -> Bool {
        consecutiveFailures >= 2 && (reconnectAfter.map { now >= $0 } ?? true)
    }

    public mutating func requestReconnect(at now: ContinuousClock.Instant) -> Bool {
        guard needsReconnect(at: now) else { return false }
        let delays = [60, 120, 300]
        reconnectAfter = now + .seconds(delays[reconnectAttempts])
        reconnectAttempts = min(reconnectAttempts + 1, delays.count - 1)
        consecutiveFailures = 0
        return true
    }
}
