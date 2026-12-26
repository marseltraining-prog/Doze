import AppKit
import Combine
import Darwin
import Foundation

/// The activation policy of a running application, mirrored so tests can
/// describe applications without creating real ones.
public enum RunningAppPolicy: Equatable, Hashable, Sendable {
    case regular
    case accessory
    case prohibited
}

/// A running application as reported by the system at one moment.
///
/// `launchDate` comes from `NSRunningApplication.launchDate`; together with the
/// PID it identifies exactly this instance. When macOS does not report it the
/// instance has no reliable identity and can never be quit.
public struct RunningApp: Equatable, Hashable, Sendable {
    public let pid: Int32
    public let launchDate: Date?
    public let bundleIdentifier: String?
    public let name: String
    public let policy: RunningAppPolicy

    public init(
        pid: Int32,
        launchDate: Date?,
        bundleIdentifier: String?,
        name: String,
        policy: RunningAppPolicy
    ) {
        self.pid = pid
        self.launchDate = launchDate
        self.bundleIdentifier = bundleIdentifier
        self.name = name
        self.policy = policy
    }

    /// The identity of this exact instance, or nil when there is no launch date.
    public var key: Key? {
        launchDate.map { Key(pid: pid, launched: $0) }
    }
}

/// Events the system source reports to the workspace.
public enum SystemEvent: Equatable, Sendable {
    case launched(RunningApp)
    case activated(RunningApp)
    case terminated(RunningApp)
    case woke
}

/// Keeps an event subscription alive; releasing it ends observation.
public protocol WorkspaceObservation: AnyObject {}

/// Everything the workspace needs from macOS. `NSWorkspaceSource` is the real
/// implementation; tests substitute an in-memory fake.
@MainActor
public protocol WorkspaceSource: AnyObject {
    func runningApplications() -> [RunningApp]
    func frontmostApplication() -> RunningApp?
    /// Resident memory of the main process, or nil when it cannot be read.
    func memoryBytes(for pid: Int32) -> UInt64?
    /// Asks exactly `app` to quit normally and reports whether macOS accepted
    /// the request. It must never target a different instance with the same PID.
    func terminate(_ app: RunningApp) -> Bool
    /// Observes launch, activation, termination and wake events.
    func startObserving(
        _ handler: @escaping @MainActor (SystemEvent) -> Void
    ) -> (any WorkspaceObservation)?
}

/// The main-actor bridge between macOS events, the idle model and the menu.
@MainActor
public final class Workspace: ObservableObject {
    @Published public var tracker: Tracker

    /// Requests accepted by the system; these applications are still running.
    @Published public internal(set) var pending: Set<Key> = []

    /// Applications the system refused to quit, or whose accepted request did
    /// not finish within the timeout; they are still running.
    @Published public internal(set) var failed: Set<Key> = []

    /// Seconds an accepted request may stay in `pending` before the application
    /// is considered still open and the key moves to `failed`.
    public nonisolated static let defaultQuitTimeout: TimeInterval = 10

    let source: any WorkspaceSource
    let clock: () -> Date
    let quitTimeout: TimeInterval
    let ownIdentifier: String?
    var history: ActivityHistory

    /// The last real frontmost application. It survives the moments when the
    /// utility itself holds focus (its menu is open).
    var lastActiveKey: Key?
    /// The app that was active in the latest model snapshot.
    private var lastResolvedActive: Key?
    /// Last memory read per instance; reused when memory was not requested.
    var knownMemory: [Key: UInt64] = [:]
    /// Candidate applications from the most recent snapshot.
    var runningCandidates: [RunningApp] = []

    /// When each accepted quit request was sent.
    var pendingSince: [Key: Date] = [:]
    /// Timeout tasks of accepted requests, cancelled on termination.
    var expiryTasks: [Key: Task<Void, Never>] = [:]

    private var observation: (any WorkspaceObservation)?

    static let finderIdentifier = "com.apple.finder"

    /// - Parameters:
    ///   - source: system adapter; `NSWorkspaceSource` when nil.
    ///   - ownBundleIdentifier: identifier of this utility. Its processes are
    ///     never listed or quit; defaults to the main bundle identifier.
    ///   - quitTimeout: seconds an accepted request may wait for termination.
    ///   - now: clock used for every timestamp given to the model.
    ///   - history: local departure store. With no `source`, the real
    ///     workspace uses `UserDefaults.standard`. A substitute source uses
    ///     memory only unless a store is supplied explicitly.
    public init(
        source: (any WorkspaceSource)? = nil,
        ownBundleIdentifier: String? = nil,
        quitTimeout: TimeInterval = Workspace.defaultQuitTimeout,
        now: @escaping () -> Date = Date.init,
        history: ActivityHistory? = nil
    ) {
        let usesRealSource = source == nil
        self.source = source ?? NSWorkspaceSource()
        self.ownIdentifier = ownBundleIdentifier ?? Bundle.main.bundleIdentifier
        self.quitTimeout = quitTimeout
        self.clock = now
        self.history = history ?? (
            usesRealSource
                ? ActivityHistory(defaults: .standard)
                : ActivityHistory.disabled
        )
        self.tracker = Tracker()
        self.observation = self.source.startObserving { [weak self] event in
            self?.handle(event)
        }
        refresh(memory: false)
    }

