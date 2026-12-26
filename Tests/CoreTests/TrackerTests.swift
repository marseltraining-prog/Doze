import Foundation
import Testing

import Core

// Relative minutes from a fixed past instant keep the tests independent of the
// machine's clock and time zone. In the comments, time(0) is taken as 09:00.
private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

private func time(_ minutes: Int) -> Date {
    baseDate.addingTimeInterval(Double(minutes) * 60)
}

private func entry(
    _ name: String,
    pid: Int32,
    launchedMinutes: Int,
    identifier: String? = nil,
    bytes: UInt64? = nil
) -> Entry {
    Entry(
        key: Key(pid: pid, launched: time(launchedMinutes)),
        identifier: identifier ?? "com.example.\(name.lowercased())",
        name: name,
        bytes: bytes
    )
}

private func row(_ key: Key, in rows: [Row]) -> Row? {
    rows.first { $0.entry.key == key }
}

@Suite("Tracker")
struct TrackerTests {
    @Test("Idle time counts wall-clock minutes from the switch without intermediate events")
    func wallClockIdleTime() {
        let editor = entry("Editor", pid: 101, launchedMinutes: -120)
        let browser = entry("Browser", pid: 202, launchedMinutes: -90)
        var tracker = Tracker()
        tracker.update([editor, browser], active: editor.key, now: time(0))
        // 09:00: the user leaves the editor for the browser. No events follow.
        tracker.update([editor, browser], active: browser.key, now: time(0))

        // 16:15, seven hours and fifteen minutes later.
        let rows = tracker.rows(at: time(435))
        #expect(row(editor.key, in: rows)?.minutes == 435)
        #expect(row(editor.key, in: rows)?.isLowerBound == false)
        #expect(row(editor.key, in: rows)?.isSelectable == true)
        #expect(row(browser.key, in: rows)?.minutes == 0)
        #expect(row(browser.key, in: rows)?.isLowerBound == false)
        #expect(row(browser.key, in: rows)?.isSelectable == false)

        // A three-day gap, including any sleep, is 4320 minutes with no updates.
        let threeDaysLater = tracker.rows(at: time(4320))
        #expect(row(editor.key, in: threeDaysLater)?.minutes == 4320)
        #expect(row(editor.key, in: threeDaysLater)?.isLowerBound == false)
    }

    @Test("Background updates and reading the menu do not reset idle time")
    func backgroundUpdatesAndMenuReadsDoNotReset() {
        let editor = entry("Editor", pid: 101, launchedMinutes: -120)
        let browser = entry("Browser", pid: 202, launchedMinutes: -90)
        var tracker = Tracker()
        tracker.update([editor, browser], active: editor.key, now: time(0))
        tracker.update([editor, browser], active: browser.key, now: time(0))

        // Observing the same active app while the editor works in the background.
        tracker.update([editor, browser], active: browser.key, now: time(60))
        #expect(row(editor.key, in: tracker.rows(at: time(60)))?.minutes == 60)

        // Opening the menu reads rows; it must not move the start of idle time.
        let firstRead = tracker.rows(at: time(90))
        let secondRead = tracker.rows(at: time(90))
        #expect(row(editor.key, in: firstRead)?.minutes == 90)
        #expect(row(editor.key, in: secondRead)?.minutes == 90)
        #expect(firstRead == secondRead)

        // Another refresh with the same active app leaves the timer untouched.
        tracker.update([editor, browser], active: browser.key, now: time(120))
        #expect(row(editor.key, in: tracker.rows(at: time(120)))?.minutes == 120)
        #expect(row(editor.key, in: tracker.rows(at: time(120)))?.isSelectable == true)
        #expect(row(browser.key, in: tracker.rows(at: time(120)))?.minutes == 0)
        #expect(row(browser.key, in: tracker.rows(at: time(120)))?.isSelectable == false)
    }

