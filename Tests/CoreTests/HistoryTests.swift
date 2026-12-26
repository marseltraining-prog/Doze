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
/// current history writes. No test reads or writes the standard domain.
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

private struct LegacyHistoryRecord: Codable {
    let identifier: String
    let pid: Int32
    let launched: Date
    let departedAt: Date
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

private func storedEntries(_ defaults: HistoryDefaults) throws -> [[String: Any]] {
    let data = try #require(defaults.object(forKey: ActivityHistory.storageKey) as? Data)
    return try #require(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
}

private func currentRecord(
    identifier: String,
    pid: Int32,
    launched: Date,
    idleSince: Date,
    isDeparture: Bool
) -> [String: Any] {
    [
        "identifier": identifier,
        "pid": Int(pid),
        "launched": launched.timeIntervalSinceReferenceDate,
        "idleSince": idleSince.timeIntervalSinceReferenceDate,
        "isDeparture": isDeparture,
    ]
}

private func writeCurrentHistory(
    _ entries: [[String: Any]],
    to defaults: HistoryDefaults
) throws {
    let data = try JSONSerialization.data(withJSONObject: entries)
    defaults.set(data, forKey: ActivityHistory.storageKey)
    defaults.resetWriteCount()
}

private func writeLegacyHistory(
    _ records: [LegacyHistoryRecord],
    to defaults: HistoryDefaults
) throws {
    let data = try JSONEncoder().encode(records)
    defaults.set(data, forKey: ActivityHistory.legacyStorageKey)
    defaults.resetWriteCount()
}

@Suite("Activity history")
@MainActor
struct HistoryTests {
    @Test("A never-focused background app restores its first observation across restarts")
    func backgroundFirstObservationRestoresAcrossRestarts() throws {
        let defaults = HistoryDefaults.make()
        defer { defaults.cleanUp() }
        let clock = HistoryClock()
        let source = HistorySource()
        let editorLaunch = historyStart
        let earlierLaunch = historyStart.addingTimeInterval(-7_200)
        let editor = historyApp("Editor", pid: 101, launchDate: editorLaunch)
        let browser = historyApp("Browser", pid: 202, launchDate: earlierLaunch)
        let browserKey = try #require(browser.key)
        source.apps = [editor, browser]
        source.frontmost = editor

        var first: Workspace? = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        #expect(first?.previousDeparture(for: editor.key!) == nil)
        #expect(first?.previousDeparture(for: browserKey) == nil)
        #expect(defaults.historyWrites == 1)

        // The first sighting is saved as an idle start, not as a departure,
        // and it uses the observation time rather than the earlier launch.
        let entries = try storedEntries(defaults)
        #expect(entries.count == 1)
        #expect(entries[0]["identifier"] as? String == "com.example.browser")
        #expect(entries[0]["pid"] as? Int == 202)
        #expect(entries[0]["isDeparture"] as? Bool == false)
        let firstSaved = try #require(
            (entries[0]["idleSince"] as? NSNumber).map {
                Date(timeIntervalSinceReferenceDate: $0.doubleValue)
            }
        )
        #expect(firstSaved == historyStart)
        #expect(firstSaved != earlierLaunch)

        var row = try #require(historyRow(browserKey, in: first!, at: clock))
        #expect(row.minutes == 0)
        #expect(row.estimatedMinutes == nil)
        #expect(row.isLowerBound)
        #expect(first?.previousDeparture(for: browserKey) == nil)

        // Continuous refreshes in this same session keep an ordinary lower
        // bound, without calling it a restored estimate.
        clock.advance(minutes: 5)
        first?.refresh(memory: false)
        row = try #require(historyRow(browserKey, in: first!, at: clock))
        #expect(row.minutes == 5)
        #expect(row.estimatedMinutes == nil)
        #expect(row.isLowerBound)
        #expect(defaults.historyWrites == 1)

        // First restart: the full interval starts at first observation, not
        // at process launch, while confirmed minutes start at this session.
        first = nil
        clock.advance(minutes: 175)
        source.frontmost = editor
        var second: Workspace? = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        #expect(defaults.historyWrites == 1)
        #expect(second?.previousDeparture(for: browserKey) == nil)
        row = try #require(historyRow(browserKey, in: second!, at: clock))
        #expect(row.minutes == 0)
        #expect(row.estimatedMinutes == 180)
        #expect(row.isLowerBound)
        #expect(second?.previousDeparture(for: browserKey) == nil)
        #expect(historyRow(editor.key, in: second!, at: clock)?.estimatedMinutes == nil)

