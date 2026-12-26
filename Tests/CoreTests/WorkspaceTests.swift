import Foundation
import Testing

import Core

// Nothing here starts, inspects or terminates a real application and no user
// setting is touched: every interaction with macOS goes through FakeSource.

private let start = Date(timeIntervalSince1970: 1_700_000_000)
private let ownID = "com.example.doze"

@MainActor
private final class TestClock {
    var now: Date
    init(_ now: Date) { self.now = now }

    func advance(seconds: TimeInterval) {
        now = now.addingTimeInterval(seconds)
    }

    func advance(minutes: Int) {
        advance(seconds: Double(minutes) * 60)
    }
}

@MainActor
private final class FakeSource: WorkspaceSource {
    var apps: [RunningApp] = []
    var frontmost: RunningApp?
    var resident: [Int32: UInt64] = [:]
    var acceptsQuit = true
    var onTerminate: (@MainActor (RunningApp) -> Void)?

    private(set) var memoryReads: [Int32] = []
    private(set) var quitRequests: [Key] = []
    private(set) var observationCount = 0
    private(set) weak var lastToken: FakeToken?

    private var handler: (@MainActor (SystemEvent) -> Void)?

    final class FakeToken: WorkspaceObservation {}

    func runningApplications() -> [RunningApp] { apps }

    func frontmostApplication() -> RunningApp? { frontmost }

    func memoryBytes(for pid: Int32) -> UInt64? {
        memoryReads.append(pid)
        return resident[pid]
    }

    func terminate(_ app: RunningApp) -> Bool {
        guard let key = app.key else { return false }
        quitRequests.append(key)
        guard acceptsQuit else { return false }
        onTerminate?(app)
        return true
    }

    func startObserving(
        _ handler: @escaping @MainActor (SystemEvent) -> Void
    ) -> (any WorkspaceObservation)? {
        observationCount += 1
        self.handler = handler
        let token = FakeToken()
        lastToken = token
        return token
    }

    func emit(_ event: SystemEvent) {
        handler?(event)
    }
}

private func app(
    _ name: String,
    pid: Int32,
    identifier: String? = nil,
    policy: RunningAppPolicy = .regular,
    launchDate: Date? = start
) -> RunningApp {
    RunningApp(
        pid: pid,
        launchDate: launchDate,
        bundleIdentifier: identifier ?? "com.example.\(name.lowercased())",
        name: name,
        policy: policy
    )
}

@MainActor
private func row(_ key: Key?, in workspace: Workspace, at clock: TestClock) -> Row? {
    guard let key else { return nil }
    return workspace.tracker.rows(at: clock.now).first { $0.entry.key == key }
}

@MainActor
private func makeWorkspace(
    _ source: FakeSource,
    clock: TestClock,
    quitTimeout: TimeInterval = Workspace.defaultQuitTimeout
) -> Workspace {
    Workspace(
        source: source,
        ownBundleIdentifier: ownID,
        quitTimeout: quitTimeout,
        now: { clock.now }
    )
}

