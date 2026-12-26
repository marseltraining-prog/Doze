import Foundation

/// The last really observed departure for each live application instance.
///
/// An instance is identified by bundle identifier, PID and launch date.
/// Only that identity and the departure time are written to `UserDefaults`;
/// application names, titles and idle time are deliberately not stored.
/// This type only records observations. `Tracker` neither reads this history
/// nor derives idle time from it.
public struct ActivityHistory {
    /// A real frontmost observation passed by `Workspace`.
    struct Focus: Equatable {
        /// `nil` means the frontmost app exists but has no reliable identity.
        let key: Key?
        /// An activation notification is a new focus even for the same key.
        let isExplicit: Bool
    }

    private struct Record: Codable, Equatable {
        let identifier: String
        let pid: Int32
        let launched: Date
        let departedAt: Date
    }

    private struct Identity: Hashable {
        let identifier: String
        let pid: Int32
        let launched: Date

        init(identifier: String, pid: Int32, launched: Date) {
            self.identifier = identifier
            self.pid = pid
            self.launched = launched
        }

        init(_ record: Record) {
            self.init(
                identifier: record.identifier,
                pid: record.pid,
                launched: record.launched
            )
        }

        init(identifier: String, key: Key) {
            self.init(identifier: identifier, pid: key.pid, launched: key.launched)
        }
    }

    /// One property-list value in the application's defaults. The version is
    /// in the key so a future representation can be introduced without
    /// misreading old data.
    static let storageKey = "activityHistory.departures.v1"

    private let defaults: UserDefaults?
    private var records: [Identity: Record]
    private var lastSavedRecords: [Identity: Record]
    private var liveIdentifiers: [Key: String] = [:]

    /// A store backed by the supplied defaults. Reading never writes.
    public init(defaults: UserDefaults = .standard) {
        self.init(persistentDefaults: defaults)
    }

    private init(persistentDefaults: UserDefaults?) {
        self.defaults = persistentDefaults
        let loaded = Self.load(from: persistentDefaults)
        self.records = loaded
        self.lastSavedRecords = loaded
    }

    /// A store with no persistence. It still remembers departures in memory
    /// for the lifetime of its Workspace.
    public static var disabled: ActivityHistory {
        ActivityHistory(persistentDefaults: nil)
    }

    /// Returns the last observed departure only for a live instance matching
    /// the full identity. Reading never writes or changes any state.
    func departure(for key: Key) -> Date? {
        guard let identifier = liveIdentifiers[key] else { return nil }
        return records[Identity(identifier: identifier, key: key)]?.departedAt
    }

    /// Applies one live snapshot and, when a new focus was observed, records
    /// the departure of the previously active live instance and clears the
    /// return mark of the newly focused one.
    ///
    /// `previousActive` is the app that was active in the model before this
    /// snapshot, while `previousFocus` is the last real frontmost identity
    /// remembered by Workspace (it may have been absent from the model).
    mutating func observe(
        entries: [Entry],
        previousFocus: Key?,
        previousActive: Key?,
        focus: Focus?,
        at now: Date
    ) {
        var live: [Key: String] = [:]
        live.reserveCapacity(entries.count)
        for entry in entries {
            live[entry.key] = entry.identifier
        }
        liveIdentifiers = live

        pruneInvalidRecords(live: live, at: now)

        if let focus, focus.isExplicit || focus.key != previousFocus {
            if let previousActive,
               previousActive != focus.key,
               let identifier = live[previousActive],
               let record = Self.makeRecord(
                   identifier: identifier,
                   key: previousActive,
                   departedAt: now
               ) {
                records[Identity(record)] = record
            }

            if let key = focus.key, let identifier = live[key] {
                records.removeValue(forKey: Identity(identifier: identifier, key: key))
            }
        }

        persistIfChanged()
    }

    /// A termination notification is authoritative even if a stale snapshot
    /// still lists the instance for a moment.
    mutating func discard(key: Key) {
        let matching = records.keys.filter {
            $0.pid == key.pid && $0.launched == key.launched
        }
        guard !matching.isEmpty else { return }
        for identity in matching {
            records.removeValue(forKey: identity)
        }
        persistIfChanged()
    }

    // MARK: - Validation and persistence

    private mutating func pruneInvalidRecords(live: [Key: String], at now: Date) {
        records = records.filter { identity, record in
            let key = Key(pid: identity.pid, launched: identity.launched)
            guard live[key] == identity.identifier else { return false }
            return Self.isValid(record, at: now)
        }
    }

    private static func makeRecord(
        identifier: String,
        key: Key,
        departedAt: Date
    ) -> Record? {
        let record = Record(
            identifier: identifier,
            pid: key.pid,
            launched: key.launched,
            departedAt: departedAt
        )
        guard isValid(record, at: departedAt) else { return nil }
        return record
    }

    /// A real departure cannot precede its instance's launch, nor lie in the
    /// future of the clock reading that is restoring it.
    private static func isValid(_ record: Record, at now: Date) -> Bool {
        guard !record.identifier.isEmpty, record.pid > 0 else { return false }
        let launched = record.launched.timeIntervalSinceReferenceDate
        let departed = record.departedAt.timeIntervalSinceReferenceDate
        let current = now.timeIntervalSinceReferenceDate
        guard launched.isFinite, departed.isFinite, current.isFinite else {
            return false
        }
        return departed >= launched && departed <= current
    }

    private static func load(from defaults: UserDefaults?) -> [Identity: Record] {
        guard let defaults,
              let data = defaults.object(forKey: storageKey) as? Data,
              let decoded = try? JSONDecoder().decode([Record].self, from: data)
        else { return [:] }

        var loaded: [Identity: Record] = [:]
        loaded.reserveCapacity(decoded.count)
        for record in decoded {
            let identity = Identity(record)
            if let existing = loaded[identity] {
                // Only a damaged store can contain duplicates. Keep the later
                // real-looking observation; time-window checks happen when a
                // live snapshot supplies the current clock.
                if record.departedAt > existing.departedAt {
                    loaded[identity] = record
                }
            } else {
                loaded[identity] = record
            }
        }
        return loaded
    }

    /// Writes only when the in-memory record set differs from the last set
    /// successfully written or loaded. A failed encode is non-fatal and leaves
    /// the old value untouched for a later real change to replace.
    private mutating func persistIfChanged() {
        guard let defaults, records != lastSavedRecords else { return }

        let ordered = records.values.sorted(by: Self.persistsBefore)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(ordered) else { return }

        defaults.set(data, forKey: Self.storageKey)
        lastSavedRecords = records
    }

    private static func persistsBefore(_ lhs: Record, _ rhs: Record) -> Bool {
        if lhs.identifier != rhs.identifier {
            return lhs.identifier < rhs.identifier
        }
        if lhs.pid != rhs.pid {
            return lhs.pid < rhs.pid
        }
        if lhs.launched != rhs.launched {
            return lhs.launched < rhs.launched
        }
        return lhs.departedAt < rhs.departedAt
    }
}