        clock.advance(minutes: 5)
        second?.refresh(memory: false)
        row = try #require(historyRow(browserKey, in: second!, at: clock))
        #expect(row.minutes == 5)
        #expect(row.estimatedMinutes == 185)
        #expect(row.isLowerBound)
        #expect(defaults.historyWrites == 1)
        second?.tracker.select(minMinutes: 60)
        #expect(second?.tracker.selected.isEmpty == true)

        // Second restart: the saved start is still the original first
        // observation, so the estimate continues to grow instead of resetting.
        second = nil
        clock.advance(minutes: 115)
        source.frontmost = editor
        var third: Workspace? = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        #expect(defaults.historyWrites == 1)
        row = try #require(historyRow(browserKey, in: third!, at: clock))
        #expect(row.minutes == 0)
        #expect(row.estimatedMinutes == 300)
        #expect(row.isLowerBound)
        #expect(third?.previousDeparture(for: browserKey) == nil)

        clock.advance(minutes: 5)
        third?.refresh(memory: false)
        row = try #require(historyRow(browserKey, in: third!, at: clock))
        #expect(row.minutes == 5)
        #expect(row.estimatedMinutes == 305)
        #expect(third?.previousDeparture(for: browserKey) == nil)
        #expect(defaults.historyWrites == 1)

        // Returning removes the restored estimate. The earlier first sighting
        // is cleared and does not turn into a departure; only the next real
        // leave starts a new confirmed timer and a future restored estimate.
        clock.advance(minutes: 5)
        let browserReturn = clock.now
        source.frontmost = browser
        source.emit(.activated(browser))
        #expect(defaults.historyWrites == 2)
        #expect(third?.previousDeparture(for: browserKey) == nil)
        #expect(third?.previousDeparture(for: editor.key!) == browserReturn)
        row = try #require(historyRow(browserKey, in: third!, at: clock))
        #expect(row.minutes == 0)
        #expect(row.estimatedMinutes == nil)
        #expect(!row.isLowerBound)

        clock.advance(minutes: 5)
        let browserDeparture = clock.now
        source.frontmost = editor
        source.emit(.activated(editor))
        #expect(defaults.historyWrites == 3)
        #expect(third?.previousDeparture(for: browserKey) == browserDeparture)
        row = try #require(historyRow(browserKey, in: third!, at: clock))
        #expect(row.minutes == 0)
        #expect(row.estimatedMinutes == nil)
        #expect(!row.isLowerBound)
        #expect(historyRow(editor.key, in: third!, at: clock)?.estimatedMinutes == nil)

        third = nil
        clock.advance(minutes: 10)
        source.frontmost = editor
        let fourth = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        #expect(defaults.historyWrites == 3)
        #expect(fourth.previousDeparture(for: browserKey) == browserDeparture)
        #expect(fourth.previousDeparture(for: editor.key!) == nil)
        row = try #require(historyRow(browserKey, in: fourth, at: clock))
        #expect(row.minutes == 0)
        #expect(row.estimatedMinutes == 10)
        #expect(row.isLowerBound)
    }

