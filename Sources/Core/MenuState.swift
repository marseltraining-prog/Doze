import Combine
import Foundation
import ServiceManagement

// MARK: - Порог и сортировка

/// Порог, после которого приложение учитывается в числе утилиты и может быть
/// отмечено командой «По порогу». Сам по себе порог ничего не закрывает.
public enum MenuThreshold: Int, CaseIterable, Identifiable, Sendable {
    case thirtyMinutes = 30
    case hour = 60
    case twoHours = 120

    public var id: Int { rawValue }

    public static let initial: MenuThreshold = .hour

    public var title: String {
        switch self {
        case .thirtyMinutes: return "30 мин"
        case .hour: return "1 ч"
        case .twoHours: return "2 ч"
        }
    }
}

public enum MenuSortOrder: String, CaseIterable, Identifiable, Sendable {
    case idle
    case launch
    case memory

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .idle: return "По простою"
        case .launch: return "По запуску"
        case .memory: return "По памяти"
        }
    }
}

// MARK: - Форматирование для меню

/// Компактная запись простоя: «7 ч 15 мин», «42 мин», «0 мин».
public func duration(_ minutes: Int) -> String {
    let total = max(0, minutes)
    let hours = total / 60
    let remainder = total % 60

    if hours == 0 {
        return "\(remainder) мин"
    }
    if remainder == 0 {
        return "\(hours) ч"
    }
    return "\(hours) ч \(remainder) мин"
}

/// Для приложений, уже открытых при запуске, до первого наблюдаемого
/// переключения время является нижней границей, а не точным значением.
public func idleText(_ minutes: Int, isLowerBound: Bool) -> String {
    let value = duration(minutes)
    return isLowerBound ? "не менее \(value)" : value
}

/// Оценка памяти в русской записи. Неизвестное значение — прочерк, а не ноль.
public func formatMemory(_ bytes: UInt64?) -> String {
    guard let bytes else { return "—" }
    if bytes < 1_024 {
        return "\(bytes) Б"
    }

    let units = ["КБ", "МБ", "ГБ", "ТБ", "ПБ"]
    var value = Double(bytes) / 1_024
    var unitIndex = 0
    while value >= 1_024 && unitIndex < units.count - 1 {
        value /= 1_024
        unitIndex += 1
    }

    let template = value >= 100 ? "%.0f" : "%.1f"
    // Фиксированная POSIX-локаль делает разделитель предсказуемым, затем
    // запись приводится к русской: «1,5 МБ» при любом языке системы.
    let formatted = String(
        format: template,
        locale: Locale(identifier: "en_US_POSIX"),
        arguments: [value]
    ).replacingOccurrences(of: ".", with: ",")
    let number = formatted.hasSuffix(",0") ? String(formatted.dropLast(2)) : formatted
    return "\(number) \(units[unitIndex])"
}

// MARK: - Снимок меню

/// Число отмеченных и сумма только известных оценок памяти. Неизвестные
/// значения не считаются нулём; сумма не является обещанием освобождения.
public struct MenuSelectionSummary: Equatable, Sendable {
    public let count: Int
    public let knownBytes: UInt64
    public let unknownCount: Int

    public init(count: Int, knownBytes: UInt64, unknownCount: Int) {
        let safeCount = max(0, count)
        self.count = safeCount
        self.knownBytes = knownBytes
        self.unknownCount = min(max(0, unknownCount), safeCount)
    }

    public var knownCount: Int { count - unknownCount }

    public var text: String {
        guard count > 0 else { return "Ничего не выбрано" }
        guard knownCount > 0 else { return "Выбрано: \(count) · оценки памяти нет" }

        var result = "Выбрано: \(count) · известно \(formatMemory(knownBytes))"
        if unknownCount > 0 {
            result += " · без оценки: \(unknownCount)"
        }
        return result
    }
}

