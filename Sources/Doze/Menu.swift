import AppKit
import Core
import SwiftUI

private enum MenuLayout {
    static let width: CGFloat = 384
    static let horizontalPadding: CGFloat = 14
    static let rowHeight: CGFloat = 46
    static let historyRowHeight: CGFloat = 60
    static let rowSpacing: CGFloat = 2
    static let listPadding: CGFloat = 6
    static let maxListHeight: CGFloat = 286
    static let orphanRowHeight: CGFloat = 28
    static let orphanHeaderHeight: CGFloat = 22
}

private enum MenuPage {
    case applications
    case settings
}

/// Системная отметка запуска для дополнительной строки в режиме «По запуску».
/// Показывается у каждой строки, включая активную; форматирование общее с
/// остальными отметками истории.
func launchHistoryNote(for row: Row, at now: Date) -> (text: String, help: String) {
    let launched = row.entry.key.launched
    return (
        HistoryText.launch(launched, at: now),
        HistoryText.launchHelp(launched)
    )
}

/// Кэш иконок приложений. Каждая иконка запрашивается у `NSWorkspace` не
/// чаще одного раза за жизнь процесса, включая неудачные поиски: перерисовки
/// и обновление времени по минутам работают только с этим словарём.
@MainActor
private enum AppIconStore {
    private static var cache: [String: NSImage] = [:]
    private static let fallback: NSImage = {
        if let icon = NSImage(named: NSImage.applicationIconName) {
            return icon
        }
        if let symbol = NSImage(systemSymbolName: "app.fill", accessibilityDescription: nil) {
            return symbol
        }
        return NSImage(size: NSSize(width: 32, height: 32))
    }()

    static func icon(for identifier: String) -> NSImage {
        if let cached = cache[identifier] {
            return cached
        }

        let icon: NSImage
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) {
            icon = NSWorkspace.shared.icon(forFile: url.path)
        } else {
            icon = fallback
        }

        cache[identifier] = icon
        return icon
    }
}

// MARK: - Ярлычок в строке меню

/// Значок и число приложений, достигших выбранного порога. Состояние читается
/// из уже опубликованных `workspace.tracker` и моделей, без системных запросов.
struct MenuBarLabel: View {
    @EnvironmentObject private var model: MenuState
    @EnvironmentObject private var workspace: Workspace
    @EnvironmentObject private var settings: MenuSettings

    var body: some View {
        let threshold = settings.threshold
        let count = MenuSnapshot.reachedCount(
            in: workspace.tracker,
            at: model.now,
            thresholdMinutes: threshold.rawValue
        )

        Label("\(count)", systemImage: "moon.zzz")
            .labelStyle(.titleAndIcon)
            .monospacedDigit()
            .help("Простой. Достигли порога \(threshold.title): \(count).")
            .accessibilityLabel(Text("Простой: \(count), порог \(threshold.title)"))
    }
}

// MARK: - Содержимое окна меню

struct MenuView: View {
    @EnvironmentObject private var model: MenuState
    @EnvironmentObject private var workspace: Workspace
    @EnvironmentObject private var settings: MenuSettings
    @EnvironmentObject private var login: LaunchAtLoginModel

    @State private var page: MenuPage = .applications

    var body: some View {
        Group {
            switch page {
            case .applications:
                applicationsPage
            case .settings:
                settingsPage
            }
        }
        .frame(width: MenuLayout.width)
        .background(Color(nsColor: NSColor.windowBackgroundColor))
        .onAppear {
            page = .applications
            model.menuDidOpen()
        }
    }

    // MARK: Страница приложений

    private var applicationsPage: some View {
        let current = MenuSnapshot(
            tracker: workspace.tracker,
            at: model.now,
            thresholdMinutes: settings.threshold.rawValue,
            sortOrder: settings.sortOrder,
            pending: workspace.pending,
            failed: workspace.failed
        )
        let orphaned = orphanedExcludedIdentifiers(in: current.rows)

        return VStack(spacing: 0) {
            header(for: current)
            Divider()
            controls
            Divider()
            appList(current, orphaned: orphaned)
            Divider()
            footer(for: current)
        }
    }

    private func header(for current: MenuSnapshot) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "moon.zzz.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)