@Suite("Workspace")
@MainActor
struct WorkspaceTests {
    @Test("Opening the menu keeps the last active app while idle time keeps counting")
    func menuFocusKeepsActiveApp() {
        let clock = TestClock(start)
        let source = FakeSource()
        let editor = app("Editor", pid: 101)
        let browser = app("Browser", pid: 202)
        // Even with a regular activation policy the utility is not a candidate.
        let doze = app("Простой", pid: 303, identifier: ownID, policy: .regular)
        source.apps = [editor, browser]
        source.frontmost = browser

        let workspace = makeWorkspace(source, clock: clock)
        #expect(source.observationCount == 1)
        #expect(row(editor.key, in: workspace, at: clock)?.minutes == 0)
        #expect(row(editor.key, in: workspace, at: clock)?.isLowerBound == true)
        #expect(row(editor.key, in: workspace, at: clock)?.isSelectable == true)
        #expect(row(browser.key, in: workspace, at: clock)?.isSelectable == false)

        clock.advance(minutes: 30)
        workspace.refresh(memory: false)
        #expect(row(editor.key, in: workspace, at: clock)?.minutes == 30)
        #expect(row(editor.key, in: workspace, at: clock)?.isSelectable == true)
        #expect(row(browser.key, in: workspace, at: clock)?.minutes == 0)
        #expect(row(browser.key, in: workspace, at: clock)?.isSelectable == false)

        // The user opens the menu: macOS may report the utility as frontmost.
        source.apps = [editor, browser, doze]
        source.frontmost = doze
        source.emit(.activated(doze))
        clock.advance(minutes: 5)
        workspace.refresh(memory: true)

        var rows = workspace.tracker.rows(at: clock.now)
        #expect(rows.map(\.entry.key) == [editor.key!, browser.key!])
        #expect(row(editor.key, in: workspace, at: clock)?.minutes == 35)
        #expect(row(editor.key, in: workspace, at: clock)?.isSelectable == true)
        // The last real active app stays active: the menu did not pause or switch it.
        #expect(row(browser.key, in: workspace, at: clock)?.minutes == 0)
        #expect(row(browser.key, in: workspace, at: clock)?.isSelectable == false)
        #expect(!source.memoryReads.contains(doze.pid))

        // Closing the menu returns to Browser; nothing was reset in between.
        source.apps = [editor, browser]
        source.frontmost = browser
        source.emit(.activated(browser))
        clock.advance(minutes: 1)
        workspace.refresh(memory: false)
        rows = workspace.tracker.rows(at: clock.now)
        #expect(row(editor.key, in: workspace, at: clock)?.minutes == 36)
        #expect(row(editor.key, in: workspace, at: clock)?.isLowerBound == true)
        #expect(row(browser.key, in: workspace, at: clock)?.isSelectable == false)
    }

    @Test("One explicit click asks only the selected instance to quit; waiting ends on termination")
    func oneQuitRequestPerSelectedInstance() {
        let clock = TestClock(start)
        let source = FakeSource()
        let editor = app("Editor", pid: 101)
        let browser = app("Browser", pid: 202)
        source.apps = [editor, browser]
        source.frontmost = browser
        let workspace = makeWorkspace(source, clock: clock)

        let selectedKey = editor.key!
        workspace.tracker.toggleSelection(for: selectedKey)
        #expect(workspace.tracker.selected == Set([selectedKey]))
        #expect(workspace.pending.isEmpty)
        #expect(workspace.failed.isEmpty)

        workspace.quitSelected()

        let sent = source.quitRequests
        #expect(sent == [selectedKey])
        #expect(workspace.pending == Set([selectedKey]))
        #expect(workspace.failed.isEmpty)
        #expect(workspace.quitStatus.waiting == Set([selectedKey]))
        #expect(workspace.quitStatus.failed.isEmpty)
        #expect(workspace.quitStatus.isWaiting)

        // The system accepted the request; the app is still open and still listed.
        #expect(row(selectedKey, in: workspace, at: clock) != nil)
        #expect(row(selectedKey, in: workspace, at: clock)?.isSelectable == true)

        // A second click while waiting does not send another request.
        workspace.quitSelected()
        #expect(source.quitRequests == [selectedKey])
        #expect(workspace.pending == Set([selectedKey]))

        // Only the termination event ends the wait and removes the row and mark.
        source.apps = [browser]
        source.emit(.terminated(editor))
        #expect(workspace.tracker.rows(at: clock.now).map(\.entry.key) == [browser.key!])
        #expect(workspace.pending.isEmpty)
        #expect(workspace.failed.isEmpty)
        #expect(workspace.tracker.selected.isEmpty)
        #expect(workspace.quitStatus.isIdle)
    }

    @Test("A checked app that became active is skipped and loses its checkmark")
    func activeAppIsNeverAskedToQuit() {
        let clock = TestClock(start)
        let source = FakeSource()
        let editor = app("Editor", pid: 101)
        let browser = app("Browser", pid: 202)
        source.apps = [editor, browser]
        source.frontmost = browser
        let workspace = makeWorkspace(source, clock: clock)

        workspace.tracker.toggleSelection(for: editor.key!)
        #expect(workspace.tracker.selected == Set([editor.key!]))

        // The user returned to Editor. Even before the activation event arrives,
        // a fresh read at quit time sees Editor as the frontmost app.
        source.frontmost = editor
        workspace.quitSelected()

        #expect(source.quitRequests.isEmpty)
        #expect(workspace.pending.isEmpty)
        #expect(workspace.failed.isEmpty)
        #expect(workspace.tracker.selected.isEmpty)
        #expect(row(editor.key, in: workspace, at: clock)?.minutes == 0)
        #expect(row(editor.key, in: workspace, at: clock)?.isSelectable == false)
    }