/// Чистый снимок для отрисовки меню. Ничего не читает из системы: строки
/// считаются по уже полученному `Tracker`, а `pending`/`failed` переданы из
/// `Workspace` без дополнительных запросов.
public struct MenuSnapshot {
    public let rows: [Row]
    public let selected: Set<Key>
    public let pending: Set<Key>
    public let failed: Set<Key>
    public let reachedCount: Int
    public let selection: MenuSelectionSummary

    public init(
        tracker: Tracker,
        at now: Date,
        thresholdMinutes: Int,
        sortOrder: MenuSortOrder = .idle,
        pending: Set<Key> = [],
        failed: Set<Key> = []
    ) {
        let rows: [Row]
        switch sortOrder {
        case .idle:
            rows = tracker.rows(at: now)
        case .launch:
            rows = tracker.rows(at: now).sorted(by: Self.launchComesBefore)
        case .memory:
            rows = tracker.rows(at: now, sort: .memory)
        }

        let excluded = tracker.excludedIdentifiers
        let selected = tracker.selected
        let threshold = max(0, thresholdMinutes)
        var reached = 0
        var selectedCount = 0
        var selectedUnknown = 0
        var selectedKnownBytes: UInt64 = 0

        for row in rows {
            let entry = row.entry
            let isExcluded = excluded.contains(entry.identifier)

            if row.minutes >= threshold && !isExcluded {
                reached += 1
            }

            if selected.contains(entry.key) && !isExcluded {
                selectedCount += 1
                if let bytes = entry.bytes {
                    let (sum, overflow) = selectedKnownBytes.addingReportingOverflow(bytes)
                    selectedKnownBytes = overflow ? .max : sum
                } else {
                    selectedUnknown += 1
                }
            }
        }

        self.rows = rows
        self.selected = selected
        self.pending = pending
        self.failed = failed
        self.reachedCount = reached
        self.selection = MenuSelectionSummary(
            count: selectedCount,
            knownBytes: selectedKnownBytes,
            unknownCount: selectedUnknown
        )
    }

    /// Равные даты запуска разрешаются так же, как ничьи в `Tracker`:
    /// по имени, идентификатору и PID. Порядок не зависит от обхода словаря.
    private static func launchComesBefore(_ lhs: Row, _ rhs: Row) -> Bool {
        let left = lhs.entry
        let right = rhs.entry
        if left.key.launched != right.key.launched {
            return left.key.launched < right.key.launched
        }
        if left.name != right.name {
            return left.name < right.name
        }
        if left.identifier != right.identifier {
            return left.identifier < right.identifier
        }
        return left.key.pid < right.key.pid
    }

    /// Число для значка в строке меню: достигшие порога приложения, кроме
    /// исключённых. Активное приложение имеет 0 минут и порог не проходит.
    public static func reachedCount(
        in tracker: Tracker,
        at now: Date,
        thresholdMinutes: Int
    ) -> Int {
        let excluded = tracker.excludedIdentifiers
        let threshold = max(0, thresholdMinutes)
        return tracker.rows(at: now).reduce(into: 0) { count, row in
            if row.minutes >= threshold && !excluded.contains(row.entry.identifier) {
                count += 1
            }
        }
    }
}

// MARK: - Локальные настройки

/// Порог, сортировка и пользовательские исключения. Хранятся в переданном
/// `UserDefaults`; идентификаторы исключений записываются точными строками,
/// без привязки к отображаемому имени или номеру процесса.
public final class MenuSettings: ObservableObject {
    public enum StorageKey {
        public static let thresholdMinutes = "menu.thresholdMinutes"
        public static let sortOrder = "menu.sortOrder"
        public static let excludedIdentifiers = "menu.excludedIdentifiers"
    }

    private let defaults: UserDefaults

    @Published public var threshold: MenuThreshold {
        didSet {
            guard oldValue != threshold else { return }
            defaults.set(threshold.rawValue, forKey: StorageKey.thresholdMinutes)
        }
    }

    @Published public var sortOrder: MenuSortOrder {
        didSet {
            guard oldValue != sortOrder else { return }
            defaults.set(sortOrder.rawValue, forKey: StorageKey.sortOrder)
        }
    }