    @Test("A real departure restores its full estimate but only confirmed minutes meet the threshold")
    func realDepartureRestoresEstimateAndKeepsThresholdConfirmed() throws {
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

        var first: Workspace? = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        #expect(defaults.historyWrites == 1)
        #expect(first?.previousDeparture(for: editorKey) == nil)
        #expect(first?.previousDeparture(for: browserKey) == nil)

        clock.advance(minutes: 5)
        let departure = clock.now
        source.frontmost = browser
        source.emit(.activated(browser))
        #expect(first?.previousDeparture(for: editorKey) == departure)
        #expect(first?.previousDeparture(for: browserKey) == nil)
        #expect(defaults.historyWrites == 2)
        var row = try #require(historyRow(editorKey, in: first!, at: clock))
        #expect(row.minutes == 0)
        #expect(row.estimatedMinutes == nil)
        #expect(!row.isLowerBound)
        #expect(row.isSelectable)

        first = nil
        clock.advance(minutes: 180)
        source.frontmost = browser
        var second: Workspace? = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        #expect(defaults.historyWrites == 2)
        #expect(second?.previousDeparture(for: editorKey) == departure)
        #expect(second?.previousDeparture(for: browserKey) == nil)
        row = try #require(historyRow(editorKey, in: second!, at: clock))
        #expect(row.minutes == 0)
        #expect(row.estimatedMinutes == 180)
        #expect(row.isLowerBound)
        #expect(row.isSelectable)

        clock.advance(minutes: 5)
        second?.refresh(memory: false)
        row = try #require(historyRow(editorKey, in: second!, at: clock))
        #expect(row.minutes == 5)
        #expect(row.estimatedMinutes == 185)
        #expect(row.isLowerBound)
        #expect(second?.previousDeparture(for: editorKey) == departure)
        let beforeThreshold = MenuSnapshot(
            tracker: second!.tracker,
            at: clock.now,
            thresholdMinutes: MenuThreshold.hour.rawValue
        )
        #expect(beforeThreshold.reachedCount == 0)
        second?.tracker.select(minMinutes: MenuThreshold.hour.rawValue)
        #expect(second?.tracker.selected.isEmpty == true)
        #expect(defaults.historyWrites == 2)

        clock.advance(minutes: 55)
        second?.refresh(memory: false)
        row = try #require(historyRow(editorKey, in: second!, at: clock))
        #expect(row.minutes == 60)
        #expect(row.estimatedMinutes == 240)
        #expect(row.isLowerBound)
        let atThreshold = MenuSnapshot(
            tracker: second!.tracker,
            at: clock.now,
            thresholdMinutes: MenuThreshold.hour.rawValue
        )
        #expect(atThreshold.reachedCount == 1)
        second?.tracker.select(minMinutes: MenuThreshold.hour.rawValue)
        #expect(second?.tracker.selected == Set([editorKey]))
        #expect(defaults.historyWrites == 2)
        #expect(second?.previousDeparture(for: editorKey) == departure)

        // A second restart starts confirmed time over while the estimate keeps
        // counting from the original real departure.
        second = nil
        clock.advance(minutes: 55)
        source.frontmost = browser
        let third = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        #expect(defaults.historyWrites == 2)
        #expect(third.previousDeparture(for: editorKey) == departure)
        row = try #require(historyRow(editorKey, in: third, at: clock))
        #expect(row.minutes == 0)
        #expect(row.estimatedMinutes == 295)
        #expect(row.isLowerBound)

        clock.advance(minutes: 5)
        third.refresh(memory: false)
        row = try #require(historyRow(editorKey, in: third, at: clock))
        #expect(row.minutes == 5)
        #expect(row.estimatedMinutes == 300)
        #expect(third.previousDeparture(for: editorKey) == departure)
        #expect(defaults.historyWrites == 2)
    }