    @Test("A same-PID relaunch loses the old selection and gets no quit request")
    func relaunchWithSamePIDIsNotQuitByPID() {
        let clock = TestClock(start)
        let source = FakeSource()
        let editor = app("Editor", pid: 101)
        let browser = app("Browser", pid: 202)
        source.apps = [editor, browser]
        source.frontmost = browser
        let workspace = makeWorkspace(source, clock: clock)

        workspace.tracker.toggleSelection(for: editor.key!)
        #expect(workspace.tracker.selected == Set([editor.key!]))

        let relaunched = app(
            "Editor", pid: 101, launchDate: start.addingTimeInterval(120)
        )
        #expect(relaunched.key != editor.key)
        // The old instance is gone, the PID now belongs to a new instance.
        source.apps = [relaunched, browser]
        workspace.quitSelected()

        #expect(source.quitRequests.isEmpty)
        #expect(workspace.pending.isEmpty)
        #expect(workspace.failed.isEmpty)
        #expect(workspace.tracker.selected.isEmpty)
        let rows = workspace.tracker.rows(at: clock.now)
        #expect(rows.contains { $0.entry.key == editor.key! } == false)
        #expect(row(relaunched.key, in: workspace, at: clock)?.isLowerBound == true)
        #expect(row(relaunched.key, in: workspace, at: clock)?.isSelectable == true)
    }

    @Test("Before each terminate the instance is re-read: a switch during the previous request skips the now-active app")
    func switchDuringQuitSkipsNowActiveApp() {
        let clock = TestClock(start)
        let source = FakeSource()
        let alpha = app("Alpha", pid: 101)
        let beta = app("Beta", pid: 202)
        let gamma = app("Gamma", pid: 303)
        source.apps = [alpha, beta, gamma]
        source.frontmost = alpha
        let workspace = makeWorkspace(source, clock: clock)
        clock.advance(minutes: 10)
        source.frontmost = beta
        source.emit(.activated(beta))
        clock.advance(minutes: 10)
        source.frontmost = gamma
        source.emit(.activated(gamma))

        // Alpha has been idle longest, Beta is the next checked app.
        workspace.tracker.selectAll()
        #expect(workspace.tracker.selected == Set([alpha.key!, beta.key!]))
        // When Alpha accepts the request, the user switches to Beta.
        source.onTerminate = { _ in source.frontmost = beta }

        workspace.quitSelected()

        #expect(source.quitRequests == [alpha.key!])
        #expect(workspace.pending == Set([alpha.key!]))
        #expect(workspace.failed.isEmpty)
        // Beta must not receive a request even though it was checked at click time.
        #expect(row(beta.key, in: workspace, at: clock)?.isSelectable == false)
        #expect(row(beta.key, in: workspace, at: clock)?.minutes == 0)
        #expect(workspace.tracker.selected == Set([alpha.key!]))

        // The now-active Beta stays protected on a second click too.
        workspace.quitSelected()
        #expect(source.quitRequests == [alpha.key!])
        #expect(workspace.pending == Set([alpha.key!]))
    }

