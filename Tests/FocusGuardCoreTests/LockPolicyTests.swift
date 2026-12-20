import XCTest
@testable import FocusGuardCore
import FocusGuardShared

final class LockPolicyTests: XCTestCase {
    private let sec: UInt64 = 1_000_000_000
    private let minNanos: UInt64 = 60 * 1_000_000_000

    // MARK: - Loophole 1: startSession only extends an active session, never shortens/overwrites

    func testStartSessionFreshWhenNoneActive() throws {
        let result = LockPolicy.startOrExtendSession(
            existing: nil,
            minutes: 90,
            nowWall: 10_000,
            bootId: "boot-alpha",
            nowMonotonic: 500 * sec
        )
        let transition = try result.get()
        XCTAssertFalse(transition.extended)
        XCTAssertEqual(transition.state.startWall, 10_000)
        XCTAssertEqual(transition.state.endWall, 10_000 + 5400)
        XCTAssertEqual(transition.state.endMonotonic, 500 * sec + 90 * minNanos)
        XCTAssertEqual(transition.state.minutes, 90)
    }

    func testStartSessionRefusesShorteningActiveSession() {
        let active = SessionState(
            startWall: 10_000,
            endWall: 10_000 + 5400,
            bootId: "boot-alpha",
            endMonotonic: 500 * sec + 90 * minNanos,
            minutes: 90
        )
        // 10 minutes in (80 min left), try starting a 5-min or 25-min session.
        let fiveMin = LockPolicy.startOrExtendSession(
            existing: active,
            minutes: 5,
            nowWall: 10_600,
            bootId: "boot-alpha",
            nowMonotonic: 500 * sec + 10 * minNanos
        )
        XCTAssertEqual(fiveMin, .failure(.sessionActive))

        // Equal remaining duration (80 min) also refuses (no-op / not strictly extending).
        let equalMin = LockPolicy.startOrExtendSession(
            existing: active,
            minutes: 80,
            nowWall: 10_600,
            bootId: "boot-alpha",
            nowMonotonic: 500 * sec + 10 * minNanos
        )
        XCTAssertEqual(equalMin, .failure(.sessionActive))
    }

    func testStartSessionExtendsActiveSessionWhenLonger() throws {
        let active = SessionState(
            startWall: 10_000,
            endWall: 10_000 + 25 * 60,
            bootId: "boot-alpha",
            endMonotonic: 500 * sec + 25 * minNanos,
            minutes: 25
        )
        // 10 minutes in (15 min left), request 90 minutes -> extends end by 75 min.
        let result = LockPolicy.startOrExtendSession(
            existing: active,
            minutes: 90,
            nowWall: 10_600,
            bootId: "boot-alpha",
            nowMonotonic: 500 * sec + 10 * minNanos
        )
        let transition = try result.get()
        XCTAssertTrue(transition.extended)
        XCTAssertEqual(transition.state.startWall, 10_000)
        XCTAssertEqual(transition.state.endWall, 10_600 + 90 * 60)
        XCTAssertEqual(transition.state.endMonotonic, 500 * sec + 100 * minNanos)
        XCTAssertEqual(transition.state.minutes, 100)
    }

    func testStartSessionResistsWallClockJumpForwardAttack() {
        let active = SessionState(
            startWall: 10_000,
            endWall: 10_000 + 90 * 60,
            bootId: "boot-alpha",
            endMonotonic: 500 * sec + 90 * minNanos,
            minutes: 90
        )
        // Wall clock jumped +2h ahead, but only 1 real minute passed (89 min left monotonically).
        // Calling startSession(5) must still be refused so monotonic end cannot be lowered.
        let attack = LockPolicy.startOrExtendSession(
            existing: active,
            minutes: 5,
            nowWall: 10_000 + 7200,
            bootId: "boot-alpha",
            nowMonotonic: 500 * sec + 1 * minNanos
        )
        XCTAssertEqual(attack, .failure(.sessionActive))
    }

    func testStartSessionWallRewindNeverLowersEndWallOnExtend() throws {
        let active = SessionState(
            startWall: 10_000,
            endWall: 10_000 + 30 * 60,
            bootId: "boot-alpha",
            endMonotonic: 500 * sec + 30 * minNanos,
            minutes: 30
        )
        // Wall clock rewound by 2h, but user legitimately requests 90 min (real monotonic extends).
        let result = LockPolicy.startOrExtendSession(
            existing: active,
            minutes: 90,
            nowWall: 10_000 - 7200,
            bootId: "boot-alpha",
            nowMonotonic: 500 * sec + 10 * minNanos
        )
        let transition = try result.get()
        XCTAssertTrue(transition.extended)
        XCTAssertGreaterThanOrEqual(transition.state.endWall, active.endWall)
        XCTAssertEqual(transition.state.endMonotonic, 500 * sec + 100 * minNanos)
    }

    func testStartSessionAcrossRebootRefusesShorterAndExtendsLonger() throws {
        let active = SessionState(
            startWall: 10_000,
            endWall: 10_000 + 90 * 60,
            bootId: "boot-one",
            endMonotonic: 500 * sec + 90 * minNanos,
            minutes: 90
        )
        // After reboot at t = 10_600 (80 min left on wall clock).
        let shorter = LockPolicy.startOrExtendSession(
            existing: active,
            minutes: 25,
            nowWall: 10_600,
            bootId: "boot-two",
            nowMonotonic: 10 * sec
        )
        XCTAssertEqual(shorter, .failure(.sessionActive))

        let longer = try LockPolicy.startOrExtendSession(
            existing: active,
            minutes: 120,
            nowWall: 10_600,
            bootId: "boot-two",
            nowMonotonic: 10 * sec
        ).get()
        XCTAssertTrue(longer.extended)
        XCTAssertEqual(longer.state.bootId, "boot-two")
        XCTAssertEqual(longer.state.endWall, 10_600 + 120 * 60)
        XCTAssertEqual(longer.state.endMonotonic, 10 * sec + 120 * minNanos)
    }