    @Published public private(set) var excludedIdentifiers: Set<String>

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        let storedThreshold = defaults.object(forKey: StorageKey.thresholdMinutes) as? Int
        self.threshold = storedThreshold.flatMap(MenuThreshold.init(rawValue:)) ?? .initial

        let storedSort = defaults.string(forKey: StorageKey.sortOrder)
        self.sortOrder = storedSort.flatMap(MenuSortOrder.init(rawValue:)) ?? .idle

        self.excludedIdentifiers = Set(defaults.stringArray(forKey: StorageKey.excludedIdentifiers) ?? [])
    }

    public func isExcluded(_ identifier: String) -> Bool {
        excludedIdentifiers.contains(identifier)
    }

    public func exclude(identifier: String) {
        guard !identifier.isEmpty else { return }
        var updated = excludedIdentifiers
        guard updated.insert(identifier).inserted else { return }
        excludedIdentifiers = updated
        persistExceptions()
    }

    public func include(identifier: String) {
        var updated = excludedIdentifiers
        guard updated.remove(identifier) != nil else { return }
        excludedIdentifiers = updated
        persistExceptions()
    }

    private func persistExceptions() {
        defaults.set(excludedIdentifiers.sorted(), forKey: StorageKey.excludedIdentifiers)
    }
}

// MARK: - Автозапуск

public enum LaunchAtLoginStatus: Equatable, Sendable {
    case notRegistered
    case enabled
    case requiresApproval
    case notFound
    case unknown

    public var title: String {
        switch self {
        case .notRegistered: return "Автозапуск выключен"
        case .enabled: return "Автозапуск включён"
        case .requiresApproval: return "Автозапуск ожидает разрешения"
        case .notFound: return "Автозапуск недоступен для этой копии"
        case .unknown: return "Состояние автозапуска неизвестно"
        }
    }

    public var detail: String {
        switch self {
        case .notRegistered:
            return "Сейчас «Простой» не запускается при входе в систему."
        case .enabled:
            return "«Простой» будет запускаться при входе в систему."
        case .requiresApproval:
            return "Разрешите «Простой» в «Системных настройках» → «Основные» → «Элементы входа»."
        case .notFound:
            return "Система не находит приложение для регистрации автозапуска."
        case .unknown:
            return "Система не сообщила фактическое состояние автозапуска."
        }
    }
}

/// Узкая обёртка над системной регистрацией: состояние всегда читается из
/// системы, а не запоминается в пользовательских настройках.
public protocol LaunchAtLoginService {
    var status: LaunchAtLoginStatus { get }
    func register() throws
    func unregister() throws
}

public struct SystemLaunchAtLoginService: LaunchAtLoginService {
    public init() {}

    public var status: LaunchAtLoginStatus {
        switch SMAppService.mainApp.status {
        case .notRegistered: return .notRegistered
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notFound: return .notFound
        @unknown default: return .unknown
        }
    }

    public func register() throws {
        try SMAppService.mainApp.register()
    }

    public func unregister() throws {
        try SMAppService.mainApp.unregister()
    }
}

public final class LaunchAtLoginModel: ObservableObject {
    /// Фактическое состояние после последнего обращения к сервису.
    @Published public private(set) var status: LaunchAtLoginStatus
    @Published public private(set) var errorMessage: String?

    private let service: any LaunchAtLoginService

    public init(service: any LaunchAtLoginService = SystemLaunchAtLoginService()) {
        self.service = service
        self.status = service.status
    }

    public var isEnabled: Bool { status == .enabled }

    /// Переключатель отражает и заявку, ожидающую разрешения; точное
    /// состояние всегда написано рядом (`statusTitle`).
    public var isOn: Bool { status == .enabled || status == .requiresApproval }

    public var statusTitle: String { status.title }
    public var statusDetail: String { status.detail }

    public func refresh() {
        errorMessage = nil
        status = service.status
    }