    @Test("A relaunch during the quit loop is not terminated by PID")
    func relaunchDuringQuitIsNotTerminated() {
        let clock = TestClock(start)
        let source = FakeSource()
        let alpha = app("Alpha", pid: 101)
        let beta = app("Beta", pid: 202)
        let gamma = app("Gamma", pid: 303)
        source.apps = [alpha, beta, gamma]
        source.frontmost = alpha
        let workspace = makeWorkspace(source, clock: clock)
        clock.advance(minutes: 10)
        source.frontmost = beta
        source.emit(.activated(beta))
        clock.advance(minutes: 10)
        source.frontmost = gamma
        source.emit(.activated(gamma))
        workspace.tracker.selectAll()
        #expect(workspace.tracker.selected == Set([alpha.key!, beta.key!]))
        #expect(row(alpha.key, in: workspace, at: clock)?.minutes == 10)

        let relaunchedBeta = app(
            "Beta", pid: 202, launchDate: start.addingTimeInterval(999)
        )
        #expect(relaunchedBeta.key != beta.key)
        // Beta quits and is launched again (same PID, new instance) while the
        // first accepted request is still being processed.
        source.onTerminate = { _ in
            source.apps = [alpha, relaunchedBeta, gamma]
            source.frontmost = gamma
        }

        workspace.quitSelected()

        #expect(source.quitRequests == [alpha.key!])
        #expect(workspace.pending == Set([alpha.key!]))
        let rows = workspace.tracker.rows(at: clock.now)
        #expect(rows.contains { $0.entry.key == beta.key! } == false)
        #expect(rows.contains { $0.entry.key == relaunchedBeta.key! })
        // The new instance was first seen in the background: lower bound, unchecked.
        #expect(row(relaunchedBeta.key, in: workspace, at: clock)?.isLowerBound == true)
        #expect(row(relaunchedBeta.key, in: workspace, at: clock)?.isSelectable == true)
        #expect(workspace.tracker.selected == Set([alpha.key!]))
    }

    @Test("A refused request is shown as failed while the app stays open, and a new click retries")
    func refusalIsVisibleAndRetriedOnlyExplicitly() {
        let clock = TestClock(start)
        let source = FakeSource()
        let editor = app("Editor", pid: 101)
        let browser = app("Browser", pid: 202)
        source.apps = [editor, browser]
        source.frontmost = browser
        let workspace = makeWorkspace(source, clock: clock)
        workspace.tracker.toggleSelection(for: editor.key!)
        source.acceptsQuit = false

        workspace.quitSelected()

        #expect(source.quitRequests == [editor.key!])
        #expect(workspace.pending.isEmpty)
        #expect(workspace.failed == Set([editor.key!]))
        #expect(workspace.quitStatus.failed == Set([editor.key!]))
        #expect(workspace.quitStatus.isWaiting == false)
        #expect(workspace.quitStatus.hasFailures)
        // The application remained open and keeps its checkmark.
        #expect(row(editor.key, in: workspace, at: clock)?.isSelectable == true)
        #expect(workspace.tracker.selected == Set([editor.key!]))

        // A refresh or a read does not repeat the request; the failure stays visible.
        workspace.refresh(memory: true)
        #expect(source.quitRequests == [editor.key!])
        #expect(workspace.failed == Set([editor.key!]))

        // A new explicit click clears the failure and asks again.
        source.acceptsQuit = true
        workspace.quitSelected()
        #expect(source.quitRequests == [editor.key!, editor.key!])
        #expect(workspace.failed.isEmpty)
        #expect(workspace.pending == Set([editor.key!]))
    }

    @Test("Memory is read only on request; unavailable memory stays unknown and is not zero")
    func memoryIsReadOnDemand() {
        let clock = TestClock(start)
        let source = FakeSource()
        let editor = app("Editor", pid: 101)       // known resident
        let browser = app("Browser", pid: 202)     // active, memory unavailable
        let idle = app("Idle", pid: 303)           // known zero
        let finder = app("Finder", pid: 404, identifier: "com.apple.finder")
        source.apps = [editor, browser, idle, finder]
        source.frontmost = browser
        source.resident = [editor.pid: 123_456, idle.pid: 0]
        let workspace = makeWorkspace(source, clock: clock)

        // Building the snapshot does not read memory at all.
        #expect(source.memoryReads.isEmpty)
        #expect(workspace.tracker.rows(at: clock.now).allSatisfy { $0.entry.bytes == nil })

        // The menu opens: memory is read for each candidate main process once.
        workspace.refresh(memory: true)
        #expect(Set(source.memoryReads) == Set([editor.pid, browser.pid, idle.pid]))
        #expect(!source.memoryReads.contains(finder.pid))
        #expect(row(editor.key, in: workspace, at: clock)?.entry.bytes == 123_456)
        #expect(row(browser.key, in: workspace, at: clock)?.entry.bytes == nil)
        #expect(row(idle.key, in: workspace, at: clock)?.entry.bytes == 0)
        #expect(row(finder.key, in: workspace, at: clock) == nil)

        // Unknown memory is not zero: a known zero goes before it in memory order.
        let byMemory = workspace.tracker.rows(at: clock.now, sort: .memory)
        #expect(byMemory.map(\.entry.name) == ["Editor", "Idle", "Browser"])

        // Ordinary refreshes reuse the last values and read no memory again.
        let readsAfterMenu = source.memoryReads.count
        clock.advance(minutes: 5)
        workspace.refresh(memory: false)
        #expect(source.memoryReads.count == readsAfterMenu)
        #expect(row(editor.key, in: workspace, at: clock)?.entry.bytes == 123_456)
        #expect(row(browser.key, in: workspace, at: clock)?.entry.bytes == nil)
        #expect(row(idle.key, in: workspace, at: clock)?.entry.bytes == 0)

        // A fresh menu read picks up new values; an unavailable one clears the old.
        source.resident[editor.pid] = 900_000
        source.resident[idle.pid] = nil
        workspace.refresh(memory: true)
        #expect(source.memoryReads.count == readsAfterMenu + 3)
        #expect(row(editor.key, in: workspace, at: clock)?.entry.bytes == 900_000)
        #expect(row(idle.key, in: workspace, at: clock)?.entry.bytes == nil)
        #expect(row(editor.key, in: workspace, at: clock)?.isSelectable == true)
        #expect(row(browser.key, in: workspace, at: clock)?.entry.bytes == nil)
    }

