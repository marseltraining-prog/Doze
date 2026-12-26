import Foundation

/// The identity of one running application instance.
///
/// The launch date is part of the identity so that a reused process number
/// cannot inherit the state of a previous instance.
public struct Key: Hashable {
    public let pid: Int32
    public let launched: Date

    public init(pid: Int32, launched: Date) {
        self.pid = pid
        self.launched = launched
    }
}

/// A snapshot of a running application as seen by the system adapter.
public struct Entry: Equatable {
    public let key: Key
    public let identifier: String
    public let name: String
    public let bytes: UInt64?

    public init(key: Key, identifier: String, name: String, bytes: UInt64?) {
        self.key = key
        self.identifier = identifier
        self.name = name
        self.bytes = bytes
    }
}

/// One menu row: the observed application together with its idle estimate.
///
/// `minutes` is always the confirmed idle time of the current observation
/// session. `estimatedMinutes`, when present, is the full idle interval from a
/// persisted start and may include a gap while the utility was not running.
public struct Row: Equatable {
    public let entry: Entry
    public let minutes: Int
    public let isLowerBound: Bool
    public let isSelectable: Bool
    public let estimatedMinutes: Int?

    public init(
        entry: Entry,
        minutes: Int,
        isLowerBound: Bool,
        isSelectable: Bool,
        estimatedMinutes: Int? = nil
    ) {
        self.entry = entry
        self.minutes = minutes
        self.isLowerBound = isLowerBound
        self.isSelectable = isSelectable
        self.estimatedMinutes = estimatedMinutes
    }
}

public enum RowSort {
    case idle
    case memory
}

/// In-memory idle-time model.
///
/// Time is derived only from the `Date` values passed to `update` and `rows`;
/// no clock is read here. Reading rows never changes the state.
public struct Tracker {
    private enum Activity {
        case active
        case idle(since: Date, isLowerBound: Bool)
    }

    private struct Observed {
        var entry: Entry
        var activity: Activity
        var estimatedSince: Date?
    }

    private var observed: [Key: Observed] = [:]
    private var lastUpdate: Date?

    /// Checked rows, kept in sync with the current snapshot and exceptions.
    public private(set) var selected: Set<Key> = []

    /// Application identifiers that are never selectable. Changing this set
    /// immediately removes any newly excluded application from the selection.
    public var excludedIdentifiers: Set<String> {
        didSet { pruneSelection() }
    }

    public init(excludedIdentifiers: Set<String> = []) {
        self.excludedIdentifiers = excludedIdentifiers
    }

    /// Replaces the snapshot of running applications.
    ///
    /// `active` is the application the user is in now. A first-seen application
    /// that is not active gets a lower-bound timer starting at `now`, never at
    /// its launch date: we did not observe how long it had been idle before.
    ///
    /// `restoredIdleStarts` is used only for an instance this Tracker has not
    /// observed before. It lets a restarted Workspace show a restored estimate
    /// without changing the confirmed `minutes` of the current session.
    public mutating func update(
        _ apps: [Entry],
        active: Key?,
        now: Date,
        restoredIdleStarts: [Key: Date] = [:]
    ) {
        let previous = observed
        var next: [Key: Observed] = [:]
        next.reserveCapacity(apps.count)

        for entry in apps {
            let activity: Activity
            let estimatedSince: Date?
            if entry.key == active {
                activity = .active
                estimatedSince = nil
            } else if let old = previous[entry.key] {
                switch old.activity {
                case .idle(let since, let isLowerBound):
                    activity = .idle(since: since, isLowerBound: isLowerBound)
                    estimatedSince = old.estimatedSince
                case .active:
                    // The user left this application between two observations.
                    activity = .idle(since: now, isLowerBound: false)
                    estimatedSince = nil
                }
            } else {
                activity = .idle(since: now, isLowerBound: true)
                if let since = restoredIdleStarts[entry.key],
                   Self.isValidRestoredStart(since, launched: entry.key.launched, now: now) {
                    estimatedSince = since
                } else {
                    estimatedSince = nil
                }
            }
            next[entry.key] = Observed(
                entry: entry,
                activity: activity,
                estimatedSince: estimatedSince
            )
        }

        // Missing instances are gone; a later instance with the same PID has
        // a different Key because its launch date differs.
        observed = next
        lastUpdate = now
        pruneSelection()
    }