    @Test("Already-open apps count a lower bound from first observation, not process launch")
    func firstSnapshotUsesLowerBound() {
        let a = entry("A", pid: 1, launchedMinutes: -120)
        let b = entry("B", pid: 2, launchedMinutes: -60)
        let c = entry("C", pid: 3, launchedMinutes: -30)
        let apps = [a, b, c]
        var tracker = Tracker()
        // 09:00: A and C were already open in the background; B is active.
        // We did not see when A or C were last used, so their idle time is a
        // lower bound starting at this first observation, not at process launch.
        tracker.update(apps, active: b.key, now: time(0))

        var rows = tracker.rows(at: time(0))
        #expect(row(a.key, in: rows)?.minutes == 0)
        #expect(row(a.key, in: rows)?.isLowerBound == true)
        #expect(row(a.key, in: rows)?.isSelectable == true)
        #expect(row(b.key, in: rows)?.minutes == 0)
        #expect(row(b.key, in: rows)?.isLowerBound == false)
        #expect(row(b.key, in: rows)?.isSelectable == false)
        #expect(row(c.key, in: rows)?.minutes == 0)
        #expect(row(c.key, in: rows)?.isLowerBound == true)
        #expect(row(c.key, in: rows)?.isSelectable == true)

        // 09:10: first observed switch, from B to A. B gets an exact timer.
        tracker.update(apps, active: a.key, now: time(10))
        rows = tracker.rows(at: time(10))
        #expect(row(b.key, in: rows)?.minutes == 0)
        #expect(row(b.key, in: rows)?.isLowerBound == false)
        #expect(row(b.key, in: rows)?.isSelectable == true)
        #expect(row(a.key, in: rows)?.minutes == 0)
        #expect(row(a.key, in: rows)?.isLowerBound == false)
        #expect(row(a.key, in: rows)?.isSelectable == false)
        // C was never observed active, so its lower bound grows from 09:00.
        #expect(row(c.key, in: rows)?.minutes == 10)
        #expect(row(c.key, in: rows)?.isLowerBound == true)

        // Once C is seen active and then left, its timer is exact.
        tracker.update(apps, active: c.key, now: time(15))
        rows = tracker.rows(at: time(15))
        #expect(row(c.key, in: rows)?.minutes == 0)
        #expect(row(c.key, in: rows)?.isLowerBound == false)
        #expect(row(a.key, in: rows)?.minutes == 0)
        #expect(row(a.key, in: rows)?.isLowerBound == false)

        tracker.update(apps, active: a.key, now: time(20))
        rows = tracker.rows(at: time(25))
        #expect(row(c.key, in: rows)?.minutes == 5)
        #expect(row(c.key, in: rows)?.isLowerBound == false)
        // B was left at 09:10; later switches in other apps do not reset its timer.
        #expect(row(b.key, in: rows)?.minutes == 15)
        #expect(row(b.key, in: rows)?.isLowerBound == false)
    }

    @Test("Relaunching with the same PID gets a fresh timer and never inherits selection")
    func relaunchWithSamePIDGetsFreshIdentity() {
        let old = entry("Editor", pid: 4242, launchedMinutes: -180)
        let browser = entry("Browser", pid: 4343, launchedMinutes: -180)
        var tracker = Tracker()
        tracker.update([old, browser], active: browser.key, now: time(0))
        tracker.toggleSelection(for: old.key)
        #expect(tracker.selected == Set([old.key]))

        // A new instance reuses the PID but has a new launch date and key.
        let relaunched = entry("Editor", pid: 4242, launchedMinutes: 25)
        #expect(relaunched.key != old.key)
        tracker.update([relaunched, browser], active: browser.key, now: time(35))

        var rows = tracker.rows(at: time(35))
        #expect(row(old.key, in: rows) == nil)
        #expect(tracker.selected.isEmpty)
        let fresh = row(relaunched.key, in: rows)
        // First seen at 09:35 in the background: a lower bound starts now, not at launch.
        #expect(fresh?.minutes == 0)
        #expect(fresh?.isLowerBound == true)
        #expect(fresh?.isSelectable == true)

        // Observe the new instance active, then leave it.
        tracker.update([relaunched, browser], active: relaunched.key, now: time(36))
        rows = tracker.rows(at: time(36))
        #expect(row(relaunched.key, in: rows)?.minutes == 0)
        #expect(row(relaunched.key, in: rows)?.isSelectable == false)
        #expect(tracker.selected.isEmpty)

        tracker.update([relaunched, browser], active: browser.key, now: time(40))
        rows = tracker.rows(at: time(50))
        #expect(row(relaunched.key, in: rows)?.minutes == 10)
        #expect(row(relaunched.key, in: rows)?.isLowerBound == false)
        #expect(row(relaunched.key, in: rows)?.isSelectable == true)
        #expect(tracker.selected.isEmpty)
    }