            Text("Простой")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color(nsColor: NSColor.labelColor))

            Spacer(minLength: 8)

            Text("\(settings.threshold.title) и дольше: \(current.reachedCount)")
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(Color(nsColor: NSColor.secondaryLabelColor))
                .lineLimit(1)

            Button {
                page = .settings
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .foregroundStyle(Color(nsColor: NSColor.secondaryLabelColor))
            .help("Настройки автозапуска")
            .accessibilityLabel(Text("Настройки автозапуска"))
        }
        .padding(.horizontal, MenuLayout.horizontalPadding)
        .padding(.top, 12)
        .padding(.bottom, 9)
    }

    private var controls: some View {
        VStack(spacing: 7) {
            controlRow(label: "Порог") {
                Picker("Порог", selection: thresholdBinding) {
                    ForEach(MenuThreshold.allCases) { threshold in
                        Text(threshold.title).tag(threshold)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityLabel(Text("Порог простоя"))
                .help("Приложения с подтверждённым простоем, достигшим порога. Оценка после перезапуска в порог не входит. Сам порог ничего не закрывает.")
            }

            sortPicker
        }
        .padding(.horizontal, MenuLayout.horizontalPadding)
        .padding(.vertical, 9)
    }

    /// Сортировка занимает всю ширину без отдельной подписи: три сегмента
    /// «По простою», «По запуску» и «По памяти» должны помещаться целиком.
    private var sortPicker: some View {
        Picker("Сортировка", selection: sortBinding) {
            ForEach(MenuSortOrder.allCases) { order in
                Text(order.title).tag(order)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(maxWidth: .infinity)
        .accessibilityLabel(Text("Сортировка приложений"))
        .help("Порядок строк в списке.")
    }

    private func controlRow<Content: View>(
        label: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color(nsColor: NSColor.secondaryLabelColor))
                .frame(width: 70, alignment: .leading)

            content()
                .frame(maxWidth: .infinity)
        }
    }

    private var thresholdBinding: Binding<MenuThreshold> {
        Binding(
            get: { settings.threshold },
            set: { settings.threshold = $0 }
        )
    }

    private var sortBinding: Binding<MenuSortOrder> {
        Binding(
            get: { settings.sortOrder },
            set: { settings.sortOrder = $0 }
        )
    }

    @ViewBuilder
    private func appList(_ current: MenuSnapshot, orphaned: [String]) -> some View {
        if current.rows.isEmpty && orphaned.isEmpty {
            emptyList
        } else {
            ScrollView(.vertical, showsIndicators: true) {
                LazyVStack(spacing: MenuLayout.rowSpacing) {
                    ForEach(current.rows, id: \.entry.key) { row in
                        appRow(for: row, in: current)
                    }

                    if !orphaned.isEmpty {
                        excludedWithoutRunningSection(orphaned)
                    }
                }
                .padding(MenuLayout.listPadding)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(
                height: listHeight(
                    rowCount: current.rows.count,
                    historyRowCount: current.rows.filter { rowHistoryNote(for: $0) != nil }.count,
                    orphanCount: orphaned.count
                )
            )
        }
    }

    private var emptyList: some View {
        VStack(spacing: 6) {
            Image(systemName: "moon.stars")
                .font(.system(size: 18, weight: .regular))
                .foregroundStyle(Color(nsColor: NSColor.tertiaryLabelColor))
                .accessibilityHidden(true)

            Text("Нет запущенных приложений для учёта")
                .font(.system(size: 12))
                .foregroundStyle(Color(nsColor: NSColor.secondaryLabelColor))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 96)
    }

    private func appRow(for row: Row, in current: MenuSnapshot) -> some View {
        let entry = row.entry
        let isExcluded = settings.isExcluded(entry.identifier)
        let isFailed = current.failed.contains(entry.key)
        let isPending = !isFailed && current.pending.contains(entry.key)
        let isSystemProtected = !isExcluded && workspace.tracker.excludedIdentifiers.contains(entry.identifier)
        let history = rowHistoryNote(for: row)

        return AppRowView(
            row: row,
            isSelected: current.selected.contains(entry.key),
            isExcluded: isExcluded,
            isPending: isPending,
            isFailed: isFailed,
            canToggleException: !isSystemProtected,
            icon: AppIconStore.icon(for: entry.identifier),
            idleDescription: HistoryText.idleDescription(
                minutes: row.minutes,
                isLowerBound: row.isLowerBound,
                estimatedMinutes: row.estimatedMinutes
            ),
            memoryText: formatMemory(entry.bytes),
            historyText: history?.text,
            historyHelp: history?.help,
            onToggle: { model.toggleSelection(for: row) },
            onToggleException: {
                model.setExcluded(!isExcluded, identifier: entry.identifier)
            }
        )
    }

    /// Дополнительная компактная строка для нижней границы или восстановленной
    /// оценки. Для оценки показывается только сохранённая отметка: время
    /// запуска не выдаётся за простой.
    private func historyNote(for row: Row) -> (text: String, help: String)? {
        let isEstimated = row.estimatedMinutes != nil
        guard row.isLowerBound || isEstimated else { return nil }
        let now = model.now
        if let departure = workspace.previousDeparture(for: row.entry.key) {
            return (
                HistoryText.departure(departure, at: now),
                HistoryText.departureHelp(departure, isEstimated: isEstimated)
            )
        }
        guard !isEstimated else { return nil }
        let launched = row.entry.key.launched
        return (
            HistoryText.launch(launched, at: now),
            HistoryText.launchHelp(launched)
        )
    }

    /// Обёртка выбора дополнительной строки. В режиме «По запуску» системная
    /// дата запуска показывается у каждой строки, включая активную; в
    /// остальных режимах вызов без изменений переадресуется в `historyNote`.
    private func rowHistoryNote(for row: Row) -> (text: String, help: String)? {
        if settings.sortOrder == .launch {
            return launchHistoryNote(for: row, at: model.now)
        }
        return historyNote(for: row)
    }

    private func excludedWithoutRunningSection(_ identifiers: [String]) -> some View {
        VStack(alignment: .leading, spacing: MenuLayout.rowSpacing) {
            Text("Исключения без запущенных приложений")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(Color(nsColor: NSColor.secondaryLabelColor))
                .frame(height: MenuLayout.orphanHeaderHeight, alignment: .leading)
                .padding(.horizontal, 8)

            ForEach(identifiers, id: \.self) { identifier in
                HStack(spacing: 6) {
                    Image(systemName: "nosign")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Color(nsColor: NSColor.tertiaryLabelColor))
                        .frame(width: 14)
                        .accessibilityHidden(true)

                    Text(identifier)
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color(nsColor: NSColor.secondaryLabelColor))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(identifier)

                    Spacer(minLength: 4)

                    Button("Учитывать снова") {
                        model.setExcluded(false, identifier: identifier)
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .help("Убрать из исключений: \(identifier)")
                    .accessibilityLabel(Text("Учитывать «\(identifier)» снова"))
                }
                .padding(.horizontal, 8)
                .frame(height: MenuLayout.orphanRowHeight)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func orphanedExcludedIdentifiers(in rows: [Row]) -> [String] {
        let running = Set(rows.map(\.entry.identifier))
        return settings.excludedIdentifiers
            .filter { !running.contains($0) }
            .sorted()
    }

    /// Высота прокручиваемой части: список остаётся компактным при малом
    /// числе строк и начинает прокручиваться, когда перестаёт помещаться.
    /// Строки с нижней границей выше: в них помещается третья строка истории.
    private func listHeight(
        rowCount: Int,
        historyRowCount: Int,
        orphanCount: Int
    ) -> CGFloat {
        let hasExcludedSection = orphanCount > 0
        let childCount = rowCount + (hasExcludedSection ? 1 : 0)
        let historyRows = min(max(0, historyRowCount), rowCount)

        var height = CGFloat(rowCount - historyRows) * MenuLayout.rowHeight
            + CGFloat(historyRows) * MenuLayout.historyRowHeight
        if hasExcludedSection {
            let sectionHeight = MenuLayout.orphanHeaderHeight
                + CGFloat(orphanCount) * MenuLayout.orphanRowHeight
                + CGFloat(orphanCount) * MenuLayout.rowSpacing
            height += sectionHeight
        }
        if childCount > 1 {
            height += CGFloat(childCount - 1) * MenuLayout.rowSpacing
        }
        height += 2 * MenuLayout.listPadding
        return min(height, MenuLayout.maxListHeight)
    }

    // MARK: Итог выбора и команды

    private func footer(for current: MenuSnapshot) -> some View {
        let summary = current.selection
        // pending — запрос принят и ещё ждёт завершения; failed — отказ
        // terminate() или таймаут ожидания. В обоих случаях приложение ещё
        // открыто. Повторить запрос можно только явным нажатием «Закрыть
        // выбранные»; Workspace очистит failed и начнёт новую попытку.
        let pendingCount = current.rows.filter {
            current.pending.contains($0.entry.key)
        }.count
        let failedCount = current.rows.filter {
            current.failed.contains($0.entry.key)
        }.count
        let actionableCount = current.rows.filter { row in
            let key = row.entry.key
            return current.selected.contains(key) && !current.pending.contains(key)
        }.count
        let onlyWaiting = summary.count > 0 && actionableCount == 0

        return VStack(alignment: .leading, spacing: 7) {
            VStack(alignment: .leading, spacing: 2) {
                Text(summary.text)
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(
                        Color(nsColor: summary.count > 0 ? NSColor.labelColor : NSColor.secondaryLabelColor)
                    )
                    .fixedSize(horizontal: false, vertical: true)

                if summary.count > 0 {
                    Text("Сумма оценок памяти; сколько освободится, неизвестно.")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Color(nsColor: NSColor.secondaryLabelColor))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack(spacing: 6) {
                Button("Все доступные") {
                    model.selectAllAvailable()
                }
                .help("Отметить все доступные приложения")

                Button("Снять выбор") {
                    model.clearSelection()
                }
                .help("Снять все отметки")

                Button("По порогу \(settings.threshold.title)") {
                    model.selectByThreshold()
                }
                .help("Отметить приложения с подтверждённым простоем не менее \(settings.threshold.rawValue) мин. Оценка после перезапуска в порог не входит. Порог сам ничего не закрывает.")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button {
                model.closeSelected()
            } label: {
                Label(
                    closeTitle(summaryCount: summary.count, onlyWaiting: onlyWaiting),
                    systemImage: onlyWaiting ? "hourglass" : "xmark.circle"
                )
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(summary.count == 0 || onlyWaiting)
            .help(closeHelp(summaryCount: summary.count, onlyWaiting: onlyWaiting))

            if pendingCount > 0 {
                NoticeLine(
                    symbol: "hourglass",
                    tint: Color(nsColor: NSColor.systemOrange),
                    text: "Ожидается выход. Приложения ещё открыты: \(pendingCount)."
                )
            }

            if failedCount > 0 {
                NoticeLine(
                    symbol: "exclamationmark.triangle.fill",
                    tint: Color(nsColor: NSColor.systemRed),
                    text: "Запрос на выход не завершён. Приложения остались открытыми: \(failedCount)."
                )
            }

            Text("Обычный запрос на выход: приложение может остаться открытым.")
                .font(.system(size: 10.5))
                .foregroundStyle(Color(nsColor: NSColor.secondaryLabelColor))
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            HStack {
                Spacer()

                Button {
                    NSApplication.shared.terminate(nil)
                } label: {
                    Label("Завершить «Простой»", systemImage: "power")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color(nsColor: NSColor.secondaryLabelColor))
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .help("Завершить только утилиту «Простой»")
                .accessibilityLabel(Text("Завершить «Простой»"))

                Spacer()
            }
        }
        .padding(.horizontal, MenuLayout.horizontalPadding)
        .padding(.top, 10)
        .padding(.bottom, 10)
    }

    private func closeTitle(summaryCount: Int, onlyWaiting: Bool) -> String {
        if onlyWaiting {
            return "Ожидает выхода"
        }
        if summaryCount > 0 {
            return "Закрыть выбранные (\(summaryCount))"
        }
        return "Закрыть выбранные"
    }

    private func closeHelp(summaryCount: Int, onlyWaiting: Bool) -> String {
        if onlyWaiting {
            return "Запрос уже отправлен, приложение ещё открыто. Повторный запрос не нужен."
        }
        if summaryCount == 0 {
            return "Сначала отметьте приложения, которые нужно попросить закрыться."
        }
        return "Отправить обычный запрос на выход отмеченным приложениям. Принудительного завершения нет; после отказа или таймаута явное нажатие повторит запрос."
    }

    // MARK: Страница настроек

    private var settingsPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    page = .applications
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .foregroundStyle(Color(nsColor: NSColor.labelColor))
                .help("Назад к приложениям")
                .accessibilityLabel(Text("Назад к приложениям"))

                Text("Настройки")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color(nsColor: NSColor.labelColor))

                Spacer(minLength: 8)
            }
            .padding(.horizontal, MenuLayout.horizontalPadding)
            .padding(.top, 12)
            .padding(.bottom, 9)

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: "power")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color(nsColor: NSColor.secondaryLabelColor))
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(Color.primary.opacity(0.06)))
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Автозапуск при входе")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(Color(nsColor: NSColor.labelColor))

                        Text(login.statusTitle)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(loginStatusColor)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: 8)

                    Toggle(
                        "Автозапуск при входе",
                        isOn: Binding(
                            get: { login.isOn },
                            set: { login.setEnabled($0) }
                        )
                    )
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
                    .accessibilityLabel(Text("Автозапуск при входе"))
                    .help("Системная регистрация автозапуска")
                }

                Text(login.statusDetail)
                    .font(.system(size: 11))
                    .foregroundStyle(Color(nsColor: NSColor.secondaryLabelColor))
                    .fixedSize(horizontal: false, vertical: true)

                if let message = login.errorMessage {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Color(nsColor: NSColor.systemRed))
                            .accessibilityHidden(true)

                        Text(message)
                            .font(.system(size: 11))
                            .foregroundStyle(Color(nsColor: NSColor.labelColor))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                }

                Divider()
                    .padding(.vertical, 1)

                Text(
                    "«Не менее» означает, что приложение уже работало при запуске «Простоя»: "
                        + "точная история неизвестна, показано только подтверждённое время. "
                        + "После перезапуска «≈» показывает оценку с сохранённой отметки, "
                        + "а в порог идёт только подтверждённый простой. "
                        + "Время запуска не считается простоем. "
                        + "Автозапуск при входе сокращает этот пробел — наблюдение начинается раньше. "
                        + "Включайте его, только если это удобно."
                )
                    .font(.system(size: 11))
                    .foregroundStyle(Color(nsColor: NSColor.secondaryLabelColor))
                    .fixedSize(horizontal: false, vertical: true)

                Text("Порог, сортировка и исключения сохраняются на этом Mac. Исключения запоминаются по идентификатору приложения.")
                    .font(.system(size: 11))
                    .foregroundStyle(Color(nsColor: NSColor.secondaryLabelColor))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, MenuLayout.horizontalPadding)
            .padding(.top, 12)
            .padding(.bottom, 14)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear {
            login.refresh()
        }
    }

    private var loginStatusColor: Color {
        switch login.status {
        case .enabled:
            return Color(nsColor: NSColor.systemGreen)
        case .requiresApproval, .notFound:
            return Color(nsColor: NSColor.systemOrange)
        case .notRegistered, .unknown:
            return Color(nsColor: NSColor.secondaryLabelColor)
        }
    }
}

