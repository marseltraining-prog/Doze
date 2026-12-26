import Foundation
import Testing

@testable import Core

private let resumeStart = Date(timeIntervalSinceReferenceDate: 800_000_000)

private func resumeEntry(
    _ name: String,
    pid: Int32,
    launched: Date = resumeStart,
    identifier: String? = nil
) -> Entry {
    Entry(
        key: Key(pid: pid, launched: launched),
        identifier: identifier ?? "com.example.\(name.lowercased())",
        name: name,
        bytes: nil
    )
}

@Suite("Restored idle time")
struct ResumeTests {
    @Test("Row keeps estimatedMinutes optional and defaults it to nil")
    func rowEstimatedMinutesDefaultsToNil() {
        let entry = resumeEntry("Sample", pid: 10)
        let plain = Row(
            entry: entry,
            minutes: 7,
            isLowerBound: false,
            isSelectable: true
        )
        #expect(plain.estimatedMinutes == nil)

        let restored = Row(
            entry: entry,
            minutes: 2,
            isLowerBound: true,
            isSelectable: true,
            estimatedMinutes: 90
        )
        #expect(restored.minutes == 2)
        #expect(restored.estimatedMinutes == 90)
        #expect(restored.isLowerBound)
    }

    @Test("Restored estimate includes the gap while minutes stay confirmed")
    func restoredEstimateGrowsSeparatelyFromConfirmedMinutes() throws {
        let launch = resumeStart
        let firstObserved = launch.addingTimeInterval(60)
        let restart = launch.addingTimeInterval(3_660)
        let restored = resumeEntry("Restored", pid: 20, launched: launch)
        let active = resumeEntry("Active", pid: 21, launched: launch)
        let apps = [restored, active]

        var tracker = Tracker()
        tracker.update(
            apps,
            active: active.key,
            now: restart,
            restoredIdleStarts: [restored.key: firstObserved]
        )

        var row = try #require(tracker.rows(at: restart).first { $0.entry.key == restored.key })
        #expect(row.minutes == 0)
        #expect(row.estimatedMinutes == 60)
        #expect(row.isLowerBound)
        #expect(row.isSelectable)

        row = try #require(
            tracker.rows(at: restart.addingTimeInterval(5 * 60))
                .first { $0.entry.key == restored.key }
        )
        #expect(row.minutes == 5)
        #expect(row.estimatedMinutes == 65)

        tracker.select(minMinutes: 60)
        #expect(tracker.selected.isEmpty)

        tracker.update(
            apps,
            active: active.key,
            now: restart.addingTimeInterval(59 * 60),
            restoredIdleStarts: [restored.key: firstObserved]
        )
        row = try #require(tracker.rows(at: restart.addingTimeInterval(59 * 60)).first { $0.entry.key == restored.key })
        #expect(row.minutes == 59)
        #expect(row.estimatedMinutes == 119)
        tracker.select(minMinutes: 60)
        #expect(tracker.selected.isEmpty)