    @Test("Finder, system services, the utility itself and unreliable instances are excluded")
    func excludedAndUnreliableApps() {
        let clock = TestClock(start)
        let source = FakeSource()
        let editor = app("Editor", pid: 101)
        let finder = app("Finder", pid: 102, identifier: "com.apple.finder")
        let dock = app("Dock", pid: 103, identifier: "com.apple.dock", policy: .accessory)
        let windowServer = app(
            "WindowServer", pid: 104, identifier: "com.apple.WindowServer", policy: .prohibited
        )
        let doze = app("Простой", pid: 105, identifier: ownID, policy: .regular)
        let noLaunchDate = RunningApp(
            pid: 106, launchDate: nil, bundleIdentifier: "com.example.unknown",
            name: "NoLaunchDate", policy: .regular
        )
        let noIdentifier = RunningApp(
            pid: 107, launchDate: start, bundleIdentifier: nil,
            name: "NoIdentifier", policy: .regular
        )
        source.apps = [editor, finder, dock, windowServer, doze, noLaunchDate, noIdentifier]
        source.frontmost = dock   // the latest active app is not a candidate

        let workspace = makeWorkspace(source, clock: clock)
        #expect(workspace.tracker.rows(at: clock.now).map(\.entry.key) == [editor.key!])

        // The only listed app can be checked; excluded instances cannot.
        workspace.tracker.selectAll()
        #expect(workspace.tracker.selected == Set([editor.key!]))
        for excluded in [finder, dock, windowServer, doze] {
            workspace.tracker.toggleSelection(for: excluded.key!)
            #expect(workspace.tracker.selected == Set([editor.key!]))
        }
        // Instances without a reliable identity have no key/row to be checked.
        workspace.tracker.toggleSelection(for: Key(pid: noLaunchDate.pid, launched: start))
        workspace.tracker.toggleSelection(for: Key(pid: noIdentifier.pid, launched: start))
        #expect(workspace.tracker.selected == Set([editor.key!]))

        workspace.tracker.clearSelection()
        workspace.quitSelected()
        #expect(source.quitRequests.isEmpty)
        #expect(workspace.pending.isEmpty)
        #expect(workspace.failed.isEmpty)
        // Even memory is never requested for excluded processes.
        #expect(source.memoryReads.isEmpty)
    }

