import Core
import Foundation
import Testing
@testable import Doze

private let launchBase = Date(timeIntervalSince1970: 1_800_000_000)

private func launchTime(_ minutes: Int) -> Date {
    launchBase.addingTimeInterval(Double(minutes) * 60)
}

private func launchEntry(
    _ name: String,
    pid: Int32,
    launched: Date,
    identifier: String? = nil,
    bytes: UInt64? = nil
) -> Entry {
    Entry(
        key: Key(pid: pid, launched: launched),
        identifier: identifier ?? "com.example.\(name.lowercased())",
        name: name,
        bytes: bytes
    )
}

@Suite("Сортировка по запуску")
struct LaunchSortTests {
    @Test("Три режима сортировки доступны подряд с русскими названиями")
    func threeModesHaveTitlesAndOrder() {
        #expect(MenuSortOrder.allCases.map(\.title) == ["По простою", "По запуску", "По памяти"])
    }

    @Test("Режим «По запуску» читается из существующей настройки сортировки")
    func launchModeIsReadFromExistingSetting() {
        let suiteName = "DozeLaunchSortTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            Issue.record("Не удалось открыть отдельный домен UserDefaults")
            return
        }
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set("launch", forKey: MenuSettings.StorageKey.sortOrder)
        let settings = MenuSettings(defaults: defaults)