    /// Re-reads the running applications from the system.
    ///
    /// With `memory: true` the resident memory of every candidate main process
    /// is read now; with `memory: false` the last read values are reused and
    /// memory is not read at all.
    public func refresh(memory: Bool) {
        apply(
            apps: source.runningApplications(),
            frontmost: source.frontmostApplication(),
            memory: memory
        )
    }

    /// The last departure that was really observed from this live instance.
    /// A background instance first seen without a focus is remembered for its
    /// restored estimate, but is not reported here as a departure. No history
    /// is returned for a closed or relaunched instance, an active instance or
    /// after the user has returned to the app.
    public func previousDeparture(for key: Key) -> Date? {
        history.departure(for: key)
    }

    private func apply(apps: [RunningApp], frontmost: RunningApp?, memory: Bool) {
        apply(apps: apps, frontmost: frontmost, memory: memory, explicitFocus: false)
    }

    private func apply(
        apps: [RunningApp],
        frontmost: RunningApp?,
        memory: Bool,
        explicitFocus: Bool
    ) {
        let candidates = apps.filter(isCandidate)
        runningCandidates = candidates
        let entries = makeEntries(from: candidates, readMemory: memory)
        let now = clock()
        let previousFocus = lastActiveKey
        let previousActive = lastResolvedActive
        let active = resolveActiveKey(frontmost: frontmost, entries: entries)
        let focus = historyFocus(frontmost: frontmost, explicitFocus: explicitFocus)
        let restoredIdleStarts = history.observe(
            entries: entries,
            previousFocus: previousFocus,
            previousActive: previousActive,
            active: active,
            focus: focus,
            at: now
        )
        tracker.update(
            entries,
            active: active,
            now: now,
            restoredIdleStarts: restoredIdleStarts
        )
        lastResolvedActive = active
        reconcileQuitState(runningKeys: Set(entries.map(\.key)))
    }

    private func historyFocus(
        frontmost: RunningApp?,
        explicitFocus: Bool
    ) -> ActivityHistory.Focus? {
        guard let frontmost, !isOwnApplication(frontmost) else { return nil }
        return ActivityHistory.Focus(
            key: frontmost.key,
            isExplicit: explicitFocus
        )
    }

    /// Remembers the last real frontmost application, but keeps the previous
    /// one while the utility itself (or nothing) is frontmost. Only an entry
    /// that is really listed can be the active application of the model.
    private func resolveActiveKey(frontmost: RunningApp?, entries: [Entry]) -> Key? {
        if let frontmost, !isOwnApplication(frontmost) {
            lastActiveKey = frontmost.key
        }
        guard let lastActiveKey, entries.contains(where: { $0.key == lastActiveKey }) else {
            return nil
        }
        return lastActiveKey
    }

    private func isOwnApplication(_ app: RunningApp) -> Bool {
        if app.pid == ProcessInfo.processInfo.processIdentifier { return true }
        guard let ownIdentifier else { return false }
        return app.bundleIdentifier == ownIdentifier
    }

    private func isCandidate(_ app: RunningApp) -> Bool {
        guard app.policy == .regular else { return false }
        guard let identifier = app.bundleIdentifier, !identifier.isEmpty else { return false }
        guard identifier != Workspace.finderIdentifier, !isOwnApplication(app) else { return false }
        return app.key != nil
    }

    private func makeEntries(from candidates: [RunningApp], readMemory: Bool) -> [Entry] {
        var keptMemory: [Key: UInt64] = [:]
        keptMemory.reserveCapacity(candidates.count)
        var entries: [Entry] = []
        entries.reserveCapacity(candidates.count)
        for app in candidates {
            guard let key = app.key, let identifier = app.bundleIdentifier else { continue }
            let bytes: UInt64?
            if readMemory {
                bytes = source.memoryBytes(for: app.pid)
            } else {
                bytes = knownMemory[key]
            }
            if let bytes { keptMemory[key] = bytes }
            entries.append(Entry(key: key, identifier: identifier, name: app.name, bytes: bytes))
        }
        knownMemory = keptMemory
        return entries
    }