    @Test("Launch and activation events update rows; returning to a checked app clears its mark")
    func launchAndActivationEvents() {
        let clock = TestClock(start)
        let source = FakeSource()
        let editor = app("Editor", pid: 101)
        let browser = app("Browser", pid: 202)
        source.apps = [editor, browser]
        source.frontmost = editor
        let workspace = makeWorkspace(source, clock: clock)

        // Launch: the new app becomes a lower-bound row immediately.
        let chat = app("Chat", pid: 303)
        source.apps = [editor, browser, chat]
        source.emit(.launched(chat))
        #expect(row(chat.key, in: workspace, at: clock)?.isLowerBound == true)
        #expect(row(chat.key, in: workspace, at: clock)?.isSelectable == true)
        #expect(row(editor.key, in: workspace, at: clock)?.isSelectable == false)

        clock.advance(minutes: 5)
        workspace.tracker.toggleSelection(for: chat.key!)
        #expect(workspace.tracker.selected == Set([chat.key!]))

        // The user returns to Chat: its checkmark is removed and it is active.
        source.frontmost = chat
        source.emit(.activated(chat))
        #expect(workspace.tracker.selected.isEmpty)
        #expect(row(chat.key, in: workspace, at: clock)?.minutes == 0)
        #expect(row(chat.key, in: workspace, at: clock)?.isSelectable == false)
        #expect(row(editor.key, in: workspace, at: clock)?.isLowerBound == false)
        #expect(row(editor.key, in: workspace, at: clock)?.minutes == 0)
        #expect(row(editor.key, in: workspace, at: clock)?.isSelectable == true)
        #expect(row(browser.key, in: workspace, at: clock)?.isSelectable == true)

        // A later switch leaves Chat and starts its exact idle timer.
        clock.advance(minutes: 10)
        source.frontmost = browser
        source.emit(.activated(browser))
        #expect(row(chat.key, in: workspace, at: clock)?.minutes == 0)
        #expect(row(chat.key, in: workspace, at: clock)?.isLowerBound == false)
        #expect(row(chat.key, in: workspace, at: clock)?.isSelectable == true)
        #expect(row(editor.key, in: workspace, at: clock)?.minutes == 10)

        clock.advance(minutes: 10)
        workspace.refresh(memory: false)
        #expect(row(chat.key, in: workspace, at: clock)?.minutes == 10)
        #expect(row(editor.key, in: workspace, at: clock)?.minutes == 20)
        #expect(row(browser.key, in: workspace, at: clock)?.minutes == 0)
        #expect(row(browser.key, in: workspace, at: clock)?.isSelectable == false)
        // Events refresh the snapshot without reading memory.
        #expect(source.memoryReads.isEmpty)
    }

    @Test("Wake refreshes the snapshot; sleep time still counts")
    func wakeEvent() {
        let clock = TestClock(start)
        let source = FakeSource()
        let editor = app("Editor", pid: 101)
        let browser = app("Browser", pid: 202)
        source.apps = [editor, browser]
        source.frontmost = browser
        let workspace = makeWorkspace(source, clock: clock)

        // 09:00 → 16:15, including any sleep, with no intermediate events.
        clock.advance(minutes: 435)
        source.emit(.woke)
        var rows = workspace.tracker.rows(at: clock.now)
        #expect(rows.first { $0.entry.key == editor.key! }?.minutes == 435)
        #expect(rows.first { $0.entry.key == editor.key! }?.isLowerBound == true)
        #expect(rows.first { $0.entry.key == editor.key! }?.isSelectable == true)
        #expect(rows.first { $0.entry.key == browser.key! }?.isSelectable == false)

        // Apps that disappeared during sleep are gone after the wake snapshot.
        workspace.tracker.toggleSelection(for: editor.key!)
        #expect(workspace.tracker.selected == Set([editor.key!]))
        source.apps = [browser]
        source.emit(.woke)
        rows = workspace.tracker.rows(at: clock.now)
        #expect(rows.map(\.entry.key) == [browser.key!])
        #expect(workspace.tracker.selected.isEmpty)
        #expect(source.memoryReads.isEmpty)
    }

    @Test("User exceptions survive workspace refreshes and never receive a quit request")
    func userExceptionsSurviveRefresh() {
        let clock = TestClock(start)
        let source = FakeSource()
        let editor = app("Editor", pid: 101)
        let chat = app("Chat", pid: 202)
        let browser = app("Browser", pid: 303)
        source.apps = [editor, chat, browser]
        source.frontmost = browser
        let workspace = makeWorkspace(source, clock: clock)

        workspace.tracker.exclude(identifier: "com.example.chat")
        workspace.refresh(memory: true)
        #expect(row(chat.key, in: workspace, at: clock)?.isSelectable == false)
        #expect(row(editor.key, in: workspace, at: clock)?.isSelectable == true)

        workspace.tracker.selectAll()
        #expect(workspace.tracker.selected == Set([editor.key!]))
        workspace.quitSelected()
        #expect(source.quitRequests == [editor.key!])
    }