        #expect(settings.sortOrder.title == "По запуску")
    }

    @Test("Режим «По запуску» записывается в существующую настройку и переживает перезапуск")
    func launchModeIsPersistedByMenuSettings() {
        let suiteName = "DozeLaunchSortTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            Issue.record("Не удалось открыть отдельный домен UserDefaults")
            return
        }
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = MenuSettings(defaults: defaults)
        settings.threshold = .twoHours
        settings.sortOrder = .launch
        settings.exclude(identifier: "com.example.Editor")

        #expect(defaults.string(forKey: MenuSettings.StorageKey.sortOrder) == "launch")

        let reloaded = MenuSettings(defaults: defaults)
        #expect(reloaded.sortOrder == .launch)
        #expect(reloaded.sortOrder.title == "По запуску")
        #expect(reloaded.threshold == .twoHours)
        #expect(reloaded.excludedIdentifiers == Set(["com.example.Editor"]))

        reloaded.sortOrder = .memory
        #expect(defaults.string(forKey: MenuSettings.StorageKey.sortOrder) == "memory")
        #expect(MenuSettings(defaults: defaults).sortOrder == .memory)
    }

    @Test("По запуску сортирует по дате запуска возрастающе, включая активную строку")
    func launchSortsByLaunchDateIncludingActive() {
        let active = launchEntry("Active", pid: 101, launched: launchTime(-240))
        let middle = launchEntry("Middle", pid: 102, launched: launchTime(-120))
        let recent = launchEntry("Recent", pid: 103, launched: launchTime(-30))
        let apps = [recent, active, middle]

        var tracker = Tracker()
        tracker.update(apps, active: active.key, now: launchBase)

        let idle = MenuSnapshot(
            tracker: tracker,
            at: launchTime(10),
            thresholdMinutes: 60,
            sortOrder: .idle
        )
        let byLaunch = MenuSnapshot(
            tracker: tracker,
            at: launchTime(10),
            thresholdMinutes: 60,
            sortOrder: .launch
        )

        #expect(idle.rows.map(\.entry.name) == ["Middle", "Recent", "Active"])
        #expect(byLaunch.rows.map(\.entry.name) == ["Active", "Middle", "Recent"])
        #expect(
            byLaunch.rows.map(\.entry.key.launched)
                == [active.key.launched, middle.key.launched, recent.key.launched]
        )
        #expect(byLaunch.rows.first?.entry.key == active.key)
        #expect(byLaunch.rows.first?.minutes == 0)
        #expect(byLaunch.rows.first?.isLowerBound == false)
    }

    @Test("Равные даты запуска упорядочены детерминированно")
    func launchTiesAreDeterministic() {
        let shared = launchTime(-45)
        let beta = launchEntry(
            "Beta",
            pid: 112,
            launched: shared,
            identifier: "com.example.beta"
        )
        let alphaZ = launchEntry(
            "Alpha",
            pid: 111,
            launched: shared,
            identifier: "com.example.alpha.z"
        )
        let alphaAHighPID = launchEntry(
            "Alpha",
            pid: 132,
            launched: shared,
            identifier: "com.example.alpha.a"
        )
        let alphaALowPID = launchEntry(
            "Alpha",
            pid: 130,
            launched: shared,
            identifier: "com.example.alpha.a"
        )
        let apps = [beta, alphaZ, alphaAHighPID, alphaALowPID]

        var tracker = Tracker()
        tracker.update(apps, active: beta.key, now: launchBase)

        let byLaunch = MenuSnapshot(
            tracker: tracker,
            at: launchTime(5),
            thresholdMinutes: 60,
            sortOrder: .launch
        )
        let again = MenuSnapshot(
            tracker: tracker,
            at: launchTime(5),
            thresholdMinutes: 60,
            sortOrder: .launch
        )

        // При равных датах: имя, затем идентификатор, затем PID.
        #expect(byLaunch.rows.map(\.entry.name) == ["Alpha", "Alpha", "Alpha", "Beta"])
        #expect(
            byLaunch.rows.map(\.entry.key.pid)
                == [alphaALowPID.key.pid, alphaAHighPID.key.pid, alphaZ.key.pid, beta.key.pid]
        )
        #expect(byLaunch.rows == again.rows)

        // Другой порядок исходного массива не меняет результат.
        var reversedTracker = Tracker()
        reversedTracker.update(Array(apps.reversed()), active: beta.key, now: launchBase)
        let fromReversed = MenuSnapshot(
            tracker: reversedTracker,
            at: launchTime(5),
            thresholdMinutes: 60,
            sortOrder: .launch
        )
        #expect(fromReversed.rows.map(\.entry.key.pid) == byLaunch.rows.map(\.entry.key.pid))
    }

    @Test("По запуску сохраняет метрики, выбор и состояния выхода, не меняя Tracker")
    func launchSnapshotPreservesMetricsAndTracker() {
        // Даты запуска нарочно противоположны порядку простоя.
        let old = launchEntry("Old", pid: 201, launched: launchTime(-10), bytes: 10)
        let middle = launchEntry("Middle", pid: 202, launched: launchTime(-20), bytes: 500)
        let young = launchEntry("Young", pid: 203, launched: launchTime(-30), bytes: 100)
        let active = launchEntry("Active", pid: 204, launched: launchTime(-40), bytes: nil)
        let apps = [old, middle, young, active]

        var tracker = Tracker()
        tracker.update(apps, active: old.key, now: launchTime(0))
        tracker.update(apps, active: active.key, now: launchTime(0))
        tracker.update(apps, active: middle.key, now: launchTime(60))
        tracker.update(apps, active: active.key, now: launchTime(60))
        tracker.update(apps, active: young.key, now: launchTime(100))
        tracker.update(apps, active: active.key, now: launchTime(100))
        tracker.select(minMinutes: 60)

        let idleBefore = tracker.rows(at: launchTime(140))
        let selectedBefore = tracker.selected
        let pending: Set<Key> = [middle.key]
        let failed: Set<Key> = [young.key]

        let idle = MenuSnapshot(
            tracker: tracker,
            at: launchTime(140),
            thresholdMinutes: 60,
            sortOrder: .idle,
            pending: pending,
            failed: failed
        )
        let byLaunch = MenuSnapshot(
            tracker: tracker,
            at: launchTime(140),
            thresholdMinutes: 60,
            sortOrder: .launch,
            pending: pending,
            failed: failed
        )
        let byMemory = MenuSnapshot(
            tracker: tracker,
            at: launchTime(140),
            thresholdMinutes: 60,
            sortOrder: .memory
        )

        #expect(idle.rows.map(\.entry.name) == ["Old", "Middle", "Young", "Active"])
        #expect(byLaunch.rows.map(\.entry.name) == ["Active", "Young", "Middle", "Old"])
        #expect(byMemory.rows.map(\.entry.name) == ["Middle", "Young", "Old", "Active"])

        #expect(byLaunch.rows.map(\.minutes) == [0, 40, 80, 140])
        #expect(byLaunch.rows.map(\.isLowerBound) == [false, false, false, false])
        #expect(
            byLaunch.rows.sorted { $0.entry.key.pid < $1.entry.key.pid }
                == idle.rows.sorted { $0.entry.key.pid < $1.entry.key.pid }
        )

        #expect(selectedBefore == Set([old.key]))
        #expect(byLaunch.selected == idle.selected)
        #expect(byLaunch.selected == selectedBefore)
        #expect(byLaunch.pending == pending)
        #expect(byLaunch.failed == failed)
        #expect(byLaunch.reachedCount == 2)
        #expect(byLaunch.reachedCount == idle.reachedCount)
        #expect(byLaunch.selection == idle.selection)
        #expect(byLaunch.selection.text == "Выбрано: 1 · известно 10 Б")

        // Снимок по запуску не изменяет модель и её обычный порядок.
        #expect(tracker.rows(at: launchTime(140)) == idleBefore)
        #expect(tracker.selected == selectedBefore)
    }

    @Test("Отметка «По запуску» показывает системную дату запуска у любой строки")
    func launchHistoryNoteCoversEveryKindOfRow() {
        let now = launchBase
        let launched = launchTime(-185)
        let activeRow = Row(
            entry: launchEntry("Active", pid: 301, launched: launched),
            minutes: 0,
            isLowerBound: false,
            isSelectable: false
        )
        let exactRow = Row(
            entry: launchEntry("Exact", pid: 302, launched: launched),
            minutes: 120,
            isLowerBound: false,
            isSelectable: true
        )
        let lowerBoundRow = Row(
            entry: launchEntry("Lower", pid: 303, launched: launched),
            minutes: 5,
            isLowerBound: true,
            isSelectable: true
        )

        for row in [activeRow, exactRow, lowerBoundRow] {
            let note = launchHistoryNote(for: row, at: now)

            #expect(note.text == HistoryText.launch(launched, at: now))
            #expect(note.help == HistoryText.launchHelp(launched))
            #expect(note.text.contains("Запущено"))
            #expect(note.help.contains("Последняя доступная отметка"))
        }
    }

    @Test("В режиме «По запуску» отметка есть у каждой строки снимка, включая активную")
    func everyLaunchSnapshotRowGetsLaunchNote() {
        let first = launchEntry("First", pid: 311, launched: launchTime(-180))
        let active = launchEntry("Active", pid: 312, launched: launchTime(-90))
        let background = launchEntry("Background", pid: 313, launched: launchTime(-30))
        let apps = [background, first, active]

        var tracker = Tracker()
        tracker.update(apps, active: first.key, now: launchTime(0))
        tracker.update(apps, active: active.key, now: launchTime(5))

        let now = launchTime(65)
        let snapshot = MenuSnapshot(
            tracker: tracker,
            at: now,
            thresholdMinutes: 60,
            sortOrder: .launch
        )

        #expect(snapshot.rows.count == 3)
        #expect(snapshot.rows.contains { $0.entry.key == active.key && $0.minutes == 0 })

        for row in snapshot.rows {
            let note = launchHistoryNote(for: row, at: now)
            #expect(note.text == HistoryText.launch(row.entry.key.launched, at: now))
            #expect(note.help == HistoryText.launchHelp(row.entry.key.launched))
        }
    }
}