    @Test("Returning to a selected app resets its timer and clears its checkmark")
    func returningClearsTimerAndSelection() {
        let a = entry("Editor", pid: 1, launchedMinutes: -120)
        let b = entry("Browser", pid: 2, launchedMinutes: -120)
        var tracker = Tracker()
        tracker.update([a, b], active: b.key, now: time(0))
        tracker.toggleSelection(for: a.key)
        #expect(tracker.selected == Set([a.key]))

        // Return to A at 09:05.
        tracker.update([a, b], active: a.key, now: time(5))
        var rows = tracker.rows(at: time(5))
        #expect(tracker.selected.isEmpty)
        #expect(row(a.key, in: rows)?.minutes == 0)
        #expect(row(a.key, in: rows)?.isLowerBound == false)
        #expect(row(a.key, in: rows)?.isSelectable == false)
        #expect(row(b.key, in: rows)?.minutes == 0)
        #expect(row(b.key, in: rows)?.isLowerBound == false)
        #expect(row(b.key, in: rows)?.isSelectable == true)

        // Leave A at 09:10. It becomes selectable again, but is not re-checked.
        tracker.update([a, b], active: b.key, now: time(10))
        rows = tracker.rows(at: time(15))
        #expect(tracker.selected.isEmpty)
        #expect(row(a.key, in: rows)?.minutes == 5)
        #expect(row(a.key, in: rows)?.isLowerBound == false)
        #expect(row(a.key, in: rows)?.isSelectable == true)
        #expect(row(b.key, in: rows)?.minutes == 0)
        #expect(row(b.key, in: rows)?.isSelectable == false)
    }