        tracker.update(
            apps,
            active: active.key,
            now: restart.addingTimeInterval(60 * 60),
            restoredIdleStarts: [restored.key: firstObserved]
        )
        row = try #require(tracker.rows(at: restart.addingTimeInterval(60 * 60)).first { $0.entry.key == restored.key })
        #expect(row.minutes == 60)
        #expect(row.estimatedMinutes == 120)
        tracker.select(minMinutes: 60)
        #expect(tracker.selected == [restored.key])
    }

    @Test("A later update never turns a regular idle observation into a restored one")
    func ordinaryObservationDoesNotAdoptRestoredStartOnRefresh() throws {
        let launch = resumeStart
        let idle = resumeEntry("Idle", pid: 30, launched: launch)
        let active = resumeEntry("Active", pid: 31, launched: launch)
        let apps = [idle, active]

        var tracker = Tracker()
        tracker.update(apps, active: active.key, now: launch)
        let later = launch.addingTimeInterval(30 * 60)

        var row = try #require(tracker.rows(at: later).first { $0.entry.key == idle.key })
        #expect(row.minutes == 30)
        #expect(row.estimatedMinutes == nil)
        #expect(row.isLowerBound)

        // Even if a caller keeps passing the stored start, this instance was
        // already observed continuously in this Tracker.
        tracker.update(
            apps,
            active: active.key,
            now: later,
            restoredIdleStarts: [idle.key: launch]
        )
        row = try #require(tracker.rows(at: later).first { $0.entry.key == idle.key })
        #expect(row.minutes == 30)
        #expect(row.estimatedMinutes == nil)
        #expect(row.isLowerBound)
    }

    @Test("Returning to a restored app removes its estimate and a later idle starts fresh")
    func returnClearsEstimateAndNextIdleIsConfirmed() throws {
        let launch = resumeStart
        let firstObserved = launch.addingTimeInterval(60)
        let restart = launch.addingTimeInterval(3_660)
        let restored = resumeEntry("Restored", pid: 40, launched: launch)
        let active = resumeEntry("Active", pid: 41, launched: launch)
        let apps = [restored, active]

        var tracker = Tracker()
        tracker.update(
            apps,
            active: active.key,
            now: restart,
            restoredIdleStarts: [restored.key: firstObserved]
        )

        let returnAt = restart.addingTimeInterval(65 * 60)
        tracker.update(apps, active: restored.key, now: returnAt)
        var row = try #require(tracker.rows(at: returnAt).first { $0.entry.key == restored.key })
        #expect(row.minutes == 0)
        #expect(row.estimatedMinutes == nil)
        #expect(!row.isLowerBound)
        #expect(!row.isSelectable)

        let leaveAt = returnAt.addingTimeInterval(5 * 60)
        tracker.update(apps, active: active.key, now: leaveAt)
        row = try #require(tracker.rows(at: leaveAt).first { $0.entry.key == restored.key })
        #expect(row.minutes == 0)
        #expect(row.estimatedMinutes == nil)
        #expect(!row.isLowerBound)
        #expect(row.isSelectable)

        row = try #require(
            tracker.rows(at: leaveAt.addingTimeInterval(7 * 60))
                .first { $0.entry.key == restored.key }
        )
        #expect(row.minutes == 7)
        #expect(row.estimatedMinutes == nil)
        #expect(!row.isLowerBound)
    }

    @Test("An active app ignores a stored idle start")
    func activeAppIgnoresRestoredStart() throws {
        let launch = resumeStart
        let firstObserved = launch.addingTimeInterval(60)
        let restart = launch.addingTimeInterval(3_660)
        let active = resumeEntry("Active", pid: 50, launched: launch)
        let other = resumeEntry("Other", pid: 51, launched: launch)

        var tracker = Tracker()
        tracker.update(
            [active, other],
            active: active.key,
            now: restart,
            restoredIdleStarts: [active.key: firstObserved]
        )
        let row = try #require(tracker.rows(at: restart).first { $0.entry.key == active.key })
        #expect(row.minutes == 0)
        #expect(row.estimatedMinutes == nil)
        #expect(!row.isLowerBound)
    }

    @Test("Idle sorting uses estimatedMinutes when present and minutes otherwise")
    func idleSortUsesEstimatedThenConfirmedTime() {
        let launch = resumeStart
        let ordinary = resumeEntry("Ordinary", pid: 60, launched: launch)
        let active = resumeEntry("Active", pid: 61, launched: launch)

        let largeRestoreLaunch = launch.addingTimeInterval(-7_200)
        let largeRestore = resumeEntry("Large Restore", pid: 62, launched: largeRestoreLaunch)
        let largeRestoreStart = launch.addingTimeInterval(-3_600)
        let restart = launch.addingTimeInterval(3_600)

        var tracker = Tracker()
        tracker.update([ordinary, active], active: active.key, now: launch)
        tracker.update(
            [ordinary, largeRestore, active],
            active: active.key,
            now: restart,
            restoredIdleStarts: [largeRestore.key: largeRestoreStart]
        )

        var rows = tracker.rows(at: restart, sort: .idle)
        #expect(rows.map(\.entry.name) == ["Large Restore", "Ordinary", "Active"])
        #expect(rows.map(\.minutes) == [0, 60, 0])
        #expect(rows.map(\.estimatedMinutes) == [120, nil, nil])

        let smallRestoreLaunch = launch.addingTimeInterval(-3_600)
        let smallRestore = resumeEntry("Small Restore", pid: 63, launched: smallRestoreLaunch)
        let smallRestoreStart = launch.addingTimeInterval(3_000)
        var second = Tracker()
        second.update([ordinary, active], active: active.key, now: launch)
        second.update(
            [ordinary, smallRestore, active],
            active: active.key,
            now: restart,
            restoredIdleStarts: [smallRestore.key: smallRestoreStart]
        )

        rows = second.rows(at: restart, sort: .idle)
        #expect(rows.map(\.entry.name) == ["Ordinary", "Small Restore", "Active"])
        #expect(rows.map(\.minutes) == [60, 0, 0])
        #expect(rows.map(\.estimatedMinutes) == [nil, 10, nil])
    }
}
