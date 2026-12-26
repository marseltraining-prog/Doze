import Foundation
import Testing

@testable import Core

private let historyStart = Date(timeIntervalSince1970: 1_700_000_000)
private let historyOwnID = "com.example.doze"

@MainActor
private final class HistoryClock {
    var now: Date

    init(_ now: Date = historyStart) {
        self.now = now
    }

    func advance(minutes: Int) {
        now = now.addingTimeInterval(Double(minutes) * 60)
    }

    func advance(seconds: TimeInterval) {
        now = now.addingTimeInterval(seconds)
    }
}

@MainActor
private final class HistorySource: WorkspaceSource {
    var apps: [RunningApp] = []
    var frontmost: RunningApp?

    private var handler: (@MainActor (SystemEvent) -> Void)?

    final class Token: WorkspaceObservation {}

    func runningApplications() -> [RunningApp] { apps }

    func frontmostApplication() -> RunningApp? { frontmost }

    func memoryBytes(for pid: Int32) -> UInt64? { nil }

    func terminate(_ app: RunningApp) -> Bool { false }

    func startObserving(
        _ handler: @escaping @MainActor (SystemEvent) -> Void
    ) -> (any WorkspaceObservation)? {
        self.handler = handler
        return Token()
    }

    func emit(_ event: SystemEvent) {
        handler?(event)
    }
}

/// A real UserDefaults suite with a unique name, plus a count of only the
/// history writes. No test reads or writes the standard domain.
private final class HistoryDefaults: UserDefaults {
    private var suiteName = ""
    private(set) var historyWrites = 0

    static func make() -> HistoryDefaults {
        let name = "Doze.HistoryTests.\(UUID().uuidString)"
        let defaults = HistoryDefaults(suiteName: name)!
        defaults.suiteName = name
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        if defaultName == ActivityHistory.storageKey {
            historyWrites += 1
        }
        super.set(value, forKey: defaultName)
    }

    var historyData: Data? {
        object(forKey: ActivityHistory.storageKey) as? Data
    }

    func resetWriteCount() {
        historyWrites = 0
    }

    func cleanUp() {
        removePersistentDomain(forName: suiteName)
    }
}

private func historyApp(
    _ name: String,
    pid: Int32,
    identifier: String? = nil,
    launchDate: Date? = historyStart
) -> RunningApp {
    RunningApp(
        pid: pid,
        launchDate: launchDate,
        bundleIdentifier: identifier ?? "com.example.\(name.lowercased())",
        name: name,
        policy: .regular
    )
}

@MainActor
private func makeHistoryWorkspace(
    _ source: HistorySource,
    clock: HistoryClock,
    defaults: HistoryDefaults
) -> Workspace {
    Workspace(
        source: source,
        ownBundleIdentifier: historyOwnID,
        quitTimeout: 1,
        now: { clock.now },
        history: ActivityHistory(defaults: defaults)
    )
}

@MainActor
private func historyRow(
    _ key: Key?,
    in workspace: Workspace,
    at clock: HistoryClock
) -> Row? {
    guard let key else { return nil }
    return workspace.tracker.rows(at: clock.now).first { $0.entry.key == key }
}

