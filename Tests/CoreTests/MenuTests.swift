import Core
import Foundation
import Testing

private let menuBase = Date(timeIntervalSince1970: 1_700_000_000)

private func menuTime(_ minutes: Int) -> Date {
    menuBase.addingTimeInterval(Double(minutes) * 60)
}

private func menuEntry(
    _ name: String,
    pid: Int32,
    identifier: String? = nil,
    bytes: UInt64? = nil
) -> Entry {
    Entry(
        key: Key(pid: pid, launched: menuBase.addingTimeInterval(-3_600)),
        identifier: identifier ?? "com.example.\(name.lowercased())",
        name: name,
        bytes: bytes
    )
}

@Suite("Меню")
struct MenuTests {
    // MARK: Форматирование

    @Test("duration пишет часы и минуты компактно, как в примере спецификации")
    func durationFormatting() {
        #expect(duration(435) == "7 ч 15 мин")
        #expect(duration(0) == "0 мин")
        #expect(duration(1) == "1 мин")
        #expect(duration(59) == "59 мин")
        #expect(duration(60) == "1 ч")
        #expect(duration(61) == "1 ч 1 мин")
        #expect(duration(120) == "2 ч")
        #expect(duration(4_320) == "72 ч")
        #expect(duration(-5) == "0 мин")

        #expect(idleText(435, isLowerBound: true) == "не менее 7 ч 15 мин")
        #expect(idleText(435, isLowerBound: false) == "7 ч 15 мин")
        #expect(idleText(0, isLowerBound: true) == "не менее 0 мин")
    }

    @Test("Неизвестная память — прочерк, известные значения — в русских единицах")
    func memoryFormatting() {
        #expect(formatMemory(nil) == "—")
        #expect(formatMemory(0) == "0 Б")
        #expect(formatMemory(512) == "512 Б")
        #expect(formatMemory(1_024) == "1 КБ")
        #expect(formatMemory(1_536) == "1,5 КБ")
        #expect(formatMemory(1_048_576) == "1 МБ")
        #expect(formatMemory(1_572_864) == "1,5 МБ")
        #expect(formatMemory(1_073_741_824) == "1 ГБ")
    }

    // MARK: Выбор и память

    @Test("Сумма учитывает только известные оценки выбранных, а не активное приложение")
    func selectionSummarySumsOnlyKnownValues() {
        let active = menuEntry("Active", pid: 10, bytes: 50)
        let hundred = menuEntry("Hundred", pid: 11, bytes: 100)
        let zero = menuEntry("Zero", pid: 12, bytes: 0)
        let threeHundred = menuEntry("ThreeHundred", pid: 13, bytes: 300)
        let unknown = menuEntry("Unknown", pid: 14, bytes: nil)
        let apps = [active, hundred, zero, threeHundred, unknown]

        var tracker = Tracker()
        tracker.update(apps, active: active.key, now: menuTime(0))
        tracker.selectAll()
        // Active не выбирается; нулевая известная память остаётся известной.
        #expect(tracker.selected == Set([hundred.key, zero.key, threeHundred.key, unknown.key]))

        let snapshot = MenuSnapshot(
            tracker: tracker,
            at: menuTime(10),
            thresholdMinutes: 60
        )
        let summary = snapshot.selection

        #expect(summary.count == 4)
        #expect(summary.knownBytes == 400)
        #expect(summary.knownCount == 3)
        #expect(summary.unknownCount == 1)
        #expect(summary.text == "Выбрано: 4 · известно 400 Б · без оценки: 1")
    }

    @Test("Если известных оценок нет, сумма не подменяется нулём")
    func allUnknownMemoryIsNotZero() {
        let active = menuEntry("Active", pid: 20, bytes: 999)
        let first = menuEntry("First", pid: 21, bytes: nil)
        let second = menuEntry("Second", pid: 22, bytes: nil)

        var tracker = Tracker()
        tracker.update([active, first, second], active: active.key, now: menuTime(0))
        tracker.selectAll()

        let summary = MenuSnapshot(
            tracker: tracker,
            at: menuTime(5),
            thresholdMinutes: 60
        ).selection

        #expect(summary.count == 2)
        #expect(summary.knownCount == 0)
        #expect(summary.knownBytes == 0)
        #expect(summary.unknownCount == 2)
        #expect(summary.text == "Выбрано: 2 · оценки памяти нет")
        #expect(!summary.text.contains("0 Б"))
    }

