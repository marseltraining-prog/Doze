import Foundation

/// The last observed idle start for each live application instance.
///
/// An instance is identified by bundle identifier, PID and launch date. Only
/// that identity, its idle start and whether the start is a real departure are
/// written to `UserDefaults`; application names, titles and idle time are
/// deliberately not stored.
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
        let idleSince: Date
        let isDeparture: Bool
    }

    /// The exact payload written by 0.2.0. Those records were created only for
    /// a real focus departure, so each one migrates as a real departure.
    private struct LegacyRecord: Codable {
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

    /// The current representation. Version 1 only stored real departures.
    static let storageKey = "activityHistory.idle.v2"
    static let legacyStorageKey = "activityHistory.departures.v1"

    private let defaults: UserDefaults?
    private var records: [Identity: Record]
    private var lastSavedRecords: [Identity: Record]
    private var needsMigrationPersist: Bool
    private var liveIdentifiers: [Key: String] = [:]

    /// A store backed by the supplied defaults. Reading never writes.
    public init(defaults: UserDefaults = .standard) {
        self.init(persistentDefaults: defaults)
    }

    private init(persistentDefaults: UserDefaults?) {
        self.defaults = persistentDefaults
        let loaded = Self.load(from: persistentDefaults)
        self.records = loaded.records
        self.lastSavedRecords = loaded.migrated ? [:] : loaded.records
        self.needsMigrationPersist = loaded.migrated
    }

    /// A store with no persistence. It still remembers observations in memory
    /// for the lifetime of its Workspace.
    public static var disabled: ActivityHistory {
        ActivityHistory(persistentDefaults: nil)
    }

    /// Returns the last really observed departure only for a live instance
    /// matching the full identity. A first idle observation is not a
    /// departure. Reading never writes or changes any state.
    func departure(for key: Key) -> Date? {
        guard let identifier = liveIdentifiers[key],
              let record = records[Identity(identifier: identifier, key: key)],
              record.isDeparture
        else { return nil }
        return record.idleSince
    }

    /// Applies one live snapshot, records a real departure when focus moves
    /// away from the active app, clears the focused/active app's old time, and
    /// remembers a first idle observation for every other live background app.
    ///
    /// Returns previously stored idle starts that still belong to background
    /// live instances. The caller uses them only for instances its model has
    /// not observed before; newly created first observations are not returned.
    ///
    /// `previousActive` is the app that was active in the model before this
    /// snapshot, while `previousFocus` is the last real frontmost identity
    /// remembered by Workspace (it may have been absent from the model).
    @discardableResult
    mutating func observe(
        entries: [Entry],
        previousFocus: Key?,
        previousActive: Key?,
        active: Key?,
        focus: Focus?,
        at now: Date
    ) -> [Key: Date] {
        var live: [Key: String] = [:]
        live.reserveCapacity(entries.count)
        for entry in entries {
            live[entry.key] = entry.identifier
        }
        liveIdentifiers = live

        pruneInvalidRecords(live: live, at: now)

        let existingStarts: [Key: Date] = records.reduce(into: [:]) { starts, item in
            let key = Key(pid: item.key.pid, launched: item.key.launched)
            starts[key] = item.value.idleSince
        }

        if let focus, focus.isExplicit || focus.key != previousFocus {
            if let previousActive,
               previousActive != focus.key,
               let identifier = live[previousActive],
               let record = Self.makeRecord(
                   identifier: identifier,
                   key: previousActive,
                   idleSince: now,
                   isDeparture: true,
                   at: now
               ) {
                records[Identity(record)] = record
            }

            if let key = focus.key, let identifier = live[key] {
                records.removeValue(forKey: Identity(identifier: identifier, key: key))
            }
        }

        // An active instance never inherits old idle time, even when its saved
        // record was migrated from a previous utility version.
        if let active, let identifier = live[active] {
            records.removeValue(forKey: Identity(identifier: identifier, key: active))
        }

        // Never-focused background apps need a start too. It is the first
        // observation time, never the process launch date.
        for entry in entries where entry.key != active {
            let identity = Identity(identifier: entry.identifier, key: entry.key)
            guard records[identity] == nil,
                  let record = Self.makeRecord(
                      identifier: entry.identifier,
                      key: entry.key,
                      idleSince: now,
                      isDeparture: false,
                      at: now
                  )
            else { continue }
            records[identity] = record
        }

        persistIfChanged()

        return existingStarts.filter { key, since in
            guard let identifier = live[key],
                  let record = records[Identity(identifier: identifier, key: key)]
            else { return false }
            return record.idleSince == since
        }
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
        idleSince: Date,
        isDeparture: Bool,
        at now: Date
    ) -> Record? {
        let record = Record(
            identifier: identifier,
            pid: key.pid,
            launched: key.launched,
            idleSince: idleSince,
            isDeparture: isDeparture
        )
        guard isValid(record, at: now) else { return nil }
        return record
    }

    /// An idle start cannot precede its instance's launch, nor lie in the
    /// future of the clock reading that is restoring it.
    private static func isValid(_ record: Record, at now: Date) -> Bool {
        guard !record.identifier.isEmpty, record.pid > 0 else { return false }
        let launched = record.launched.timeIntervalSinceReferenceDate
        let idle = record.idleSince.timeIntervalSinceReferenceDate
        let current = now.timeIntervalSinceReferenceDate
        guard launched.isFinite, idle.isFinite, current.isFinite else {
            return false
        }
        return idle >= launched && idle <= current
    }

    private static func load(
        from defaults: UserDefaults?
    ) -> (records: [Identity: Record], migrated: Bool) {
        guard let defaults else { return ([:], false) }

        if let stored = defaults.object(forKey: storageKey) {
            guard let data = stored as? Data else { return ([:], false) }
            if let current = try? JSONDecoder().decode([Record].self, from: data) {
                return (deduplicated(current), false)
            }
            // This also accepts a version-1 array seeded under `storageKey` by
            // callers that only know the single storage constant.
            if let legacy = try? JSONDecoder().decode([LegacyRecord].self, from: data) {
                return (deduplicated(legacy.map(migrate)), true)
            }
            return ([:], false)
        }

        guard let stored = defaults.object(forKey: legacyStorageKey),
              let data = stored as? Data,
              let legacy = try? JSONDecoder().decode([LegacyRecord].self, from: data)
        else { return ([:], false) }
        return (deduplicated(legacy.map(migrate)), true)
    }

    private static func migrate(_ legacy: LegacyRecord) -> Record {
        // In 0.2.0 a record existed only after a real departure. Its departure
        // date is therefore the idle start, and it remains a real departure.
        Record(
            identifier: legacy.identifier,
            pid: legacy.pid,
            launched: legacy.launched,
            idleSince: legacy.departedAt,
            isDeparture: true
        )
    }

    private static func deduplicated(_ decoded: [Record]) -> [Identity: Record] {
        var loaded: [Identity: Record] = [:]
        loaded.reserveCapacity(decoded.count)
        for record in decoded {
            let identity = Identity(record)
            if let existing = loaded[identity] {
                // Only a damaged store can contain duplicates. Prefer the later
                // idle observation, and a real departure over a first sighting
                // observed at the same instant.
                let later = record.idleSince > existing.idleSince
                let sameTimeRealDeparture =
                    record.idleSince == existing.idleSince
                    && record.isDeparture && !existing.isDeparture
                if later || sameTimeRealDeparture {
                    loaded[identity] = record
                }
            } else {
                loaded[identity] = record
            }
        }
        return loaded
    }

    /// Writes only when the in-memory record set differs from the last set
    /// successfully written or loaded, or a legacy payload still needs its
    /// version-2 replacement. A failed encode is non-fatal and leaves the old
    /// value untouched for a later real change to replace.
    private mutating func persistIfChanged() {
        guard let defaults,
              records != lastSavedRecords || needsMigrationPersist
        else { return }

        let ordered = records.values.sorted(by: Self.persistsBefore)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(ordered) else { return }

        defaults.set(data, forKey: Self.storageKey)
        defaults.removeObject(forKey: Self.legacyStorageKey)
        lastSavedRecords = records
        needsMigrationPersist = false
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
        if lhs.idleSince != rhs.idleSince {
            return lhs.idleSince < rhs.idleSince
        }
        return !lhs.isDeparture && rhs.isDeparture
    }
}