    @Test("Returning clears the estimate and the old start never comes back")
    func returnClearsEstimateAndOldStartDoesNotReturn() throws {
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

        var first: Workspace? = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        #expect(defaults.historyWrites == 1)
        clock.advance(minutes: 5)
        let editorDeparture = clock.now
        source.frontmost = browser
        source.emit(.activated(browser))
        #expect(first?.previousDeparture(for: editorKey) == editorDeparture)
        #expect(defaults.historyWrites == 2)
        first = nil

        clock.advance(minutes: 180)
        source.frontmost = browser
        var second: Workspace? = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        var row = try #require(historyRow(editorKey, in: second!, at: clock))
        #expect(row.estimatedMinutes == 180)
        #expect(second?.previousDeparture(for: editorKey) == editorDeparture)

        clock.advance(minutes: 5)
        let returnTime = clock.now
        source.frontmost = editor
        source.emit(.activated(editor))
        #expect(defaults.historyWrites == 3)
        #expect(second?.previousDeparture(for: editorKey) == nil)
        #expect(second?.previousDeparture(for: browserKey) == returnTime)
        row = try #require(historyRow(editorKey, in: second!, at: clock))
        #expect(row.minutes == 0)
        #expect(row.estimatedMinutes == nil)
        #expect(!row.isLowerBound)
        #expect(!row.isSelectable)
        row = try #require(historyRow(browserKey, in: second!, at: clock))
        #expect(row.minutes == 0)
        #expect(row.estimatedMinutes == nil)
        #expect(!row.isLowerBound)

        clock.advance(minutes: 5)
        second?.refresh(memory: false)
        row = try #require(historyRow(browserKey, in: second!, at: clock))
        #expect(row.minutes == 5)
        #expect(row.estimatedMinutes == nil)
        #expect(!row.isLowerBound)
        #expect(historyRow(editorKey, in: second!, at: clock)?.estimatedMinutes == nil)
        #expect(defaults.historyWrites == 3)

        // Editor's old estimate is gone for good. Browser's new real departure
        // is the only background start restored after this restart.
        second = nil
        clock.advance(minutes: 120)
        source.frontmost = editor
        let third = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        #expect(defaults.historyWrites == 3)
        #expect(third.previousDeparture(for: editorKey) == nil)
        #expect(third.previousDeparture(for: browserKey) == returnTime)
        #expect(historyRow(editorKey, in: third, at: clock)?.estimatedMinutes == nil)
        row = try #require(historyRow(browserKey, in: third, at: clock))
        #expect(row.minutes == 0)
        #expect(row.estimatedMinutes == 125)
        #expect(row.isLowerBound)

        clock.advance(minutes: 5)
        third.refresh(memory: false)
        row = try #require(historyRow(browserKey, in: third, at: clock))
        #expect(row.minutes == 5)
        #expect(row.estimatedMinutes == 130)
    }