    @Test("Пустой выбор даёт ноль отмеченных и понятную подпись")
    func emptySelection() {
        let active = menuEntry("Active", pid: 30, bytes: 128)
        var tracker = Tracker()
        tracker.update([active], active: active.key, now: menuTime(0))

        let snapshot = MenuSnapshot(
            tracker: tracker,
            at: menuTime(0),
            thresholdMinutes: 60
        )

        #expect(snapshot.selected.isEmpty)
        #expect(snapshot.selection == MenuSelectionSummary(count: 0, knownBytes: 0, unknownCount: 0))
        #expect(snapshot.selection.text == "Ничего не выбрано")
        #expect(MenuSelectionSummary(count: 0, knownBytes: 9_999, unknownCount: 7).text == "Ничего не выбрано")
    }

    // MARK: Счётчик и порог

    @Test("Счётчик включает порог, учитывает нижнюю границу и не считает исключения")
    func reachedCountIsInclusiveAndSkipsExceptions() {
        let active = menuEntry("Active", pid: 40, bytes: 40)
        let old = menuEntry("Old", pid: 41, bytes: 140)
        let excluded = menuEntry(
            "Excluded",
            pid: 42,
            identifier: "com.example.excluded",
            bytes: 240
        )
        let background = menuEntry("Background", pid: 43, bytes: 340)
        let apps = [active, old, excluded, background]

        var tracker = Tracker()
        // 09:00: Old было активно, остальные уже открыты в фоне.
        tracker.update(apps, active: old.key, now: menuTime(0))
        // 09:00: уходим из Old в Active; Old и Background считаются с 09:00.
        tracker.update(apps, active: active.key, now: menuTime(0))
        tracker.exclude(identifier: excluded.identifier)

        // 09:59: до порога в час никто не дотянул.
        #expect(MenuSnapshot(tracker: tracker, at: menuTime(59), thresholdMinutes: 60).reachedCount == 0)

        // 10:00: Old (точный таймер) и Background (нижняя граница) ровно по 60 мин.
        let atHour = MenuSnapshot(tracker: tracker, at: menuTime(60), thresholdMinutes: 60)
        #expect(atHour.reachedCount == 2)
        #expect(MenuSnapshot.reachedCount(in: tracker, at: menuTime(60), thresholdMinutes: 60) == 2)

        // Excluded тоже набрал бы 60 минут, но не попадает в счётчик.
        let excludedRow = atHour.rows.first { $0.entry.key == excluded.key }
        #expect(excludedRow?.minutes == 60)
        #expect(excludedRow?.isSelectable == false)
        #expect(atHour.rows.contains { $0.entry.key == active.key && $0.minutes == 0 })

        // Другие пороги не влияют на уже посчитанные минуты.
        #expect(MenuSnapshot(tracker: tracker, at: menuTime(120), thresholdMinutes: 30).reachedCount == 2)
        #expect(MenuSnapshot(tracker: tracker, at: menuTime(120), thresholdMinutes: 120).reachedCount == 2)
        #expect(MenuSnapshot(tracker: tracker, at: menuTime(120), thresholdMinutes: 121).reachedCount == 0)
    }

    // MARK: Сортировка и состояния выхода

