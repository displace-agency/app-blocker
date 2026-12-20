import Foundation
import FocusGuardShared

/// Persisted focus-session state stored in `.session`.
/// Field names match the daemon's on-disk JSON schema for backward compatibility.
public struct SessionState: Codable, Equatable, Sendable {
    public var startWall: Double
    public var endWall: Double
    public var bootId: String
    public var endMonotonic: UInt64
    public var minutes: Int

    public init(startWall: Double, endWall: Double, bootId: String, endMonotonic: UInt64, minutes: Int) {
        self.startWall = startWall
        self.endWall = endWall
        self.bootId = bootId
        self.endMonotonic = endMonotonic
        self.minutes = minutes
    }
}

/// Result of a session start/extend decision.
public struct SessionTransition: Equatable, Sendable {
    public var state: SessionState
    /// True when an already-active session was extended rather than started fresh.
    public var extended: Bool

    public init(state: SessionState, extended: Bool) {
        self.state = state
        self.extended = extended
    }
}

/// Pure enforcement invariants that prevent weakening FocusGuard without an earned unlock.
public enum LockPolicy {
    private static let nanosPerMinute: UInt64 = 60 * 1_000_000_000

    /// Active if the wall clock OR the monotonic clock says so (whichever is later).
    /// Clock rewinds can only extend a session, never shorten it.
    public static func isSessionActive(
        _ session: SessionState,
        nowWall: Double,
        bootId: String,
        nowMonotonic: UInt64
    ) -> Bool {
        let wallActive = nowWall < session.endWall
        let monoActive = session.bootId == bootId && nowMonotonic < session.endMonotonic
        return wallActive || monoActive
    }

    /// Starts a new focus session, or strictly extends an active one.
    /// Never shortens or overwrites a running session. On the same boot, a request must
    /// strictly extend `endMonotonic` so jumping the wall clock forward cannot mask a
    /// shorter request as an extension; `endWall` never moves earlier either.
    public static func startOrExtendSession(
        existing: SessionState?,
        minutes: Int,
        nowWall: Double,
        bootId: String,
        nowMonotonic: UInt64
    ) -> Result<SessionTransition, CommandError> {
        let clamped = min(FocusGuardConfig.maxSessionMinutes, max(FocusGuardConfig.minSessionMinutes, minutes))
        let durationSecs = Double(clamped * 60)
        let durationNanos = UInt64(clamped) * nanosPerMinute
        let proposedEndWall = nowWall + durationSecs
        let (monoSum, overflow) = nowMonotonic.addingReportingOverflow(durationNanos)
        let proposedEndMonotonic = overflow ? UInt64.max : monoSum

        guard let current = existing,
              isSessionActive(current, nowWall: nowWall, bootId: bootId, nowMonotonic: nowMonotonic) else {
            let fresh = SessionState(
                startWall: nowWall,
                endWall: proposedEndWall,
                bootId: bootId,
                endMonotonic: proposedEndMonotonic,
                minutes: clamped
            )
            return .success(SessionTransition(state: fresh, extended: false))
        }

        if current.bootId == bootId {
            // Same boot: must strictly extend real monotonic time.
            guard proposedEndMonotonic > current.endMonotonic else {
                return .failure(.sessionActive)
            }
            let addedNanos = proposedEndMonotonic - current.endMonotonic
            let addedMinutes = max(0, Int((addedNanos + (nanosPerMinute / 2)) / nanosPerMinute))
            let extended = SessionState(
                startWall: current.startWall,
                endWall: max(current.endWall, proposedEndWall),
                bootId: bootId,
                endMonotonic: proposedEndMonotonic,
                minutes: max(current.minutes, current.minutes + addedMinutes)
            )
            return .success(SessionTransition(state: extended, extended: true))
        } else {
            // Across reboot: previous monotonic clock is incomparable; only wall end applies.
            guard proposedEndWall > current.endWall else {
                return .failure(.sessionActive)
            }
            let addedMinutes = max(0, Int(((proposedEndWall - current.endWall) / 60.0).rounded()))
            let extended = SessionState(
                startWall: current.startWall,
                endWall: proposedEndWall,
                bootId: bootId,
                endMonotonic: proposedEndMonotonic,
                minutes: max(current.minutes, current.minutes + addedMinutes)
            )
            return .success(SessionTransition(state: extended, extended: true))
        }
    }

    /// Baseline lock state when no focus session, pending unlock, or earned cooldown is active.
    /// FocusGuard stays locked at baseline regardless of whether schedules exist: adding a
    /// first schedule must never unblock sites outside its window. Schedules act strictly as
    /// recurring auto-relock windows (cancelling any open unlock/cooldown on rising edge).
    public static func baselineLocked(schedules: [Schedule], scheduleActive: Bool) -> Bool {
        true
    }

    /// True if moving from `existing` schedules to `candidate` would loosen enforcement at any
    /// minute of the week (either dropping baseline lock or losing any covered schedule minute).
    public static func wouldLoosenSchedules(existing: [Schedule], candidate: [Schedule]) -> Bool {
        if baselineLocked(schedules: existing, scheduleActive: false)
            && !baselineLocked(schedules: candidate, scheduleActive: false) {
            return true
        }
        let before = ScheduleMath.coveredMinutes(existing)
        let after = ScheduleMath.coveredMinutes(candidate)
        return !before.isSubset(of: after)
    }

    /// Validates adding a schedule without ever allowing silent overwrites or loosening
    /// while locked/active without an earned unlock.
    /// - Refuses invalid schedules or empty IDs.
    /// - Always refuses an existing schedule ID (never overwrites in place).
    /// - Refuses any schedule change that would loosen enforcement without an earned unlock.
    public static func addSchedule(
        existing: [Schedule],
        adding candidate: Schedule,
        earnedUnlock: Bool,
        sessionActive: Bool
    ) -> Result<[Schedule], CommandError> {
        let trimmedId = candidate.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedId.isEmpty, ScheduleMath.isValid(candidate) else {
            return .failure(.invalidArgument)
        }
        if existing.contains(where: { $0.id == candidate.id }) {
            if sessionActive { return .failure(.sessionActive) }
            return .failure(earnedUnlock ? .invalidArgument : .lockedState)
        }
        let next = existing + [candidate]
        if !earnedUnlock && wouldLoosenSchedules(existing: existing, candidate: next) {
            return .failure(sessionActive ? .sessionActive : .lockedState)
        }
        return .success(next)
    }
}
