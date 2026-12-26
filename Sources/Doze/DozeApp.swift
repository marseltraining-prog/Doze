import Core
import SwiftUI

/// «Простой» живёт только в строке меню: окно `MenuBarExtra(.window)`
/// раскрывается из значка и содержит и список, и настройки автозапуска.
/// Отдельного главного окна и значка в Dock нет (LSUIElement в Info.plist).
@main
struct DozeApp: App {
    @StateObject private var model: MenuState

    init() {
        let workspace = Workspace()
        _model = StateObject(wrappedValue: MenuState(workspace: workspace))
    }

    var body: some Scene {
        MenuBarExtra {
            MenuView()
                .environmentObject(model)
                .environmentObject(model.workspace)
                .environmentObject(model.preferences)
                .environmentObject(model.launchAtLogin)
        } label: {
            // Значок и число приложений, достигших порога. Метка наблюдает
            // Workspace, настройки и минуточный такт модели, но ничего не
            // запрашивает у системы во время отрисовки.
            MenuBarLabel()
                .environmentObject(model)
                .environmentObject(model.workspace)
                .environmentObject(model.preferences)
        }
        .menuBarExtraStyle(.window)
    }
}