    func testStartSessionStartsFreshOncePreviousExpired() throws {
        let expired = SessionState(
            startWall: 10_000,
            endWall: 10_000 + 25 * 60,
            bootId: "boot-alpha",
            endMonotonic: 500 * sec + 25 * minNanos,
            minutes: 25
        )
        let fresh = try LockPolicy.startOrExtendSession(
            existing: expired,
            minutes: 5,
            nowWall: 10_000 + 30 * 60,
            bootId: "boot-alpha",
            nowMonotonic: 500 * sec + 30 * minNanos
        ).get()
        XCTAssertFalse(fresh.extended)
        XCTAssertEqual(fresh.state.minutes, 5)
    }

    // MARK: - Loophole 2: addSchedule refuses existing IDs and any loosening without earned unlock

    func testAddScheduleRefusesExistingIdWhenLocked() {
        let existing = [Schedule(id: "sched-work", days: [1, 2, 3, 4, 5], start: "09:00", end: "17:00")]
        let narrowReplacement = Schedule(id: "sched-work", days: [1], start: "03:00", end: "03:05")

        let resLocked = LockPolicy.addSchedule(
            existing: existing,
            adding: narrowReplacement,
            earnedUnlock: false,
            sessionActive: false
        )
        XCTAssertEqual(resLocked, .failure(.lockedState))

        let resSession = LockPolicy.addSchedule(
            existing: existing,
            adding: narrowReplacement,
            earnedUnlock: false,
            sessionActive: true
        )
        XCTAssertEqual(resSession, .failure(.sessionActive))
    }

    func testAddScheduleRefusesExistingIdEvenWhenUnlocked() {
        let existing = [Schedule(id: "sched-work", days: [1, 2, 3, 4, 5], start: "09:00", end: "17:00")]
        let sameId = Schedule(id: "sched-work", days: [1, 2, 3, 4, 5], start: "08:00", end: "18:00")

        let res = LockPolicy.addSchedule(
            existing: existing,
            adding: sameId,
            earnedUnlock: true,
            sessionActive: false
        )
        XCTAssertEqual(res, .failure(.invalidArgument))
    }

    func testAddScheduleAcceptsNewValidScheduleWhileLocked() throws {
        let existing = [Schedule(id: "sched-work", days: [1, 2, 3, 4, 5], start: "09:00", end: "17:00")]
        let night = Schedule(id: "sched-night", days: [1, 2, 3, 4, 5], start: "22:00", end: "06:00")

        let updated = try LockPolicy.addSchedule(
            existing: existing,
            adding: night,
            earnedUnlock: false,
            sessionActive: false
        ).get()
        XCTAssertEqual(updated.count, 2)
        XCTAssertEqual(updated.map(\.id), ["sched-work", "sched-night"])
    }

    func testAddScheduleRefusesInvalidOrEmptyId() {
        let emptyId = Schedule(id: "   ", days: [1], start: "09:00", end: "10:00")
        XCTAssertEqual(
            LockPolicy.addSchedule(existing: [], adding: emptyId, earnedUnlock: true, sessionActive: false),
            .failure(.invalidArgument)
        )
        let badWindow = Schedule(id: "sched-bad", days: [1], start: "10:00", end: "10:00")
        XCTAssertEqual(
            LockPolicy.addSchedule(existing: [], adding: badWindow, earnedUnlock: true, sessionActive: false),
            .failure(.invalidArgument)
        )
    }

    func testWouldLoosenDetectsRemovedOrShrunkScheduleCoverage() {
        let full = [Schedule(id: "sched-1", days: [1, 2, 3, 4, 5], start: "09:00", end: "17:00")]
        let shrunk = [Schedule(id: "sched-1", days: [1], start: "03:00", end: "03:05")]
        XCTAssertTrue(LockPolicy.wouldLoosenSchedules(existing: full, candidate: shrunk))
        XCTAssertTrue(LockPolicy.wouldLoosenSchedules(existing: full, candidate: []))

        let widened = full + [Schedule(id: "sched-2", days: [6, 7], start: "10:00", end: "14:00")]
        XCTAssertFalse(LockPolicy.wouldLoosenSchedules(existing: full, candidate: widened))
    }

    // MARK: - Loophole 3: first schedule never unblocks sites outside its window

    func testFirstScheduleDoesNotUnblockOutsideWindow() throws {
        let first = Schedule(id: "sched-first", days: [1], start: "03:00", end: "03:05")

        // Before any schedules exist, baseline is locked.
        XCTAssertTrue(LockPolicy.baselineLocked(schedules: [], scheduleActive: false))

        // Adding the first schedule succeeds (does not loosen baseline).
        let updated = try LockPolicy.addSchedule(
            existing: [],
            adding: first,
            earnedUnlock: false,
            sessionActive: false
        ).get()
        XCTAssertEqual(updated, [first])

        // Outside the first schedule's window, baseline MUST remain locked.
        XCTAssertTrue(LockPolicy.baselineLocked(schedules: updated, scheduleActive: false))
        // Inside the window, baseline is also locked.
        XCTAssertTrue(LockPolicy.baselineLocked(schedules: updated, scheduleActive: true))
    }
}