    @Test("Снимок применяет обе сортировки и передаёт pending/failed без изменений")
    func snapshotSortsAndCarriesQuitStates() {
        let old = menuEntry("Old", pid: 50, bytes: 10)
        let middle = menuEntry("Middle", pid: 51, bytes: 500)
        let young = menuEntry("Young", pid: 52, bytes: 100)
        let active = menuEntry("Active", pid: 53, bytes: nil)
        let apps = [old, middle, young, active]

        var tracker = Tracker()
        tracker.update(apps, active: old.key, now: menuTime(0))
        tracker.update(apps, active: active.key, now: menuTime(0))
        tracker.update(apps, active: middle.key, now: menuTime(60))
        tracker.update(apps, active: active.key, now: menuTime(60))
        tracker.update(apps, active: young.key, now: menuTime(100))
        tracker.update(apps, active: active.key, now: menuTime(100))

        let byIdle = MenuSnapshot(
            tracker: tracker,
            at: menuTime(140),
            thresholdMinutes: 60,
            sortOrder: .idle
        )
        #expect(byIdle.rows.map(\.entry.name) == ["Old", "Middle", "Young", "Active"])
        #expect(byIdle.rows.map(\.minutes) == [140, 80, 40, 0])
        #expect(byIdle.reachedCount == 2)

        let pendingKey = middle.key
        let failedKey = young.key
        let byMemory = MenuSnapshot(
            tracker: tracker,
            at: menuTime(140),
            thresholdMinutes: 60,
            sortOrder: .memory,
            pending: [pendingKey],
            failed: [failedKey]
        )
        #expect(byMemory.rows.map(\.entry.name) == ["Middle", "Young", "Old", "Active"])
        #expect(byMemory.rows.last?.entry.bytes == nil)
        #expect(byMemory.reachedCount == 2)
        #expect(byMemory.pending == [pendingKey])
        #expect(byMemory.failed == [failedKey])
        #expect(byMemory.pending.isDisjoint(with: byMemory.failed))
        #expect(byMemory.selected.isEmpty)
    }

    // MARK: Локальные настройки

    @Test("Порог, сортировка и исключения переживают повторное чтение настроек")
    func preferencesPersistExactly() {
        let suiteName = "DozeMenuTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            Issue.record("Не удалось открыть отдельный домен UserDefaults")
            return
        }
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let initial = MenuSettings(defaults: defaults)
        #expect(initial.threshold == .hour)
        #expect(initial.sortOrder == .idle)
        #expect(initial.excludedIdentifiers.isEmpty)

        initial.threshold = .twoHours
        initial.sortOrder = .memory
        initial.exclude(identifier: "com.example.editor")
        initial.exclude(identifier: "com.example.editor") // дубликат не должен размножаться
        initial.exclude(identifier: "com.example.Chat")
        initial.exclude(identifier: "com.example.chat") // идентификатор чувствителен к регистру
        initial.exclude(identifier: "") // пустой идентификатор не сохраняется