@Suite("Activity history")
@MainActor
struct HistoryTests {
    @Test("A departure is restored for reference only and does not restore idle time")
    func restoredDepartureIsReferenceOnly() throws {
        let defaults = HistoryDefaults.make()
        defer { defaults.cleanUp() }
        let clock = HistoryClock()
        let source = HistorySource()
        let editor = historyApp("Editor", pid: 101)
        let browser = historyApp("Browser", pid: 202)
        source.apps = [editor, browser]
        source.frontmost = editor

        var first: Workspace? = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        #expect(first?.previousDeparture(for: editor.key!) == nil)
        #expect(first?.previousDeparture(for: browser.key!) == nil)
        #expect(defaults.historyWrites == 0)

        clock.advance(minutes: 5)
        let departure = clock.now
        source.frontmost = browser
        source.emit(.activated(browser))
        let editorKey = try #require(editor.key)
        let browserKey = try #require(browser.key)

        #expect(first?.previousDeparture(for: editorKey) == departure)
        #expect(first?.previousDeparture(for: browserKey) == nil)
        #expect(historyRow(editorKey, in: first!, at: clock)?.minutes == 0)
        #expect(historyRow(editorKey, in: first!, at: clock)?.isLowerBound == false)
        #expect(historyRow(editorKey, in: first!, at: clock)?.isSelectable == true)
        #expect(historyRow(browserKey, in: first!, at: clock)?.isSelectable == false)
        #expect(defaults.historyWrites == 1)

        // Reading the note, refreshing the same frontmost app, waking or
        // redrawing the menu does not write or change the observation.
        first?.refresh(memory: false)
        first?.refresh(memory: true)
        source.emit(.woke)
        _ = first?.tracker.rows(at: clock.now)
        _ = first?.previousDeparture(for: editorKey)
        _ = first?.previousDeparture(for: browserKey)
        #expect(defaults.historyWrites == 1)
        #expect(first?.previousDeparture(for: editorKey) == departure)

        // The utility exits and comes back three hours later. Both instances
        // are still alive with the same identity.
        first = nil
        clock.advance(minutes: 180)
        source.apps = [editor, browser]
        source.frontmost = browser
        let second = makeHistoryWorkspace(source, clock: clock, defaults: defaults)

        #expect(second.previousDeparture(for: editorKey) == departure)
        #expect(second.previousDeparture(for: browserKey) == nil)
        #expect(defaults.historyWrites == 1)

        // The old three-hour mark is not three hours of idle time: Tracker
        // starts a lower bound only now.
        var row = try #require(historyRow(editorKey, in: second, at: clock))
        #expect(row.minutes == 0)
        #expect(row.isLowerBound)
        #expect(row.isSelectable)
        #expect(second.tracker.selected.isEmpty)
        var snapshot = MenuSnapshot(
            tracker: second.tracker,
            at: clock.now,
            thresholdMinutes: MenuThreshold.hour.rawValue
        )
        #expect(snapshot.reachedCount == 0)
        second.tracker.select(minMinutes: MenuThreshold.hour.rawValue)
        #expect(second.tracker.selected.isEmpty)

        clock.advance(minutes: 59)
        second.refresh(memory: false)
        row = try #require(historyRow(editorKey, in: second, at: clock))
        #expect(row.minutes == 59)
        #expect(row.isLowerBound)
        #expect(second.previousDeparture(for: editorKey) == departure)
        #expect(MenuSnapshot.reachedCount(
            in: second.tracker,
            at: clock.now,
            thresholdMinutes: MenuThreshold.hour.rawValue
        ) == 0)
        second.tracker.select(minMinutes: MenuThreshold.hour.rawValue)
        #expect(second.tracker.selected.isEmpty)

        clock.advance(minutes: 1)
        second.refresh(memory: false)
        row = try #require(historyRow(editorKey, in: second, at: clock))
        #expect(row.minutes == 60)
        #expect(row.isLowerBound)
        snapshot = MenuSnapshot(
            tracker: second.tracker,
            at: clock.now,
            thresholdMinutes: MenuThreshold.hour.rawValue
        )
        #expect(snapshot.reachedCount == 1)
        second.tracker.select(minMinutes: MenuThreshold.hour.rawValue)
        #expect(second.tracker.selected == Set([editorKey]))
        // Confirmed time is now enough for the threshold, but reading or
        // selecting never rewrites history.
        #expect(defaults.historyWrites == 1)
        #expect(second.previousDeparture(for: editorKey) == departure)
    }

    @Test("After a gap in observation the old mark does not reach the threshold")
    func oldMarkDoesNotReachThresholdAfterGap() throws {
        let defaults = HistoryDefaults.make()
        defer { defaults.cleanUp() }
        let clock = HistoryClock()
        let source = HistorySource()
        let editor = historyApp("Editor", pid: 101)
        let browser = historyApp("Browser", pid: 202)
        let editorKey = try #require(editor.key)
        source.apps = [editor, browser]
        source.frontmost = editor
        var first: Workspace? = makeHistoryWorkspace(source, clock: clock, defaults: defaults)

        clock.advance(minutes: 5)
        let departure = clock.now
        source.frontmost = browser
        source.emit(.activated(browser))
        #expect(first?.previousDeparture(for: editorKey) == departure)
        first = nil

        // Four more hours passed without observation. The restored mark is
        // much older than the threshold, but it is not confirmed idle time.
        clock.advance(minutes: 240)
        let second = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        #expect(second.previousDeparture(for: editorKey) == departure)
        #expect(clock.now.timeIntervalSince(departure) == 4 * 60 * 60)
        let row = try #require(historyRow(editorKey, in: second, at: clock))
        #expect(row.minutes == 0)
        #expect(row.isLowerBound)
        #expect(MenuSnapshot.reachedCount(
            in: second.tracker,
            at: clock.now,
            thresholdMinutes: MenuThreshold.hour.rawValue
        ) == 0)
        second.tracker.select(minMinutes: MenuThreshold.hour.rawValue)
        #expect(second.tracker.selected.isEmpty)

        // Even just before the newly confirmed hour, the old mark is only
        // reference text and has no effect on threshold or selection.
        clock.advance(minutes: 59)
        second.refresh(memory: false)
        #expect(second.previousDeparture(for: editorKey) == departure)
        #expect(historyRow(editorKey, in: second, at: clock)?.minutes == 59)
        #expect(historyRow(editorKey, in: second, at: clock)?.isLowerBound == true)
        #expect(MenuSnapshot.reachedCount(
            in: second.tracker,
            at: clock.now,
            thresholdMinutes: MenuThreshold.hour.rawValue
        ) == 0)
        second.tracker.select(minMinutes: MenuThreshold.hour.rawValue)
        #expect(second.tracker.selected.isEmpty)
        #expect(defaults.historyWrites == 1)
    }

    @Test("A restored departure that lies in the future is discarded")
    func futureDepartureIsDiscarded() throws {
        let defaults = HistoryDefaults.make()
        defer { defaults.cleanUp() }
        let clock = HistoryClock()
        let source = HistorySource()
        let editor = historyApp("Editor", pid: 101)
        let browser = historyApp("Browser", pid: 202)
        let editorKey = try #require(editor.key)
        source.apps = [editor, browser]
        source.frontmost = editor
        var first: Workspace? = makeHistoryWorkspace(source, clock: clock, defaults: defaults)

        clock.advance(minutes: 5)
        let departure = clock.now
        source.frontmost = browser
        source.emit(.activated(browser))
        #expect(first?.previousDeparture(for: editorKey) == departure)
        first = nil

        // The clock moved back two minutes since that mark. A mark that is
        // in the future relative to the current clock is not restored.
        clock.now = departure.addingTimeInterval(-60)
        source.frontmost = browser
        let second = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        #expect(second.previousDeparture(for: editorKey) == nil)
        #expect(defaults.historyWrites == 2)
        let raw = try #require(defaults.historyData)
        let entries = try #require(
            JSONSerialization.jsonObject(with: raw) as? [[String: Any]]
        )
        #expect(entries.isEmpty)

        let reloaded = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        #expect(reloaded.previousDeparture(for: editorKey) == nil)
        #expect(defaults.historyWrites == 2)
    }

    @Test("A restored departure earlier than the app launch is discarded")
    func departureBeforeLaunchIsDiscarded() throws {
        let defaults = HistoryDefaults.make()
        defer { defaults.cleanUp() }
        let clock = HistoryClock()
        let source = HistorySource()
        let editor = historyApp("Editor", pid: 101)
        let browser = historyApp("Browser", pid: 202)
        let editorKey = try #require(editor.key)
        source.apps = [editor, browser]
        source.frontmost = editor
        var first: Workspace? = makeHistoryWorkspace(source, clock: clock, defaults: defaults)

        clock.advance(minutes: 5)
        source.frontmost = browser
        source.emit(.activated(browser))
        #expect(first?.previousDeparture(for: editorKey) != nil)
        first = nil

        // Corrupt only the stored clock value so it precedes the instance's
        // launch date. Everything else in the record remains valid.
        let raw = try #require(defaults.historyData)
        var entries = try #require(
            JSONSerialization.jsonObject(with: raw) as? [[String: Any]]
        )
        #expect(entries.count == 1)
        entries[0]["departedAt"] = historyStart.addingTimeInterval(-60)
            .timeIntervalSinceReferenceDate
        let edited = try JSONSerialization.data(withJSONObject: entries)
        defaults.set(edited, forKey: ActivityHistory.storageKey)
        defaults.resetWriteCount()

        clock.advance(minutes: 60)
        source.frontmost = browser
        let second = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        #expect(second.previousDeparture(for: editorKey) == nil)
        #expect(defaults.historyWrites == 1)
        let cleaned = try #require(defaults.historyData)
        let remaining = try #require(
            JSONSerialization.jsonObject(with: cleaned) as? [[String: Any]]
        )
        #expect(remaining.isEmpty)

        let reloaded = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        #expect(reloaded.previousDeparture(for: editorKey) == nil)
        #expect(defaults.historyWrites == 1)
    }

    @Test("Without an observed departure nothing is invented or written")
    func noDepartureIsInvented() throws {
        let defaults = HistoryDefaults.make()
        defer { defaults.cleanUp() }
        let clock = HistoryClock()
        let source = HistorySource()
        let editor = historyApp("Editor", pid: 101)
        let browser = historyApp("Browser", pid: 202)
        let doze = historyApp("Простой", pid: 303, identifier: historyOwnID)
        source.apps = [editor, browser, doze]
        source.frontmost = editor

        let workspace = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        #expect(workspace.previousDeparture(for: editor.key!) == nil)
        #expect(workspace.previousDeparture(for: browser.key!) == nil)

        clock.advance(minutes: 30)
        workspace.refresh(memory: false)
        workspace.refresh(memory: true)
        source.emit(.woke)
        // Opening the utility's own menu or activating the already active
        // application is not a switch away from anything.
        source.frontmost = doze
        source.emit(.activated(doze))
        workspace.refresh(memory: false)
        source.frontmost = nil
        workspace.refresh(memory: false)
        source.frontmost = editor
        source.emit(.activated(editor))
        _ = workspace.tracker.rows(at: clock.now)
        _ = workspace.previousDeparture(for: editor.key!)

        #expect(workspace.previousDeparture(for: editor.key!) == nil)
        #expect(workspace.previousDeparture(for: browser.key!) == nil)
        #expect(historyRow(editor.key, in: workspace, at: clock)?.isSelectable == false)
        #expect(historyRow(browser.key, in: workspace, at: clock)?.isLowerBound == true)
        #expect(defaults.historyWrites == 0)
        #expect(defaults.historyData == nil)
    }

    @Test("Leaving and returning changes only the affected note and writes once per change")
    func returnClearsAndNextDepartureReplaces() throws {
        let defaults = HistoryDefaults.make()
        defer { defaults.cleanUp() }
        let clock = HistoryClock()
        let source = HistorySource()
        let editor = historyApp("Editor", pid: 101)
        let browser = historyApp("Browser", pid: 202)
        source.apps = [editor, browser]
        source.frontmost = editor
        let editorKey = try #require(editor.key)
        let browserKey = try #require(browser.key)
        let doze = historyApp("Простой", pid: 303, identifier: historyOwnID)
        let workspace = makeHistoryWorkspace(source, clock: clock, defaults: defaults)

        clock.advance(minutes: 5)
        let firstEditorDeparture = clock.now
        source.frontmost = browser
        source.emit(.activated(browser))
        #expect(workspace.previousDeparture(for: editorKey) == firstEditorDeparture)
        #expect(workspace.previousDeparture(for: browserKey) == nil)
        #expect(defaults.historyWrites == 1)

        // Redrawing/own menu focus does not create another departure.
        source.apps = [editor, browser, doze]
        source.frontmost = doze
        source.emit(.activated(doze))
        workspace.refresh(memory: true)
        #expect(workspace.previousDeparture(for: editorKey) == firstEditorDeparture)
        #expect(workspace.previousDeparture(for: browserKey) == nil)
        #expect(defaults.historyWrites == 1)

        clock.advance(minutes: 10)
        let browserDeparture = clock.now
        source.apps = [editor, browser]
        source.frontmost = editor
        source.emit(.activated(editor))

        #expect(workspace.previousDeparture(for: editorKey) == nil)
        #expect(workspace.previousDeparture(for: browserKey) == browserDeparture)
        #expect(historyRow(editorKey, in: workspace, at: clock)?.isSelectable == false)
        #expect(historyRow(browserKey, in: workspace, at: clock)?.isLowerBound == false)
        #expect(defaults.historyWrites == 2)

        // Same frontmost snapshots are reads, not changes.
        workspace.refresh(memory: false)
        workspace.refresh(memory: true)
        clock.advance(minutes: 3)
        workspace.refresh(memory: false)
        #expect(workspace.previousDeparture(for: editorKey) == nil)
        #expect(workspace.previousDeparture(for: browserKey) == browserDeparture)
        #expect(defaults.historyWrites == 2)

        clock.advance(minutes: 7)
        let secondEditorDeparture = clock.now
        source.frontmost = browser
        source.emit(.activated(browser))

        #expect(workspace.previousDeparture(for: editorKey) == secondEditorDeparture)
        #expect(workspace.previousDeparture(for: browserKey) == nil)
        #expect(defaults.historyWrites == 3)

        // A fresh Workspace reads exactly that one new note, not an earlier one.
        clock.advance(minutes: 30)
        let reloaded = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        #expect(reloaded.previousDeparture(for: editorKey) == secondEditorDeparture)
        #expect(reloaded.previousDeparture(for: browserKey) == nil)
        #expect(defaults.historyWrites == 3)
    }

    @Test("Only the four minimal fields are persisted, identified by bundle id, PID and launch date")
    func persistedDataIsMinimal() throws {
        let defaults = HistoryDefaults.make()
        defer { defaults.cleanUp() }
        let clock = HistoryClock()
        let source = HistorySource()
        let editor = historyApp(
            "Secret Editor Title",
            pid: 101,
            identifier: "com.example.editor"
        )
        let browser = historyApp("Browser", pid: 202)
        source.apps = [editor, browser]
        source.frontmost = editor
        let workspace = makeHistoryWorkspace(source, clock: clock, defaults: defaults)

        clock.advance(minutes: 5)
        source.frontmost = browser
        source.emit(.activated(browser))

        let data = try #require(defaults.historyData)
        let entries = try #require(
            JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        )
        #expect(entries.count == 1)
        #expect(Set(entries[0].keys) == ["identifier", "pid", "launched", "departedAt"])
        #expect(entries[0]["identifier"] as? String == "com.example.editor")
        #expect(entries[0]["pid"] as? Int == 101)
        #expect(entries[0]["launched"] is NSNumber)
        #expect(entries[0]["departedAt"] is NSNumber)
        let json = try #require(String(data: data, encoding: .utf8))
        #expect(!json.contains("Secret Editor Title"))
        #expect(!json.contains("Browser"))
        #expect(workspace.previousDeparture(for: editor.key!) == clock.now)
    }

    @Test("A restored background note survives launch and clears when that app gains focus")
    func restoredNoteClearsOnNewFocus() throws {
        let defaults = HistoryDefaults.make()
        defer { defaults.cleanUp() }
        let clock = HistoryClock()
        let source = HistorySource()
        let editor = historyApp("Editor", pid: 101)
        let browser = historyApp("Browser", pid: 202)
        let editorKey = try #require(editor.key)
        let browserKey = try #require(browser.key)
        source.apps = [editor, browser]
        source.frontmost = editor
        var previous: Workspace? = makeHistoryWorkspace(source, clock: clock, defaults: defaults)

        clock.advance(minutes: 5)
        let departure = clock.now
        source.frontmost = browser
        source.emit(.activated(browser))
        #expect(previous?.previousDeparture(for: editorKey) == departure)
        previous = nil

        clock.advance(minutes: 120)
        let relaunched = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        #expect(relaunched.previousDeparture(for: editorKey) == departure)
        #expect(defaults.historyWrites == 1)
        // A mere refresh while Editor is still in the background is not a focus.
        relaunched.refresh(memory: true)
        #expect(relaunched.previousDeparture(for: editorKey) == departure)
        #expect(defaults.historyWrites == 1)

        clock.advance(minutes: 5)
        let returnTime = clock.now
        source.frontmost = editor
        source.emit(.activated(editor))

        #expect(relaunched.previousDeparture(for: editorKey) == nil)
        #expect(relaunched.previousDeparture(for: browserKey) == returnTime)
        #expect(historyRow(editorKey, in: relaunched, at: clock)?.isSelectable == false)
        #expect(historyRow(browserKey, in: relaunched, at: clock)?.isLowerBound == false)
        #expect(defaults.historyWrites == 2)

        // The cleared note stays gone after another restart.
        let again = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        #expect(again.previousDeparture(for: editorKey) == nil)
        #expect(again.previousDeparture(for: browserKey) == returnTime)
        #expect(defaults.historyWrites == 2)
    }

    @Test("An already frontmost app at launch is an observed return and loses its restored note")
    func frontmostAtLaunchIsAReturn() throws {
        let defaults = HistoryDefaults.make()
        defer { defaults.cleanUp() }
        let clock = HistoryClock()
        let source = HistorySource()
        let editor = historyApp("Editor", pid: 101)
        let browser = historyApp("Browser", pid: 202)
        let editorKey = try #require(editor.key)
        source.apps = [editor, browser]
        source.frontmost = editor
        var first: Workspace? = makeHistoryWorkspace(source, clock: clock, defaults: defaults)

        clock.advance(minutes: 5)
        source.frontmost = browser
        source.emit(.activated(browser))
        #expect(first?.previousDeparture(for: editorKey) == clock.now)
        #expect(defaults.historyWrites == 1)
        first = nil

        clock.advance(minutes: 60)
        source.frontmost = editor
        let second = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        #expect(second.previousDeparture(for: editorKey) == nil)
        #expect(defaults.historyWrites == 2)
        #expect(historyRow(editorKey, in: second, at: clock)?.isSelectable == false)

        // The removal is durable: no old note returns after another restart.
        clock.advance(minutes: 10)
        let third = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        #expect(third.previousDeparture(for: editorKey) == nil)
        #expect(defaults.historyWrites == 2)
    }

    @Test("Fresh focus clears a restored note for an app started in the background")
    func newFocusClearsRestoredNote() throws {
        let defaults = HistoryDefaults.make()
        defer { defaults.cleanUp() }
        let clock = HistoryClock()
        let source = HistorySource()
        let editor = historyApp("Editor", pid: 101)
        let browser = historyApp("Browser", pid: 202)
        let editorKey = try #require(editor.key)
        source.apps = [editor, browser]
        source.frontmost = editor
        var first: Workspace? = makeHistoryWorkspace(source, clock: clock, defaults: defaults)

        clock.advance(minutes: 5)
        let departure = clock.now
        source.frontmost = browser
        source.emit(.activated(browser))
        #expect(first?.previousDeparture(for: editorKey) == departure)
        first = nil

        // At launch no real app is known as frontmost. The restored record is
        // still only a reference; the first explicit focus clears it.
        clock.advance(minutes: 60)
        source.frontmost = nil
        let second = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        #expect(second.previousDeparture(for: editorKey) == departure)
        #expect(defaults.historyWrites == 1)

        clock.advance(minutes: 5)
        source.frontmost = editor
        source.emit(.activated(editor))
        #expect(second.previousDeparture(for: editorKey) == nil)
        #expect(defaults.historyWrites == 2)
    }

    @Test("A closed instance is discarded and does not leak into persistence")
    func closedInstanceIsDiscarded() throws {
        let defaults = HistoryDefaults.make()
        defer { defaults.cleanUp() }
        let clock = HistoryClock()
        let source = HistorySource()
        let editor = historyApp("Editor", pid: 101)
        let browser = historyApp("Browser", pid: 202)
        let editorKey = try #require(editor.key)
        let browserKey = try #require(browser.key)
        source.apps = [editor, browser]
        source.frontmost = editor
        let workspace = makeHistoryWorkspace(source, clock: clock, defaults: defaults)

        clock.advance(minutes: 5)
        source.frontmost = browser
        source.emit(.activated(browser))
        clock.advance(minutes: 5)
        source.frontmost = editor
        source.emit(.activated(editor))
        #expect(workspace.previousDeparture(for: editorKey) == nil)
        #expect(workspace.previousDeparture(for: browserKey) == clock.now)
        #expect(defaults.historyWrites == 2)

        // Browser closes while its departure is still recorded.
        source.apps = [editor]
        source.emit(.terminated(browser))
        #expect(workspace.previousDeparture(for: browserKey) == nil)
        #expect(historyRow(browserKey, in: workspace, at: clock) == nil)
        #expect(defaults.historyWrites == 3)

        // Neither refreshes nor a new Workspace can resurrect the closed note.
        workspace.refresh(memory: false)
        let reloaded = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        #expect(reloaded.previousDeparture(for: browserKey) == nil)
        #expect(defaults.historyWrites == 3)

        let raw = try #require(defaults.historyData)
        let json = try #require(String(data: raw, encoding: .utf8))
        #expect(!json.contains("com.example.browser"))
    }

    @Test("A closed instance missing without a termination event is pruned on the next snapshot")
    func snapshotPrunesMissingInstance() throws {
        let defaults = HistoryDefaults.make()
        defer { defaults.cleanUp() }
        let clock = HistoryClock()
        let source = HistorySource()
        let editor = historyApp("Editor", pid: 101)
        let browser = historyApp("Browser", pid: 202)
        let editorKey = try #require(editor.key)
        source.apps = [editor, browser]
        source.frontmost = editor
        var workspace: Workspace? = makeHistoryWorkspace(source, clock: clock, defaults: defaults)

        clock.advance(minutes: 5)
        source.frontmost = browser
        source.emit(.activated(browser))
        #expect(workspace?.previousDeparture(for: editorKey) == clock.now)
        #expect(defaults.historyWrites == 1)
        workspace = nil

        // Editor disappeared while the utility was closed. The restored raw
        // record is stale and must not be returned or kept in the store.
        clock.advance(minutes: 5)
        source.apps = [browser]
        source.frontmost = browser
        let reloaded = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        #expect(reloaded.previousDeparture(for: editorKey) == nil)
        #expect(defaults.historyWrites == 2)
        let raw = try #require(defaults.historyData)
        let entries = try #require(
            JSONSerialization.jsonObject(with: raw) as? [[String: Any]]
        )
        #expect(entries.isEmpty)
    }

    @Test("A relaunched process with the same PID does not inherit its old note")
    func relaunchWithSamePIDDoesNotInherit() throws {
        let defaults = HistoryDefaults.make()
        defer { defaults.cleanUp() }
        let clock = HistoryClock()
        let source = HistorySource()
        let editor = historyApp("Editor", pid: 101)
        let browser = historyApp("Browser", pid: 202)
        let oldKey = try #require(editor.key)
        source.apps = [editor, browser]
        source.frontmost = editor
        let workspace = makeHistoryWorkspace(source, clock: clock, defaults: defaults)

        clock.advance(minutes: 5)
        source.frontmost = browser
        source.emit(.activated(browser))
        let oldDeparture = try #require(workspace.previousDeparture(for: oldKey))
        #expect(defaults.historyWrites == 1)

        clock.advance(minutes: 5)
        let relaunched = historyApp(
            "Editor",
            pid: 101,
            launchDate: historyStart.addingTimeInterval(1_000)
        )
        let newKey = try #require(relaunched.key)
        #expect(newKey != oldKey)
        source.apps = [relaunched, browser]
        source.frontmost = browser
        source.emit(.launched(relaunched))

        #expect(workspace.previousDeparture(for: oldKey) == nil)
        #expect(workspace.previousDeparture(for: newKey) == nil)
        #expect(historyRow(oldKey, in: workspace, at: clock) == nil)
        #expect(historyRow(newKey, in: workspace, at: clock)?.isLowerBound == true)
        #expect(defaults.historyWrites == 2)

        // Leaving the new instance starts its own record. It never revives
        // the old launch date or the old departure time.
        clock.advance(minutes: 10)
        let newDeparture = clock.now
        source.frontmost = relaunched
        source.emit(.activated(relaunched))
        #expect(workspace.previousDeparture(for: newKey) == nil)
        #expect(workspace.previousDeparture(for: oldKey) == nil)
        #expect(workspace.previousDeparture(for: browser.key!) == newDeparture)

        clock.advance(minutes: 10)
        source.frontmost = browser
        source.emit(.activated(browser))
        #expect(workspace.previousDeparture(for: newKey) == clock.now)
        #expect(workspace.previousDeparture(for: oldKey) == nil)
        #expect(workspace.previousDeparture(for: newKey) != oldDeparture)

        let raw = try #require(defaults.historyData)
        let json = try #require(String(data: raw, encoding: .utf8))
        #expect(!json.contains(String(Int(oldDeparture.timeIntervalSince1970))))
    }

    @Test("The same PID and launch date with a different bundle id is not the same instance")
    func bundleIdentifierIsPartOfIdentity() throws {
        let defaults = HistoryDefaults.make()
        defer { defaults.cleanUp() }
        let clock = HistoryClock()
        let source = HistorySource()
        let editor = historyApp("Editor", pid: 101)
        let browser = historyApp("Browser", pid: 202)
        let key = try #require(editor.key)
        source.apps = [editor, browser]
        source.frontmost = editor
        var first: Workspace? = makeHistoryWorkspace(source, clock: clock, defaults: defaults)

        clock.advance(minutes: 5)
        source.frontmost = browser
        source.emit(.activated(browser))
        #expect(first?.previousDeparture(for: key) == clock.now)
        first = nil

        let differentBundle = historyApp(
            "Impostor",
            pid: 101,
            identifier: "com.example.impostor"
        )
        #expect(differentBundle.key == key)
        source.apps = [differentBundle, browser]
        source.frontmost = browser
        let second = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        #expect(second.previousDeparture(for: key) == nil)
        // The stale record for the old bundle was pruned, not returned for
        // the new bundle that happens to share PID and launch date.
        #expect(defaults.historyWrites == 2)
    }

    @Test("Corrupt or mistyped stored history is ignored safely and replaced only on a real change")
    func corruptHistoryIsFaultTolerant() throws {
        let defaults = HistoryDefaults.make()
        defer { defaults.cleanUp() }
        let clock = HistoryClock()
        let source = HistorySource()
        let editor = historyApp("Editor", pid: 101)
        let browser = historyApp("Browser", pid: 202)
        let editorKey = try #require(editor.key)
        source.apps = [editor, browser]
        source.frontmost = editor

        let broken = Data("{not valid history".utf8)
        defaults.set(broken, forKey: ActivityHistory.storageKey)
        #expect(defaults.historyWrites == 1)
        defaults.resetWriteCount()

        let workspace = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        #expect(workspace.previousDeparture(for: editorKey) == nil)
        #expect(workspace.previousDeparture(for: browser.key!) == nil)
        #expect(defaults.historyData == broken)
        #expect(defaults.historyWrites == 0)
        workspace.refresh(memory: true)
        _ = workspace.tracker.rows(at: clock.now)
        #expect(defaults.historyData == broken)
        #expect(defaults.historyWrites == 0)

        // A real departure can replace corrupt data with a valid minimal store.
        clock.advance(minutes: 5)
        let departure = clock.now
        source.frontmost = browser
        source.emit(.activated(browser))
        #expect(workspace.previousDeparture(for: editorKey) == departure)
        #expect(defaults.historyWrites == 1)
        let data = try #require(defaults.historyData)
        #expect(data != broken)
        let entries = try #require(
            JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        )
        #expect(entries.count == 1)
        #expect(entries[0]["identifier"] as? String == "com.example.editor")

        let reloaded = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        #expect(reloaded.previousDeparture(for: editorKey) == departure)
        #expect(defaults.historyWrites == 1)

        // A wrong stored type is also treated as no history and is not coerced
        // or overwritten during a read.
        defaults.set("not data", forKey: ActivityHistory.storageKey)
        defaults.resetWriteCount()
        let mistyped = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        #expect(mistyped.previousDeparture(for: editorKey) == nil)
        #expect(defaults.historyWrites == 0)
        #expect((defaults.object(forKey: ActivityHistory.storageKey) as? String) == "not data")
    }

    @Test("A fake source has no persistent history by default; it still remembers in memory")
    func fakeSourceDefaultsToNoPersistence() throws {
        let defaults = HistoryDefaults.make()
        defer { defaults.cleanUp() }
        let clock = HistoryClock()
        let source = HistorySource()
        let editor = historyApp("Editor", pid: 101)
        let browser = historyApp("Browser", pid: 202)
        let editorKey = try #require(editor.key)
        source.apps = [editor, browser]
        source.frontmost = editor

        // No history argument and a substitute source: the workspace only
        // keeps history in memory. It does not write the standard domain.
        let standardBefore = UserDefaults.standard.data(forKey: ActivityHistory.storageKey)
        let workspace = Workspace(
            source: source,
            ownBundleIdentifier: historyOwnID,
            now: { clock.now }
        )
        clock.advance(minutes: 5)
        source.frontmost = browser
        source.emit(.activated(browser))
        #expect(workspace.previousDeparture(for: editorKey) == clock.now)
        #expect(UserDefaults.standard.data(forKey: ActivityHistory.storageKey) == standardBefore)

        // Explicit injection is the opt-in for a test's isolated store; no
        // code path silently switches a fake workspace to UserDefaults.standard.
        let explicit = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        clock.advance(minutes: 5)
        source.frontmost = editor
        source.emit(.activated(editor))
        #expect(explicit.previousDeparture(for: browser.key!) == clock.now)
        #expect(explicit.previousDeparture(for: editorKey) == nil)
        #expect(defaults.historyWrites == 1)
        #expect(defaults.historyData != nil)
    }
}