// MARK: - Строка приложения

private struct AppRowView: View {
    let row: Row
    let isSelected: Bool
    let isExcluded: Bool
    let isPending: Bool
    let isFailed: Bool
    let canToggleException: Bool
    let icon: NSImage
    let idleDescription: String
    let memoryText: String
    let historyText: String?
    let historyHelp: String?
    let onToggle: () -> Void
    let onToggleException: () -> Void

    @State private var isHovered = false

    init(
        row: Row,
        isSelected: Bool,
        isExcluded: Bool,
        isPending: Bool,
        isFailed: Bool,
        canToggleException: Bool,
        icon: NSImage,
        idleDescription: String,
        memoryText: String,
        historyText: String?,
        historyHelp: String?,
        onToggle: @escaping () -> Void,
        onToggleException: @escaping () -> Void
    ) {
        self.row = row
        self.isSelected = isSelected
        self.isExcluded = isExcluded
        self.isPending = isPending
        self.isFailed = isFailed
        self.canToggleException = canToggleException
        self.icon = icon
        self.idleDescription = idleDescription
        self.memoryText = memoryText
        self.historyText = historyText
        self.historyHelp = historyHelp
        self.onToggle = onToggle
        self.onToggleException = onToggleException
    }

    var body: some View {
        HStack(spacing: 8) {
            Toggle(
                "Выбрать «\(row.entry.name)»",
                isOn: Binding(
                    get: { isSelected },
                    set: { _ in onToggle() }
                )
            )
            .toggleStyle(.checkbox)
            .labelsHidden()
            .disabled(!row.isSelectable)
            .fixedSize()
            .help(selectionHelp)
            .accessibilityLabel(Text("Выбрать «\(row.entry.name)»"))

            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .frame(width: 28, height: 28)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(row.entry.name)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(
                            Color(nsColor: isExcluded ? NSColor.secondaryLabelColor : NSColor.labelColor)
                        )
                        .lineLimit(1)
                        .truncationMode(.middle)

                    statusTag
                }

                Text(idleDescription)
                    .font(.system(size: 11.5))
                    .monospacedDigit()
                    .foregroundStyle(Color(nsColor: NSColor.secondaryLabelColor))
                    .lineLimit(1)
                    .help(idleHelp)

                if let historyText {
                    Text(historyText)
                        .font(.system(size: 10.5))
                        .monospacedDigit()
                        .foregroundStyle(Color(nsColor: NSColor.secondaryLabelColor))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(historyHelp ?? "")
                }
            }