    /// A snapshot at `date`. `date` only affects the computed minutes; it does
    /// not alter the model, so opening the menu cannot reset a timer.
    public func rows(at date: Date, sort: RowSort = .idle) -> [Row] {
        let rows: [Row] = observed.map { _, item in
            let minutes: Int
            let isLowerBound: Bool
            let estimatedMinutes: Int?
            switch item.activity {
            case .active:
                minutes = 0
                isLowerBound = false
                estimatedMinutes = nil
            case .idle(let since, let lowerBound):
                minutes = Self.elapsedMinutes(from: since, to: date)
                isLowerBound = lowerBound
                estimatedMinutes = item.estimatedSince.map {
                    Self.elapsedMinutes(from: $0, to: date)
                }
            }
            return Row(
                entry: item.entry,
                minutes: minutes,
                isLowerBound: isLowerBound,
                isSelectable: isSelectable(item),
                estimatedMinutes: estimatedMinutes
            )
        }

        return rows.sorted { lhs, rhs in
            switch sort {
            case .idle:
                return Self.idleComesBefore(lhs, rhs)
            case .memory:
                return Self.memoryComesBefore(lhs, rhs)
            }
        }
    }

    /// Replaces the selection with every selectable application that has
    /// reached `minMinutes` at the last observation. The default is one hour.
    public mutating func select(minMinutes: Int = 60) {
        guard let now = lastUpdate else {
            selected.removeAll()
            return
        }
        var keys = Set<Key>()
        for (key, item) in observed where isSelectable(item) {
            guard case .idle(let since, _) = item.activity else { continue }
            if Self.elapsedMinutes(from: since, to: now) >= minMinutes {
                keys.insert(key)
            }
        }
        selected = keys
    }

    public mutating func selectAll() {
        selected = Set(
            observed.compactMap { key, item in
                isSelectable(item) ? key : nil
            }
        )
    }

    public mutating func clearSelection() {
        selected.removeAll()
    }

    /// Toggles a selectable row; active, excluded, and unknown keys are ignored.
    public mutating func toggleSelection(for key: Key) {
        guard let item = observed[key], isSelectable(item) else { return }
        if selected.contains(key) {
            selected.remove(key)
        } else {
            selected.insert(key)
        }
    }

    public mutating func exclude(identifier: String) {
        excludedIdentifiers.insert(identifier)
    }

    public mutating func include(identifier: String) {
        excludedIdentifiers.remove(identifier)
    }

    private func isSelectable(_ item: Observed) -> Bool {
        guard case .idle = item.activity else { return false }
        return !excludedIdentifiers.contains(item.entry.identifier)
    }

    private mutating func pruneSelection() {
        selected = Set(
            selected.filter { key in
                guard let item = observed[key] else { return false }
                return isSelectable(item)
            }
        )
    }

    private static func elapsedMinutes(from start: Date, to end: Date) -> Int {
        let seconds = end.timeIntervalSince(start)
        return seconds > 0 ? Int(seconds / 60) : 0
    }

    private static func isValidRestoredStart(
        _ start: Date,
        launched: Date,
        now: Date
    ) -> Bool {
        let saved = start.timeIntervalSinceReferenceDate
        let launch = launched.timeIntervalSinceReferenceDate
        let current = now.timeIntervalSinceReferenceDate
        guard saved.isFinite, launch.isFinite, current.isFinite else { return false }
        return saved >= launch && saved <= current
    }

    private static func idleComesBefore(_ lhs: Row, _ rhs: Row) -> Bool {
        let left = lhs.estimatedMinutes ?? lhs.minutes
        let right = rhs.estimatedMinutes ?? rhs.minutes
        if left != right {
            return left > right
        }
        return tieComesBefore(lhs, rhs)
    }

    private static func memoryComesBefore(_ lhs: Row, _ rhs: Row) -> Bool {
        switch (lhs.entry.bytes, rhs.entry.bytes) {
        case let (left?, right?):
            if left != right {
                return left > right
            }
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        case (nil, nil):
            break
        }
        // Known zero is kept (and sorted) like any other known value; unknown
        // values share the last group. Equal memory falls back to idle time.
        return idleComesBefore(lhs, rhs)
    }

    private static func tieComesBefore(_ lhs: Row, _ rhs: Row) -> Bool {
        if lhs.entry.name != rhs.entry.name {
            return lhs.entry.name < rhs.entry.name
        }
        if lhs.entry.identifier != rhs.entry.identifier {
            return lhs.entry.identifier < rhs.entry.identifier
        }
        if lhs.entry.key.pid != rhs.entry.key.pid {
            return lhs.entry.key.pid < rhs.entry.key.pid
        }
        return lhs.entry.key.launched < rhs.entry.key.launched
    }
}