    @Test("User exceptions are not selectable and leave selection when excluded")
    func userExceptions() {
        let editor = entry("Editor", pid: 1, launchedMinutes: -120)
        let browser = entry("Browser", pid: 2, launchedMinutes: -120)
        let chat = entry(
            "Chat",
            pid: 3,
            launchedMinutes: -45,
            identifier: "com.example.chat"
        )
        var tracker = Tracker()
        tracker.update([editor, browser, chat], active: browser.key, now: time(0))
        tracker.exclude(identifier: "com.example.chat")

        var rows = tracker.rows(at: time(0))
        #expect(row(chat.key, in: rows)?.isSelectable == false)
        #expect(row(editor.key, in: rows)?.isSelectable == true)

        tracker.selectAll()
        #expect(tracker.selected == Set([editor.key]))
        tracker.toggleSelection(for: chat.key)
        #expect(tracker.selected == Set([editor.key]))
        tracker.clearSelection()
        #expect(tracker.selected.isEmpty)
        tracker.select(minMinutes: 0)
        #expect(tracker.selected == Set([editor.key]))

        tracker.include(identifier: "com.example.chat")
        rows = tracker.rows(at: time(0))
        #expect(row(chat.key, in: rows)?.isSelectable == true)
        tracker.selectAll()
        #expect(tracker.selected == Set([editor.key, chat.key]))

        // Excluding through the menu command removes the checkmark immediately.
        tracker.exclude(identifier: "com.example.chat")
        rows = tracker.rows(at: time(0))
        #expect(row(chat.key, in: rows)?.isSelectable == false)
        #expect(tracker.selected == Set([editor.key]))
        tracker.include(identifier: "com.example.chat")
        rows = tracker.rows(at: time(0))
        #expect(row(chat.key, in: rows)?.isSelectable == true)
        tracker.selectAll()
        #expect(tracker.selected == Set([editor.key, chat.key]))

        // Excluding a currently checked app removes its checkmark immediately.
        tracker.excludedIdentifiers = ["com.example.chat"]
        rows = tracker.rows(at: time(0))
        #expect(row(chat.key, in: rows)?.isSelectable == false)
        #expect(tracker.selected == Set([editor.key]))

        // The exception follows the app identifier, not its name or instance.
        let renamedChat = Entry(
            key: Key(pid: 777, launched: time(5)),
            identifier: "com.example.chat",
            name: "Renamed",
            bytes: nil
        )
        tracker.update([editor, browser, renamedChat], active: browser.key, now: time(5))
        rows = tracker.rows(at: time(5))
        #expect(row(renamedChat.key, in: rows)?.isSelectable == false)
        #expect(tracker.selected == Set([editor.key]))

        // Exceptions supplied at initialization are honored from the first update.
        let other = entry(
            "Other",
            pid: 8,
            launchedMinutes: -120,
            identifier: "com.example.other"
        )
        let otherActive = entry("Active", pid: 9, launchedMinutes: -1)
        var restricted = Tracker(excludedIdentifiers: ["com.example.editor"])
        restricted.update([editor, other, otherActive], active: otherActive.key, now: time(0))
        restricted.selectAll()
        #expect(restricted.selected == Set([other.key]))
        #expect(
            row(editor.key, in: restricted.rows(at: time(0)))?.isSelectable == false
        )
    }

    @Test("Select all takes only available apps; clearing and toggling stay bounded")
    func selectAllAndClear() {
        let a = entry("A", pid: 1, launchedMinutes: -120)
        let b = entry("B", pid: 2, launchedMinutes: -45)
        let active = entry("Active", pid: 3, launchedMinutes: -5)
        let excluded = entry(
            "Excluded",
            pid: 4,
            launchedMinutes: -100,
            identifier: "com.example.excluded"
        )
        var tracker = Tracker(excludedIdentifiers: ["com.example.excluded"])
        tracker.update([a, b, active, excluded], active: active.key, now: time(0))

        tracker.selectAll()
        #expect(tracker.selected == Set([a.key, b.key]))
        tracker.clearSelection()
        #expect(tracker.selected.isEmpty)

        // Active, excluded, and unknown keys cannot be checked.
        tracker.toggleSelection(for: active.key)
        tracker.toggleSelection(for: excluded.key)
        tracker.toggleSelection(for: Key(pid: 999, launched: time(0)))
        #expect(tracker.selected.isEmpty)

        tracker.toggleSelection(for: b.key)
        #expect(tracker.selected == Set([b.key]))
        tracker.toggleSelection(for: b.key)
        #expect(tracker.selected.isEmpty)

        tracker.toggleSelection(for: a.key)
        tracker.selectAll()
        #expect(tracker.selected == Set([a.key, b.key]))
        tracker.clearSelection()
        #expect(tracker.selected.isEmpty)
    }

    @Test("Selection thresholds are inclusive at 30, 60 and 120 minutes and default to 60")
    func inclusiveThresholds() {
        let a30 = entry("A30", pid: 1, launchedMinutes: -600)
        let b60 = entry("B60", pid: 2, launchedMinutes: -600)
        let c120 = entry("C120", pid: 3, launchedMinutes: -600)
        let d29 = entry("D29", pid: 4, launchedMinutes: -600)
        let active = entry("Active", pid: 5, launchedMinutes: -600)
        let apps = [a30, b60, c120, d29, active]
        var tracker = Tracker()

        // Build exact idle starts by simulating observed switches.
        // Final observation is at time(180) = 12:00.
        tracker.update(apps, active: active.key, now: time(0))
        tracker.update(apps, active: c120.key, now: time(60))
        tracker.update(apps, active: active.key, now: time(60))
        tracker.update(apps, active: b60.key, now: time(120))
        tracker.update(apps, active: active.key, now: time(120))
        tracker.update(apps, active: a30.key, now: time(150))
        tracker.update(apps, active: d29.key, now: time(150))
        tracker.update(apps, active: active.key, now: time(151))
        tracker.update(apps, active: active.key, now: time(180))

        let rows = tracker.rows(at: time(180))
        #expect(row(a30.key, in: rows)?.minutes == 30)
        #expect(row(a30.key, in: rows)?.isLowerBound == false)
        #expect(row(b60.key, in: rows)?.minutes == 60)
        #expect(row(b60.key, in: rows)?.isLowerBound == false)
        #expect(row(c120.key, in: rows)?.minutes == 120)
        #expect(row(c120.key, in: rows)?.isLowerBound == false)
        #expect(row(d29.key, in: rows)?.minutes == 29)
        #expect(row(active.key, in: rows)?.minutes == 0)
        #expect(row(active.key, in: rows)?.isSelectable == false)

        tracker.select()
        #expect(tracker.selected == Set([b60.key, c120.key]))
        tracker.select(minMinutes: 30)
        #expect(tracker.selected == Set([a30.key, b60.key, c120.key]))
        tracker.select(minMinutes: 60)
        #expect(tracker.selected == Set([b60.key, c120.key]))
        tracker.select(minMinutes: 120)
        #expect(tracker.selected == Set([c120.key]))
        tracker.select(minMinutes: 121)
        #expect(tracker.selected.isEmpty)

        // Selection is decided at the last update, not by a later rows(at:) read.
        _ = tracker.rows(at: time(1000))
        tracker.select(minMinutes: 30)
        #expect(tracker.selected == Set([a30.key, b60.key, c120.key]))

        // Selecting by threshold replaces a manual selection.
        tracker.toggleSelection(for: d29.key)
        #expect(tracker.selected == Set([a30.key, b60.key, c120.key, d29.key]))
        tracker.select(minMinutes: 60)
        #expect(tracker.selected == Set([b60.key, c120.key]))
    }

    @Test("A lower-bound idle qualifies only when it is known to reach the threshold")
    func lowerBoundThreshold() {
        // Launch dates are deliberately far in the past: only observation starts count.
        let a = entry("A", pid: 1, launchedMinutes: -300)
        let b = entry("B", pid: 2, launchedMinutes: -300)
        let active = entry("Active", pid: 3, launchedMinutes: -300)
        var tracker = Tracker()
        // 09:00: A is already open in the background; B is first seen at 09:01.
        tracker.update([a, active], active: active.key, now: time(0))
        tracker.update([a, b, active], active: active.key, now: time(1))
        // 09:30: A has a 30-minute lower bound, B has 29. Same active app: nothing resets.
        tracker.update([a, b, active], active: active.key, now: time(30))

        let rows = tracker.rows(at: time(30))
        #expect(row(a.key, in: rows)?.minutes == 30)
        #expect(row(a.key, in: rows)?.isLowerBound == true)
        #expect(row(b.key, in: rows)?.minutes == 29)
        #expect(row(b.key, in: rows)?.isLowerBound == true)
        #expect(row(active.key, in: rows)?.minutes == 0)

        tracker.select(minMinutes: 30)
        #expect(tracker.selected == Set([a.key]))
        tracker.select(minMinutes: 29)
        #expect(tracker.selected == Set([a.key, b.key]))
        tracker.select(minMinutes: 31)
        #expect(tracker.selected.isEmpty)
    }

    @Test("Rows sort by idle time descending by default")
    func sortsByIdleTime() {
        let young = entry("Young", pid: 1, launchedMinutes: -10)
        let old = entry("Old", pid: 2, launchedMinutes: -180, bytes: 1)
        let middle = entry("Middle", pid: 3, launchedMinutes: -60, bytes: 1_000_000)
        let active = entry("Active", pid: 4, launchedMinutes: -5)
        let apps = [young, old, middle, active]
        var tracker = Tracker()
        // Build exact idle starts by observing each app active, then switching away:
        // Old leaves at 09:00, Middle at 11:00, Young at 11:50; snapshot at 12:00.
        tracker.update(apps, active: old.key, now: time(0))
        tracker.update(apps, active: active.key, now: time(0))
        tracker.update(apps, active: middle.key, now: time(120))
        tracker.update(apps, active: active.key, now: time(120))
        tracker.update(apps, active: young.key, now: time(170))
        tracker.update(apps, active: active.key, now: time(170))

        let rows = tracker.rows(at: time(180))
        #expect(rows.map(\.entry.name) == ["Old", "Middle", "Young", "Active"])
        #expect(rows.map(\.minutes) == [180, 60, 10, 0])
        #expect(rows.allSatisfy { !$0.isLowerBound })
        #expect(
            tracker.rows(at: time(180), sort: .idle).map(\.entry.key)
                == rows.map(\.entry.key)
        )
    }

    @Test("Memory sort puts known memory first, descending, keeps zero known, and unknown last")
    func sortsByMemory() {
        let unknownOld = entry("UnknownOld", pid: 1, launchedMinutes: -300, bytes: nil)
        let small = entry("Small", pid: 2, launchedMinutes: -200, bytes: 10)
        let big = entry("Big", pid: 3, launchedMinutes: -10, bytes: 500)
        let zero = entry("Zero", pid: 4, launchedMinutes: -20, bytes: 0)
        let mid = entry("Mid", pid: 5, launchedMinutes: -150, bytes: 100)
        let active = entry("Active", pid: 6, launchedMinutes: -1, bytes: nil)
        let apps = [unknownOld, small, big, zero, mid, active]
        var tracker = Tracker()
        // Build exact idle starts: UnknownOld leaves at 09:00, Small at 09:40,
        // Mid at 09:50, Zero at 10:00, Big at 10:10; snapshot at 10:20 (time(300)).
        tracker.update(apps, active: unknownOld.key, now: time(0))
        tracker.update(apps, active: active.key, now: time(0))
        for (app, leave) in [(small, 100), (mid, 150), (zero, 280), (big, 290)] {
            tracker.update(apps, active: app.key, now: time(leave))
            tracker.update(apps, active: active.key, now: time(leave))
        }

        let snapshot = time(300)
        let rows = tracker.rows(at: snapshot, sort: .memory)
        #expect(
            rows.map(\.entry.name)
                == ["Big", "Mid", "Small", "Zero", "UnknownOld", "Active"]
        )
        #expect(rows[3].entry.bytes == 0)
        #expect(rows[4].entry.bytes == nil)
        #expect(rows[5].entry.bytes == nil)
        #expect(rows[4].minutes == 300)
        #expect(rows[5].minutes == 0)
        #expect(rows.allSatisfy { !$0.isLowerBound })
        // The same snapshot, sorted by idle, is a different order.
        #expect(
            tracker.rows(at: snapshot).map(\.entry.name)
                == ["UnknownOld", "Small", "Mid", "Zero", "Big", "Active"]
        )
        #expect(Set(rows.map(\.entry.key)) == Set(apps.map(\.key)))
    }

    @Test("Removed apps leave rows and selection, and a new instance starts fresh")
    func removesStaleAppsAndSelection() {
        let a = entry("A", pid: 1, launchedMinutes: -50)
        let b = entry("B", pid: 2, launchedMinutes: -50)
        var tracker = Tracker()
        tracker.update([a, b], active: b.key, now: time(0))
        tracker.toggleSelection(for: a.key)
        #expect(tracker.selected == Set([a.key]))

        tracker.update([b], active: b.key, now: time(1))
        #expect(tracker.selected.isEmpty)
        #expect(tracker.rows(at: time(1)).map(\.entry.key) == [b.key])

        let aNew = entry("A", pid: 3, launchedMinutes: 1)
        tracker.update([b, aNew], active: b.key, now: time(2))
        let rows = tracker.rows(at: time(2))
        #expect(tracker.selected.isEmpty)
        // aNew was launched at 09:01 but first observed in the background at 09:02.
        #expect(row(aNew.key, in: rows)?.minutes == 0)
        #expect(row(aNew.key, in: rows)?.isLowerBound == true)
        #expect(row(aNew.key, in: rows)?.isSelectable == true)
        #expect(row(a.key, in: rows) == nil)
    }

    @Test("Elapsed minutes never become negative when a clock precedes first observation")
    func clampsClockSkew() {
        let future = entry("Future", pid: 1, launchedMinutes: 5)
        var tracker = Tracker()
        tracker.update([future], active: nil, now: time(0))
        #expect(tracker.rows(at: time(0)).first?.minutes == 0)
        #expect(tracker.rows(at: time(-100)).first?.minutes == 0)
    }
}