            Spacer(minLength: 4)

            VStack(alignment: .trailing, spacing: 1) {
                Text(memoryText)
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(
                        Color(nsColor: row.entry.bytes == nil ? NSColor.secondaryLabelColor : NSColor.labelColor)
                    )
                    .lineLimit(1)
                    .help(
                        row.entry.bytes == nil
                            ? "Оценка памяти недоступна: процесс не сообщил значение."
                            : "Примерная память основного процесса; помощники и разделяемая память могут не учитываться."
                    )

                Text(row.entry.bytes == nil ? "нет оценки" : "память")
                    .font(.system(size: 10))
                    .foregroundStyle(Color(nsColor: NSColor.tertiaryLabelColor))
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)

            if canToggleException {
                Button(action: onToggleException) {
                    Image(systemName: isExcluded ? "plus.circle" : "minus.circle")
                        .font(.system(size: 13, weight: .regular))
                        .frame(width: 20, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .foregroundStyle(Color(nsColor: NSColor.secondaryLabelColor))
                .help(isExcluded ? exceptionIncludeHelp : exceptionExcludeHelp)
                .accessibilityLabel(
                    Text(isExcluded ? "Учитывать «\(row.entry.name)» снова" : "Исключить «\(row.entry.name)» из учёта")
                )
            }
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: historyText == nil ? MenuLayout.rowHeight : MenuLayout.historyRowHeight)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(rowBackground)
        )
        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .onHover { isHovered = $0 }
    }

    @ViewBuilder
    private var statusTag: some View {
        if isFailed {
            RowTag(text: "не закрылось", tint: Color(nsColor: NSColor.systemRed))
                .help("Система отклонила запрос или он не завершился вовремя; приложение осталось открытым. Явное повторное закрытие повторит запрос.")
        } else if isPending {
            RowTag(text: "ещё открыто", tint: Color(nsColor: NSColor.systemOrange))
                .help("Запрос на выход отправлен, но приложение ещё открыто.")
        } else if isExcluded {
            RowTag(text: "исключено", tint: Color(nsColor: NSColor.secondaryLabelColor))
                .help("Приложение исключено из учёта, порога и выбора. Вернуть можно кнопкой с плюсом.")
        }
    }

    private var rowBackground: Color {
        if isSelected {
            return Color.accentColor.opacity(0.10)
        }
        if isHovered {
            return Color.primary.opacity(0.055)
        }
        return Color.clear
    }

    private var selectionHelp: String {
        if isExcluded {
            return "Приложение исключено из учёта. Сначала верните его кнопкой с плюсом."
        }
        if row.isSelectable {
            return "Отметить «\(row.entry.name)» для запроса на выход."
        }
        return "Недоступно для выбора: приложение используется сейчас или защищено системой."
    }

    private var idleHelp: String {
        let estimateHelp = row.estimatedMinutes == nil
            ? ""
            : " " + HistoryText.estimatedIdleHelp()
        if isFailed {
            return "Запрос на выход не завершился: приложение осталось открытым, простой продолжает учитываться."
                + estimateHelp
        }
        if isPending {
            return "Запрос на выход отправлен, но приложение ещё открыто."
                + estimateHelp
        }
        if row.estimatedMinutes != nil {
            return HistoryText.estimatedIdleHelp()
        }
        if row.isLowerBound {
            return "Приложение уже работало при запуске: простой составляет не менее указанного времени."
        }
        return "Время с последнего переключения из приложения."
    }

    private var exceptionExcludeHelp: String {
        "Исключить «\(row.entry.name)» из счётчика, учёта и выбора. Приложение останется открытым."
    }

    private var exceptionIncludeHelp: String {
        "Учитывать «\(row.entry.name)» снова."
    }
}

private struct RowTag: View {
    let text: String
    let tint: Color

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(tint)
            .lineLimit(1)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(tint.opacity(0.14)))
            .fixedSize()
    }
}

private struct NoticeLine: View {
    let symbol: String
    let tint: Color
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: symbol)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(tint)
                .accessibilityHidden(true)

            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(Color(nsColor: NSColor.labelColor))
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}