    @Test("Real version-1 departures migrate as real departures, not first observations")
    func versionOneDeparturesMigrateAsRealDepartures() throws {
        let defaults = HistoryDefaults.make()
        defer { defaults.cleanUp() }
        let clock = HistoryClock(historyStart.addingTimeInterval(185 * 60))
        let source = HistorySource()
        let editor = historyApp("Editor", pid: 101)
        let browser = historyApp("Browser", pid: 202)
        let editorKey = try #require(editor.key)
        let departure = historyStart.addingTimeInterval(5 * 60)
        try writeLegacyHistory(
            [
                LegacyHistoryRecord(
                    identifier: "com.example.editor",
                    pid: 101,
                    launched: historyStart,
                    departedAt: departure
                ),
            ],
            to: defaults
        )
        source.apps = [editor, browser]
        source.frontmost = browser

        var first: Workspace? = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        #expect(defaults.historyWrites == 1)
        #expect(defaults.object(forKey: ActivityHistory.legacyStorageKey) == nil)
        #expect(first?.previousDeparture(for: editorKey) == departure)
        #expect(first?.previousDeparture(for: browser.key!) == nil)

        let entries = try storedEntries(defaults)
        #expect(entries.count == 1)
        #expect(
            Set(entries[0].keys)
                == ["identifier", "pid", "launched", "idleSince", "isDeparture"]
        )
        let migratedStart = try #require(
            (entries[0]["idleSince"] as? NSNumber).map {
                Date(timeIntervalSinceReferenceDate: $0.doubleValue)
            }
        )
        #expect(migratedStart == departure)
        #expect(entries[0]["isDeparture"] as? Bool == true)

        var row = try #require(historyRow(editorKey, in: first!, at: clock))
        #expect(row.minutes == 0)
        #expect(row.estimatedMinutes == 180)
        #expect(row.isLowerBound)
        #expect(historyRow(browser.key, in: first!, at: clock)?.estimatedMinutes == nil)

        first = nil
        clock.advance(minutes: 5)
        source.frontmost = browser
        var second: Workspace? = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        #expect(defaults.historyWrites == 1)
        #expect(second?.previousDeparture(for: editorKey) == departure)
        row = try #require(historyRow(editorKey, in: second!, at: clock))
        #expect(row.minutes == 0)
        #expect(row.estimatedMinutes == 185)
        #expect(row.isLowerBound)

        second = nil
        clock.advance(minutes: 55)
        source.frontmost = browser
        let third = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        #expect(defaults.historyWrites == 1)
        #expect(third.previousDeparture(for: editorKey) == departure)
        row = try #require(historyRow(editorKey, in: third, at: clock))
        #expect(row.minutes == 0)
        #expect(row.estimatedMinutes == 240)
        #expect(row.isLowerBound)
    }

    @Test("A migrated version-1 departure for the active app is cleared")
    func versionOneRecordForActiveAppIsCleared() throws {
        let defaults = HistoryDefaults.make()
        defer { defaults.cleanUp() }
        let clock = HistoryClock(historyStart.addingTimeInterval(185 * 60))
        let source = HistorySource()
        let editor = historyApp("Editor", pid: 101)
        let editorKey = try #require(editor.key)
        try writeLegacyHistory(
            [
                LegacyHistoryRecord(
                    identifier: "com.example.editor",
                    pid: 101,
                    launched: historyStart,
                    departedAt: historyStart.addingTimeInterval(5 * 60)
                ),
            ],
            to: defaults
        )
        source.apps = [editor]
        source.frontmost = editor

        var first: Workspace? = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        #expect(defaults.historyWrites == 1)
        #expect(defaults.object(forKey: ActivityHistory.legacyStorageKey) == nil)
        #expect(first?.previousDeparture(for: editorKey) == nil)
        var row = try #require(historyRow(editorKey, in: first!, at: clock))
        #expect(row.minutes == 0)
        #expect(row.estimatedMinutes == nil)
        #expect(!row.isLowerBound)
        #expect(try storedEntries(defaults).isEmpty)

        first = nil
        clock.advance(minutes: 5)
        source.frontmost = editor
        let second = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        #expect(defaults.historyWrites == 1)
        #expect(second.previousDeparture(for: editorKey) == nil)
        row = try #require(historyRow(editorKey, in: second, at: clock))
        #expect(row.estimatedMinutes == nil)
        #expect(!row.isLowerBound)
    }

    @Test("A version-1 departure never transfers to a different bundle with the same PID and launch")
    func versionOneRecordRequiresExactBundleIdentity() throws {
        let defaults = HistoryDefaults.make()
        defer { defaults.cleanUp() }
        let clock = HistoryClock(historyStart.addingTimeInterval(185 * 60))
        let source = HistorySource()
        let editor = historyApp("Editor", pid: 101)
        let impostor = historyApp(
            "Impostor",
            pid: 101,
            identifier: "com.example.impostor"
        )
        let browser = historyApp("Browser", pid: 202)
        let sharedKey = try #require(impostor.key)
        #expect(sharedKey == editor.key)
        try writeLegacyHistory(
            [
                LegacyHistoryRecord(
                    identifier: "com.example.editor",
                    pid: 101,
                    launched: historyStart,
                    departedAt: historyStart.addingTimeInterval(5 * 60)
                ),
            ],
            to: defaults
        )
        source.apps = [impostor, browser]
        source.frontmost = browser

        var first: Workspace? = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        #expect(defaults.historyWrites == 1)
        #expect(defaults.object(forKey: ActivityHistory.legacyStorageKey) == nil)
        #expect(first?.previousDeparture(for: sharedKey) == nil)
        var row = try #require(historyRow(sharedKey, in: first!, at: clock))
        #expect(row.minutes == 0)
        #expect(row.estimatedMinutes == nil)
        #expect(row.isLowerBound)
        #expect(row.isSelectable)

        let entries = try storedEntries(defaults)
        #expect(entries.count == 1)
        #expect(entries[0]["identifier"] as? String == "com.example.impostor")
        #expect(entries[0]["isDeparture"] as? Bool == false)
        let impostorStart = try #require(
            (entries[0]["idleSince"] as? NSNumber).map {
                Date(timeIntervalSinceReferenceDate: $0.doubleValue)
            }
        )
        #expect(impostorStart == clock.now)

        // The impostor's eventual estimate starts at its first observation,
        // not at the migrated departure of the different bundle.
        first = nil
        clock.advance(minutes: 5)
        source.frontmost = browser
        let second = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        #expect(defaults.historyWrites == 1)
        #expect(second.previousDeparture(for: sharedKey) == nil)
        row = try #require(historyRow(sharedKey, in: second, at: clock))
        #expect(row.minutes == 0)
        #expect(row.estimatedMinutes == 5)
        #expect(row.isLowerBound)
    }

    @Test("A future or pre-launch stored start is discarded and replaced by a fresh first sighting")
    func invalidStoredStartsAreDiscarded() throws {
        let now = historyStart.addingTimeInterval(3_600)
        let editor = historyApp("Editor", pid: 101)
        let editorKey = try #require(editor.key)
        let browser = historyApp("Browser", pid: 202)

        // Future idle start.
        do {
            let defaults = HistoryDefaults.make()
            defer { defaults.cleanUp() }
            let clock = HistoryClock(now)
            let source = HistorySource()
            source.apps = [editor, browser]
            source.frontmost = browser
            try writeCurrentHistory(
                [
                    currentRecord(
                        identifier: "com.example.editor",
                        pid: 101,
                        launched: historyStart,
                        idleSince: now.addingTimeInterval(60),
                        isDeparture: true
                    ),
                ],
                to: defaults
            )

            let workspace = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
            #expect(defaults.historyWrites == 1)
            #expect(workspace.previousDeparture(for: editorKey) == nil)
            var row = try #require(historyRow(editorKey, in: workspace, at: clock))
            #expect(row.minutes == 0)
            #expect(row.estimatedMinutes == nil)
            #expect(row.isLowerBound)

            let entries = try storedEntries(defaults)
            #expect(entries.count == 1)
            #expect(entries[0]["isDeparture"] as? Bool == false)
            let freshStart = try #require(
                (entries[0]["idleSince"] as? NSNumber).map {
                    Date(timeIntervalSinceReferenceDate: $0.doubleValue)
                }
            )
            #expect(freshStart == now)
            row = try #require(historyRow(editorKey, in: workspace, at: clock))
            #expect(row.estimatedMinutes == nil)
        }

        // Idle start before the instance existed.
        do {
            let defaults = HistoryDefaults.make()
            defer { defaults.cleanUp() }
            let clock = HistoryClock(now)
            let source = HistorySource()
            source.apps = [editor, browser]
            source.frontmost = browser
            try writeCurrentHistory(
                [
                    currentRecord(
                        identifier: "com.example.editor",
                        pid: 101,
                        launched: historyStart,
                        idleSince: historyStart.addingTimeInterval(-60),
                        isDeparture: true
                    ),
                ],
                to: defaults
            )

            let workspace = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
            #expect(defaults.historyWrites == 1)
            #expect(workspace.previousDeparture(for: editorKey) == nil)
            let row = try #require(historyRow(editorKey, in: workspace, at: clock))
            #expect(row.minutes == 0)
            #expect(row.estimatedMinutes == nil)
            #expect(row.isLowerBound)

            let entries = try storedEntries(defaults)
            #expect(entries.count == 1)
            #expect(entries[0]["isDeparture"] as? Bool == false)
            let freshStart = try #require(
                (entries[0]["idleSince"] as? NSNumber).map {
                    Date(timeIntervalSinceReferenceDate: $0.doubleValue)
                }
            )
            #expect(freshStart == now)
        }
    }

    @Test("Corrupt or mistyped history is safe, preserved for a no-op snapshot, and replaced on an observation")
    func corruptHistoryIsFaultTolerant() throws {
        let editor = historyApp("Editor", pid: 101)
        let browser = historyApp("Browser", pid: 202)
        let broken = Data("{not valid history".utf8)

        // With only an active app there is no background observation to save,
        // so corrupt data is left untouched and reading remains read-only.
        do {
            let defaults = HistoryDefaults.make()
            defer { defaults.cleanUp() }
            let clock = HistoryClock()
            let source = HistorySource()
            source.apps = [editor]
            source.frontmost = editor
            defaults.set(broken, forKey: ActivityHistory.storageKey)
            defaults.resetWriteCount()

            let workspace = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
            #expect(workspace.previousDeparture(for: editor.key!) == nil)
            #expect(defaults.historyWrites == 0)
            #expect(defaults.historyData == broken)
            workspace.refresh(memory: true)
            _ = workspace.tracker.rows(at: clock.now)
            #expect(defaults.historyWrites == 0)
            #expect(defaults.historyData == broken)
        }

        // A first background observation is a real change and safely replaces
        // the damaged payload with the current valid representation.
        do {
            let defaults = HistoryDefaults.make()
            defer { defaults.cleanUp() }
            let clock = HistoryClock()
            let source = HistorySource()
            source.apps = [editor, browser]
            source.frontmost = editor
            defaults.set(broken, forKey: ActivityHistory.storageKey)
            defaults.resetWriteCount()

            let workspace = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
            #expect(workspace.previousDeparture(for: editor.key!) == nil)
            #expect(workspace.previousDeparture(for: browser.key!) == nil)
            #expect(defaults.historyWrites == 1)
            let data = try #require(defaults.historyData)
            #expect(data != broken)
            let entries = try storedEntries(defaults)
            #expect(entries.count == 1)
            #expect(entries[0]["identifier"] as? String == "com.example.browser")
            #expect(entries[0]["isDeparture"] as? Bool == false)
            let browserRow = try #require(historyRow(browser.key, in: workspace, at: clock))
            #expect(browserRow.minutes == 0)
            #expect(browserRow.estimatedMinutes == nil)
        }

        // A wrong stored type is treated as no history and is not coerced or
        // overwritten when this snapshot has no background change to save.
        do {
            let defaults = HistoryDefaults.make()
            defer { defaults.cleanUp() }
            let clock = HistoryClock()
            let source = HistorySource()
            source.apps = [editor]
            source.frontmost = editor
            defaults.set("not data", forKey: ActivityHistory.storageKey)
            defaults.resetWriteCount()

            let workspace = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
            #expect(workspace.previousDeparture(for: editor.key!) == nil)
            #expect(defaults.historyWrites == 0)
            #expect((defaults.object(forKey: ActivityHistory.storageKey) as? String) == "not data")
        }
    }

    @Test("A terminated instance is discarded and does not leak into persistence")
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
        #expect(defaults.historyWrites == 3)

        source.apps = [editor]
        source.emit(.terminated(browser))
        clock.advance(minutes: 5)
        #expect(workspace.previousDeparture(for: browserKey) == nil)
        #expect(historyRow(browserKey, in: workspace, at: clock) == nil)
        #expect(defaults.historyWrites == 4)

        workspace.refresh(memory: false)
        let reloaded = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        #expect(reloaded.previousDeparture(for: browserKey) == nil)
        #expect(defaults.historyWrites == 4)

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
        #expect(defaults.historyWrites == 2)
        workspace = nil

        clock.advance(minutes: 5)
        source.apps = [browser]
        source.frontmost = browser
        let reloaded = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        #expect(reloaded.previousDeparture(for: editorKey) == nil)
        #expect(defaults.historyWrites == 3)
        #expect(try storedEntries(defaults).isEmpty)
    }

    @Test("A relaunched process with the same PID does not inherit its old note or timer")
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
        #expect(defaults.historyWrites == 2)

        clock.advance(seconds: 1_200)
        let relaunchedAt = historyStart.addingTimeInterval(1_200)
        let relaunched = historyApp(
            "Editor",
            pid: 101,
            launchDate: relaunchedAt
        )
        let newKey = try #require(relaunched.key)
        #expect(newKey != oldKey)
        source.apps = [relaunched, browser]
        source.frontmost = browser
        source.emit(.launched(relaunched))

        #expect(workspace.previousDeparture(for: oldKey) == nil)
        #expect(workspace.previousDeparture(for: newKey) == nil)
        #expect(historyRow(oldKey, in: workspace, at: clock) == nil)
        var row = try #require(historyRow(newKey, in: workspace, at: clock))
        #expect(row.minutes == 0)
        #expect(row.estimatedMinutes == nil)
        #expect(row.isLowerBound)
        #expect(defaults.historyWrites == 3)

        clock.advance(minutes: 10)
        source.frontmost = relaunched
        source.emit(.activated(relaunched))
        let newDeparture = clock.now
        #expect(workspace.previousDeparture(for: newKey) == nil)
        #expect(workspace.previousDeparture(for: oldKey) == nil)
        #expect(workspace.previousDeparture(for: browser.key!) == newDeparture)
        #expect(defaults.historyWrites == 4)

        clock.advance(minutes: 10)
        source.frontmost = browser
        source.emit(.activated(browser))
        #expect(workspace.previousDeparture(for: newKey) == clock.now)
        #expect(workspace.previousDeparture(for: oldKey) == nil)
        #expect(workspace.previousDeparture(for: newKey) != oldDeparture)
        #expect(defaults.historyWrites == 5)

        let entries = try storedEntries(defaults)
        #expect(entries.count == 1)
        #expect(entries[0]["isDeparture"] as? Bool == true)
        let storedStart = try #require(
            (entries[0]["idleSince"] as? NSNumber).map {
                Date(timeIntervalSinceReferenceDate: $0.doubleValue)
            }
        )
        #expect(storedStart == clock.now)
        #expect(storedStart != oldDeparture)

        clock.advance(minutes: 5)
        source.frontmost = browser
        let reloaded = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        row = try #require(historyRow(newKey, in: reloaded, at: clock))
        #expect(row.minutes == 0)
        #expect(row.estimatedMinutes == 5)
        #expect(row.isLowerBound)
        #expect(reloaded.previousDeparture(for: oldKey) == nil)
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
        #expect(defaults.historyWrites == 2)
        first = nil

        clock.advance(minutes: 180)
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
        #expect(defaults.historyWrites == 3)

        var row = try #require(historyRow(key, in: second, at: clock))
        #expect(row.entry.identifier == "com.example.impostor")
        #expect(row.minutes == 0)
        #expect(row.estimatedMinutes == nil)
        #expect(row.isLowerBound)

        let entries = try storedEntries(defaults)
        #expect(entries.count == 1)
        #expect(entries[0]["identifier"] as? String == "com.example.impostor")
        #expect(entries[0]["isDeparture"] as? Bool == false)

        // Its first observation, not the old bundle's departure, is the future
        // start for this new bundle identity.
        clock.advance(minutes: 5)
        source.frontmost = browser
        let third = makeHistoryWorkspace(source, clock: clock, defaults: defaults)
        #expect(defaults.historyWrites == 3)
        #expect(third.previousDeparture(for: key) == nil)
        row = try #require(historyRow(key, in: third, at: clock))
        #expect(row.estimatedMinutes == 5)
        #expect(row.minutes == 0)
    }

    @Test("Persisted history stores only identity, idle start and a departure bit")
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
        #expect(defaults.historyWrites == 2)

        let data = try #require(defaults.historyData)
        let entries = try storedEntries(defaults)
        #expect(entries.count == 1)
        #expect(
            Set(entries[0].keys)
                == ["identifier", "pid", "launched", "idleSince", "isDeparture"]
        )
        #expect(entries[0]["identifier"] as? String == "com.example.editor")
        #expect(entries[0]["pid"] as? Int == 101)
        #expect(entries[0]["launched"] is NSNumber)
        #expect(entries[0]["idleSince"] is NSNumber)
        #expect(entries[0]["isDeparture"] as? Bool == true)
        let json = try #require(String(data: data, encoding: .utf8))
        #expect(!json.contains("Secret Editor Title"))
        #expect(!json.contains("Browser"))
        #expect(workspace.previousDeparture(for: editor.key!) == clock.now)
    }

    @Test("Without a real departure no departure is invented while the first background start is saved")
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
        #expect(defaults.historyWrites == 1)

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
        var row = try #require(historyRow(editor.key, in: workspace, at: clock))
        #expect(!row.isSelectable)
        #expect(row.estimatedMinutes == nil)
        row = try #require(historyRow(browser.key, in: workspace, at: clock))
        #expect(row.minutes == 30)
        #expect(row.estimatedMinutes == nil)
        #expect(row.isLowerBound)
        #expect(defaults.historyWrites == 1)

        let entries = try storedEntries(defaults)
        #expect(entries.count == 1)
        #expect(entries[0]["identifier"] as? String == "com.example.browser")
        #expect(entries[0]["isDeparture"] as? Bool == false)
    }

    @Test("A fake source has no persistent history by default; it still remembers observations in memory")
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
        #expect(defaults.historyWrites == 1)
        #expect(explicit.previousDeparture(for: editorKey) == nil)
        clock.advance(minutes: 5)
        source.frontmost = editor
        source.emit(.activated(editor))
        #expect(explicit.previousDeparture(for: browser.key!) == clock.now)
        #expect(explicit.previousDeparture(for: editorKey) == nil)
        #expect(defaults.historyWrites == 2)
        #expect(defaults.historyData != nil)
    }
}
