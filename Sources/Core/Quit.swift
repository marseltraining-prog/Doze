import Foundation

/// What the last explicit quit attempt achieved, as far as it is known.
///
/// A sent request is not a finished quit: accepted requests stay in `waiting`
/// until macOS reports that the application terminated. `failed` holds
/// applications the system refused or that did not finish within the timeout;
/// they are still open.
public struct QuitStatus: Equatable {
    public var waiting: Set<Key>
    public var failed: Set<Key>

    public init(waiting: Set<Key> = [], failed: Set<Key> = []) {
        self.waiting = waiting
        self.failed = failed
    }

    /// Nothing is outstanding and nothing failed.
    public var isIdle: Bool { waiting.isEmpty && failed.isEmpty }
    /// At least one accepted request is still waiting for termination.
    public var isWaiting: Bool { !waiting.isEmpty }
    /// At least one application stayed open after a request.
    public var hasFailures: Bool { !failed.isEmpty }
}

@MainActor
extension Workspace {
    /// A derived view of `pending` and `failed` for convenience.
    public var quitStatus: QuitStatus {
        QuitStatus(waiting: pending, failed: failed)
    }

    /// Sends a normal quit request to every checked application and nothing else.
    ///
    /// Before each `terminate()` the running applications are read again and
    /// the choice is checked once more: an application that became active,
    /// was excluded, disappeared, or was replaced by a new instance with the
    /// same PID is skipped. A request accepted by the system is not repeated
    /// while it is pending; after a refusal or the timeout it is retried only
    /// by a new explicit call.
    public func quitSelected() {
        failed.removeAll()

        // The selection belongs to the latest snapshot: an app the user
        // returned to, or a relaunched one, must not receive a request.
        refresh(memory: false)

        let orderedKeys = tracker.rows(at: clock(), sort: .idle)
            .map(\.entry.key)
            .filter { tracker.selected.contains($0) }

        for key in orderedKeys {
            if pending.contains(key) { continue }

            // Re-read the system immediately before every request.
            refresh(memory: false)
            guard tracker.selected.contains(key),
                  let row = tracker.rows(at: clock()).first(where: { $0.entry.key == key }),
                  row.isSelectable,
                  let app = runningCandidates.first(where: { $0.key == key })
            else { continue }

            if source.terminate(app) {
                failed.remove(key)
                pending.insert(key)
                pendingSince[key] = clock()
                scheduleExpiry(for: key)
            } else {
                failed.insert(key)
            }
        }
    }

    /// Keeps the quit bookkeeping in line with a fresh snapshot: requests for
    /// applications that are no longer running are dropped, and requests that
    /// outlived the timeout move from `pending` to `failed`.
    func reconcileQuitState(runningKeys: Set<Key>) {
        let gone = pending.subtracting(runningKeys)
        for key in gone {
            cancelExpiry(for: key)
            pendingSince[key] = nil
        }
        pending.subtract(gone)
        failed.formIntersection(runningKeys)
        promoteExpiredPending(at: clock())
    }

    /// The application terminated: its request is no longer waiting or failed.
    func stopTrackingQuit(for key: Key) {
        cancelExpiry(for: key)
        pending.remove(key)
        pendingSince[key] = nil
        failed.remove(key)
    }

    /// Schedules the timeout of an accepted request. The task keeps no strong
    /// reference to the workspace.
    func scheduleExpiry(for key: Key) {
        cancelExpiry(for: key)
        let nanoseconds = UInt64(max(0, quitTimeout) * 1_000_000_000)
        expiryTasks[key] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard !Task.isCancelled else { return }
            self?.expire(key)
        }
    }

    func cancelExpiry(for key: Key) {
        expiryTasks[key]?.cancel()
        expiryTasks[key] = nil
    }

    /// The timeout of one accepted request elapsed without its termination.
    func expire(_ key: Key) {
        expiryTasks[key] = nil
        guard pending.remove(key) != nil else { return }
        pendingSince[key] = nil
        failed.insert(key)
    }

    /// Moves accepted requests older than the timeout to `failed`.
    func promoteExpiredPending(at date: Date) {
        let expired = pending.filter { key in
            guard let since = pendingSince[key] else { return false }
            return date.timeIntervalSince(since) >= quitTimeout
        }
        for key in expired {
            cancelExpiry(for: key)
            pending.remove(key)
            pendingSince[key] = nil
            failed.insert(key)
        }
    }
}