    public func setEnabled(_ enabled: Bool) {
        errorMessage = nil

        do {
            let current = service.status
            if enabled {
                if current != .enabled && current != .requiresApproval {
                    try service.register()
                }
            } else if current == .enabled || current == .requiresApproval {
                try service.unregister()
            }
        } catch {
            let action = enabled ? "включить" : "выключить"
            errorMessage = "Не удалось \(action) автозапуск: \(error.localizedDescription)"
        }

        // Не оптимистичное значение, а состояние, которое сообщает система
        // уже после попытки регистрации или снятия регистрации.
        status = service.status
    }
}

// MARK: - Состояние меню

/// Связывает меню с `Workspace`: минуточный такт обновляет время без чтения
/// памяти, открытие меню один раз запрашивает оценки памяти. Все действия
/// проходят через `Workspace`/`Tracker`, поэтому интерфейс не держит второй
/// экземпляр модели и не опрашивает систему на каждой перерисовке.
@MainActor
public final class MenuState: ObservableObject {
    public let workspace: Workspace
    public let preferences: MenuSettings
    public let launchAtLogin: LaunchAtLoginModel

    @Published public private(set) var now: Date

    private var minuteTimer: AnyCancellable?

    public init(
        workspace: Workspace,
        preferences: MenuSettings = MenuSettings(),
        launchAtLogin: LaunchAtLoginModel = LaunchAtLoginModel(),
        runsTimer: Bool = true
    ) {
        self.workspace = workspace
        self.preferences = preferences
        self.launchAtLogin = launchAtLogin
        self.now = Date()

        for identifier in preferences.excludedIdentifiers {
            workspace.tracker.exclude(identifier: identifier)
        }

        // Первый снимок для значка в строке меню. Память здесь не читается:
        // оценки запрашиваются только при открытии меню.
        workspace.refresh(memory: false)
        self.now = Date()

        if runsTimer {
            startMinuteTimer()
        }
    }

    public var snapshot: MenuSnapshot {
        MenuSnapshot(
            tracker: workspace.tracker,
            at: now,
            thresholdMinutes: preferences.threshold.rawValue,
            sortOrder: preferences.sortOrder,
            pending: workspace.pending,
            failed: workspace.failed
        )
    }

    public var reachedCount: Int {
        MenuSnapshot.reachedCount(
            in: workspace.tracker,
            at: now,
            thresholdMinutes: preferences.threshold.rawValue
        )
    }

    /// Открытие окна меню: один запрос к системе, включая чтение памяти.
    /// Повторные отрисовки и наведение на строки сюда не попадают.
    public func menuDidOpen() {
        now = Date()
        workspace.refresh(memory: true)
    }

    public func toggleSelection(for row: Row) {
        guard row.isSelectable, !preferences.isExcluded(row.entry.identifier) else { return }
        workspace.tracker.toggleSelection(for: row.entry.key)
    }

    public func selectAllAvailable() {
        workspace.tracker.selectAll()
    }

    public func clearSelection() {
        workspace.tracker.clearSelection()
    }

    /// Отмечает приложения, достигшие текущего порога. Порог сам ничего не
    /// закрывает; запрос на выход отправляется только отдельной командой.
    public func selectByThreshold() {
        workspace.tracker.select(minMinutes: preferences.threshold.rawValue)
    }

    public func closeSelected() {
        workspace.quitSelected()
    }

    /// Пользовательское исключение применяется сразу и к модели, и к
    /// локальным настройкам. Возврат в учёт снимает только это ограничение.
    public func setExcluded(_ excluded: Bool, identifier: String) {
        guard !identifier.isEmpty else { return }

        if excluded {
            workspace.tracker.exclude(identifier: identifier)
            preferences.exclude(identifier: identifier)
        } else {
            workspace.tracker.include(identifier: identifier)
            preferences.include(identifier: identifier)
        }
    }

    private func startMinuteTimer() {
        minuteTimer = Timer.publish(every: 60, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.minuteTimerFired()
                }
            }
    }

    private func minuteTimerFired() {
        now = Date()
        workspace.refresh(memory: false)
    }
}