    @Test("Observation starts once and is released with the workspace")
    func observationLifetime() {
        let source = FakeSource()
        let editor = app("Editor", pid: 101)
        source.apps = [editor]
        source.frontmost = editor

        var workspace: Workspace? = makeWorkspace(source, clock: TestClock(start))
        #expect(source.observationCount == 1)
        #expect(source.lastToken != nil)
        // Refreshes never subscribe again.
        workspace?.refresh(memory: false)
        workspace?.refresh(memory: true)
        #expect(source.observationCount == 1)

        workspace = nil
        #expect(source.lastToken == nil)
    }

    @Test("A waiting request that is not terminated by the timeout becomes failed")
    func timeoutMovesPendingToFailed() async throws {
        let clock = TestClock(start)
        let source = FakeSource()
        let editor = app("Editor", pid: 101)
        let browser = app("Browser", pid: 202)
        source.apps = [editor, browser]
        source.frontmost = browser
        let workspace = makeWorkspace(source, clock: clock, quitTimeout: 0.05)
        workspace.tracker.toggleSelection(for: editor.key!)

        workspace.quitSelected()
        #expect(workspace.pending == Set([editor.key!]))
        #expect(workspace.failed.isEmpty)

        try await Task.sleep(nanoseconds: 300_000_000)

        #expect(workspace.pending.isEmpty)
        #expect(workspace.failed == Set([editor.key!]))
        // Still listed and still open: the failed mark describes a real app.
        #expect(row(editor.key, in: workspace, at: clock) != nil)
        #expect(row(editor.key, in: workspace, at: clock)?.isSelectable == true)
        #expect(workspace.tracker.selected == Set([editor.key!]))

        // Termination clears the failure: the user may close the app by hand.
        source.apps = [browser]
        source.emit(.terminated(editor))
        #expect(workspace.failed.isEmpty)
        #expect(workspace.tracker.selected.isEmpty)
    }

    @Test("Termination before the timeout cancels the wait and no failure appears later")
    func terminationBeforeTimeoutClearsWait() async throws {
        let clock = TestClock(start)
        let source = FakeSource()
        let editor = app("Editor", pid: 101)
        let browser = app("Browser", pid: 202)
        source.apps = [editor, browser]
        source.frontmost = browser
        let workspace = makeWorkspace(source, clock: clock, quitTimeout: 0.05)
        workspace.tracker.toggleSelection(for: editor.key!)
        workspace.quitSelected()
        #expect(workspace.pending == Set([editor.key!]))

        source.apps = [browser]
        source.emit(.terminated(editor))
        #expect(workspace.pending.isEmpty)
        #expect(workspace.failed.isEmpty)

        try await Task.sleep(nanoseconds: 300_000_000)

        #expect(workspace.pending.isEmpty)
        #expect(workspace.failed.isEmpty)
        #expect(workspace.tracker.selected.isEmpty)
    }

    @Test("A pending request older than the timeout is promoted when a refresh arrives")
    func refreshPromotesExpiredPending() {
        let clock = TestClock(start)
        let source = FakeSource()
        let editor = app("Editor", pid: 101)
        let browser = app("Browser", pid: 202)
        source.apps = [editor, browser]
        source.frontmost = browser
        // A long real timeout: this test only advances the injected clock.
        let workspace = makeWorkspace(source, clock: clock, quitTimeout: 60)
        workspace.tracker.toggleSelection(for: editor.key!)
        workspace.quitSelected()
        #expect(workspace.pending == Set([editor.key!]))

        clock.advance(seconds: 59)
        workspace.refresh(memory: false)
        #expect(workspace.pending == Set([editor.key!]))
        #expect(workspace.failed.isEmpty)

        clock.advance(seconds: 1)
        workspace.refresh(memory: false)
        #expect(workspace.pending.isEmpty)
        #expect(workspace.failed == Set([editor.key!]))
        #expect(workspace.tracker.selected == Set([editor.key!]))
    }
}