    private func handle(_ event: SystemEvent) {
        switch event {
        case .launched, .woke:
            refresh(memory: false)
        case .activated(let app):
            // The notification names the application that became active; the
            // running list supplies everything else in the snapshot.
            apply(
                apps: source.runningApplications(),
                frontmost: app,
                memory: false,
                explicitFocus: true
            )
        case .terminated(let app):
            if let key = app.key {
                stopTrackingQuit(for: key)
                history.discard(key: key)
            }
            refresh(memory: false)
        }
    }
}

// MARK: - RunningApp from AppKit

extension RunningAppPolicy {
    init(_ policy: NSApplication.ActivationPolicy) {
        switch policy {
        case .regular: self = .regular
        case .accessory: self = .accessory
        case .prohibited: self = .prohibited
        @unknown default: self = .prohibited
        }
    }
}

extension RunningApp {
    init(_ application: NSRunningApplication) {
        self.init(
            pid: application.processIdentifier,
            launchDate: application.launchDate,
            bundleIdentifier: application.bundleIdentifier,
            name: application.localizedName ?? application.bundleIdentifier ?? "",
            policy: RunningAppPolicy(application.activationPolicy)
        )
    }
}

// MARK: - Real system source

/// Real system adapter: `NSWorkspace` snapshots and notifications, the normal
/// `NSRunningApplication.terminate()` request, and libproc resident memory.
@MainActor
public final class NSWorkspaceSource: WorkspaceSource {
    private let workspace: NSWorkspace
    private let center: NotificationCenter
    private var observation: NotificationObservation?

    public init(workspace: NSWorkspace = .shared) {
        self.workspace = workspace
        self.center = workspace.notificationCenter
    }

    public func runningApplications() -> [RunningApp] {
        workspace.runningApplications.map(RunningApp.init(_:))
    }

    public func frontmostApplication() -> RunningApp? {
        workspace.frontmostApplication.map(RunningApp.init(_:))
    }

    public func memoryBytes(for pid: Int32) -> UInt64? {
        MainProcessMemory.residentBytes(pid: pid)
    }

    /// Resolves the PID again and checks that it still belongs to the same
    /// instance (PID and launch date) before sending the normal quit request.
    public func terminate(_ app: RunningApp) -> Bool {
        guard let key = app.key,
              let current = NSRunningApplication(processIdentifier: app.pid),
              RunningApp(current).key == key,
              !current.isTerminated
        else { return false }
        return current.terminate()
    }

    public func startObserving(
        _ handler: @escaping @MainActor (SystemEvent) -> Void
    ) -> (any WorkspaceObservation)? {
        let token = NotificationObservation(center: center)

        token.add(name: NSWorkspace.didLaunchApplicationNotification) { note in
            guard let application = notificationApplication(note) else { return }
            let event = SystemEvent.launched(RunningApp(application))
            Task { @MainActor in handler(event) }
        }
        token.add(name: NSWorkspace.didActivateApplicationNotification) { note in
            guard let application = notificationApplication(note) else { return }
            let event = SystemEvent.activated(RunningApp(application))
            Task { @MainActor in handler(event) }
        }
        token.add(name: NSWorkspace.didTerminateApplicationNotification) { note in
            guard let application = notificationApplication(note) else { return }
            let event = SystemEvent.terminated(RunningApp(application))
            Task { @MainActor in handler(event) }
        }
        token.add(name: NSWorkspace.didWakeNotification) { _ in
            Task { @MainActor in handler(.woke) }
        }

        observation = token
        return token
    }
}

private func notificationApplication(_ notification: Notification) -> NSRunningApplication? {
    notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        ?? notification.object as? NSRunningApplication
}

/// Removes all observers when released.
private final class NotificationObservation: WorkspaceObservation {
    private let center: NotificationCenter
    private var tokens: [NSObjectProtocol] = []

    init(center: NotificationCenter) {
        self.center = center
    }

    func add(
        name: Notification.Name,
        using block: @escaping @Sendable (Notification) -> Void
    ) {
        tokens.append(center.addObserver(forName: name, object: nil, queue: .main, using: block))
    }

    deinit {
        for token in tokens {
            center.removeObserver(token)
        }
    }
}

// MARK: - Memory

/// Resident memory of the main process, read from the kernel on request.
enum MainProcessMemory {
    /// `proc_taskinfo.pti_resident_size` is the resident memory of the process's
    /// main task. It counts shared and compressed pages and ignores helper
    /// processes, so it is an estimate, not a promise of memory that would be
    /// freed by quitting. Anything the kernel does not report becomes nil.
    static func residentBytes(pid: Int32) -> UInt64? {
        guard pid > 0 else { return nil }
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        let result = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size)
        guard result == Int(size) else { return nil }
        return UInt64(info.pti_resident_size)
    }
}