        let expected: Set<String> = [
            "com.example.editor",
            "com.example.Chat",
            "com.example.chat",
        ]
        #expect(initial.excludedIdentifiers == expected)
        #expect(
            defaults.stringArray(forKey: MenuSettings.StorageKey.excludedIdentifiers)?.sorted()
                == expected.sorted()
        )

        let reloaded = MenuSettings(defaults: defaults)
        #expect(reloaded.threshold == .twoHours)
        #expect(reloaded.sortOrder == .memory)
        #expect(reloaded.excludedIdentifiers == expected)
        #expect(reloaded.isExcluded("com.example.Chat"))
        #expect(!reloaded.isExcluded("com.example.editor "))

        reloaded.include(identifier: "com.example.editor")
        reloaded.include(identifier: "com.example.missing")
        #expect(!reloaded.isExcluded("com.example.editor"))
        #expect(reloaded.excludedIdentifiers == Set(["com.example.Chat", "com.example.chat"]))

        let third = MenuSettings(defaults: defaults)
        #expect(third.excludedIdentifiers == Set(["com.example.Chat", "com.example.chat"]))
        #expect(third.threshold == .twoHours)
        #expect(third.sortOrder == .memory)
    }

    @Test("Повреждённые значения порога и сортировки заменяются умолчаниями без потери исключений")
    func invalidPreferencesFallBackSafely() {
        let suiteName = "DozeMenuTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            Issue.record("Не удалось открыть отдельный домен UserDefaults")
            return
        }
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(999, forKey: MenuSettings.StorageKey.thresholdMinutes)
        defaults.set("по-старому", forKey: MenuSettings.StorageKey.sortOrder)
        defaults.set(
            ["com.example.keep", "com.example.keep"],
            forKey: MenuSettings.StorageKey.excludedIdentifiers
        )

        let settings = MenuSettings(defaults: defaults)
        #expect(settings.threshold == .hour)
        #expect(settings.sortOrder == .idle)
        #expect(settings.excludedIdentifiers == Set(["com.example.keep"]))

        // Последующее корректное изменение сохраняется поверх повреждённых данных.
        settings.threshold = .thirtyMinutes
        settings.sortOrder = .memory
        let again = MenuSettings(defaults: defaults)
        #expect(again.threshold == .thirtyMinutes)
        #expect(again.sortOrder == .memory)
        #expect(again.excludedIdentifiers == Set(["com.example.keep"]))
    }

    // MARK: Автозапуск

    @Test("Отказ регистрации автозапуска виден, а состояние остаётся фактическим")
    func launchAtLoginRegistrationFailureIsReported() {
        let service = FakeLaunchAtLoginService(status: .notRegistered)
        service.registerError = TestLoginError(message: "Система отклонила регистрацию")
        let model = LaunchAtLoginModel(service: service)

        #expect(!model.isOn)
        #expect(!model.isEnabled)

        model.setEnabled(true)

        #expect(service.registerCalls == 1)
        #expect(model.status == .notRegistered)
        #expect(!model.isOn)
        #expect(!model.isEnabled)
        #expect(model.statusTitle == "Автозапуск выключен")
        #expect(model.errorMessage == "Не удалось включить автозапуск: Система отклонила регистрацию")
    }

    @Test("После регистрации показывается состояние SMAppService, включая ожидание разрешения")
    func launchAtLoginShowsActualSystemStatus() {
        let service = FakeLaunchAtLoginService(status: .notRegistered)
        service.statusAfterRegister = .requiresApproval
        let model = LaunchAtLoginModel(service: service)

        model.setEnabled(true)

        #expect(service.registerCalls == 1)
        #expect(model.status == .requiresApproval)
        #expect(model.isOn)
        #expect(!model.isEnabled)
        #expect(model.errorMessage == nil)
        #expect(model.statusTitle == "Автозапуск ожидает разрешения")
        #expect(model.statusDetail.contains("Элементы входа"))

        // Пока система ждёт разрешения, повторный setEnabled(true) не регистрирует заново.
        model.setEnabled(true)
        #expect(service.registerCalls == 1)
        #expect(model.status == .requiresApproval)

        service.statusAfterUnregister = .notRegistered
        model.setEnabled(false)
        #expect(service.unregisterCalls == 1)
        #expect(model.status == .notRegistered)
        #expect(!model.isOn)
        #expect(model.errorMessage == nil)

        // Внешнее изменение в системе подхватывается при refresh, а не хранится локально.
        service.status = .enabled
        model.refresh()
        #expect(model.status == .enabled)
        #expect(model.isOn)
        #expect(model.isEnabled)
        #expect(model.statusTitle == "Автозапуск включён")
    }

    @Test("Неудачное снятие автозапуска оставляет включённое фактическое состояние и ошибку")
    func launchAtLoginUnregisterFailureKeepsEnabledStatus() {
        let service = FakeLaunchAtLoginService(status: .enabled)
        service.unregisterError = TestLoginError(message: "Операция запрещена")
        let model = LaunchAtLoginModel(service: service)

        model.setEnabled(false)

        #expect(service.unregisterCalls == 1)
        #expect(model.status == .enabled)
        #expect(model.isOn)
        #expect(model.isEnabled)
        #expect(model.errorMessage == "Не удалось выключить автозапуск: Операция запрещена")
    }
}

private struct TestLoginError: LocalizedError {
    let message: String

    var errorDescription: String? { message }
}

private final class FakeLaunchAtLoginService: LaunchAtLoginService {
    var status: LaunchAtLoginStatus
    var registerError: Error?
    var unregisterError: Error?
    var statusAfterRegister: LaunchAtLoginStatus?
    var statusAfterUnregister: LaunchAtLoginStatus?

    private(set) var registerCalls = 0
    private(set) var unregisterCalls = 0

    init(status: LaunchAtLoginStatus) {
        self.status = status
    }

    func register() throws {
        registerCalls += 1
        if let registerError {
            throw registerError
        }
        if let statusAfterRegister {
            status = statusAfterRegister
        }
    }

    func unregister() throws {
        unregisterCalls += 1
        if let unregisterError {
            throw unregisterError
        }
        if let statusAfterUnregister {
            status = statusAfterUnregister
        }
    }
}
