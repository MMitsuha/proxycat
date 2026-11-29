import Foundation
import Observation

/// Aggregates the extension's traffic stream into a per-day log that
/// survives across host launches and extension restarts.
///
/// Wiring: `ExtensionEnvironment` subscribes the running `CommandClient`
/// to this store via `record(snapshot:at:)` on every Status frame. The
/// store keeps the most recent extension cumulative totals it has seen
/// so the next sample yields a delta the way the dashboard's session
/// totals do — with a small wrinkle for counter resets (see
/// `DailyUsage.delta`).
///
/// Persistence is throttled rather than synchronous: traffic samples
/// arrive at 1 Hz while connected, but the user looks at the chart
/// once per session at most, and writing a tiny JSON 60 times a minute
/// is gratuitous battery + flash wear. We coalesce dirty in-memory
/// state and flush every `persistInterval` seconds (and on demand from
/// the resign-active hook).
@MainActor @Observable
public final class DailyUsageStore {
    public static let shared = DailyUsageStore()

    @ObservationIgnored private static let logger = ProxyCatLogger(subsystem: "io.proxycat.Library", category: "DailyUsageStore")

    /// Most-recent-last. Caps at `DailyUsage.maxRetainedDays` (30).
    public private(set) var entries: [DailyUsageEntry]

    @ObservationIgnored private var counterEpoch: String?
    @ObservationIgnored private var lastObservedUpTotal: Int64?
    @ObservationIgnored private var lastObservedDownTotal: Int64?

    /// Set by `record(...)` and cleared by `flush()`. Avoids round-tripping
    /// to disk when nothing changed since the last flush.
    @ObservationIgnored private var dirty: Bool = false

    /// How long we wait between disk writes when traffic is flowing.
    /// Picked to be long enough to amortize many 1 Hz samples but short
    /// enough that a crash mid-session doesn't lose visible data.
    @ObservationIgnored private let persistInterval: TimeInterval = 5

    @ObservationIgnored private var flushTask: Task<Void, Never>?
    /// Serial writer. Multiple overlapping flushes used to launch
    /// independent detached writes, so an older snapshot could finish
    /// last and overwrite newer totals (or a reset). A serial queue
    /// guarantees on-disk order matches enqueue order.
    @ObservationIgnored private let writeQueue = DispatchQueue(
        label: "io.proxycat.dailyUsage.write",
        qos: .utility
    )

    private let persistPath: String

    private convenience init() {
        self.init(loadingFrom: FilePath.dailyUsageFilePath)
    }

    init(loadingFrom path: String) {
        self.persistPath = path
        let stored = JSONFileStore.load(DailyUsageLog.self, at: path, default: .empty)
        self.entries = stored.entries
        self.counterEpoch = stored.counterEpoch
        self.lastObservedUpTotal = stored.lastObservedUpTotal
        self.lastObservedDownTotal = stored.lastObservedDownTotal
    }

    deinit {
        flushTask?.cancel()
    }

    /// Folds one extension status frame into the daily log.
    ///
    /// The first sample after launch (or after `reset()`) only seeds the
    /// baseline; no bytes are credited to any day. Subsequent samples
    /// add `(newTotal − lastTotal)` to today's entry, treating any
    /// reduction as an extension counter reset (see
    /// `DailyUsage.delta`).
    public func record(snapshot: TrafficSnapshot, at date: Date = Date(), calendar: Calendar = .current) {
        guard snapshot.upTotal >= 0, snapshot.downTotal >= 0 else { return }
        guard snapshot.counterEpoch != counterEpoch || snapshot.upTotal != lastObservedUpTotal || snapshot.downTotal != lastObservedDownTotal else {
            if dirty { scheduleFlush() }
            return
        }
        let restarted = counterEpoch != nil && snapshot.counterEpoch != nil && counterEpoch != snapshot.counterEpoch
        let (upDelta, downDelta) = DailyUsage.delta(
            previousUp: restarted ? 0 : lastObservedUpTotal,
            previousDown: restarted ? 0 : lastObservedDownTotal,
            nextUp: snapshot.upTotal,
            nextDown: snapshot.downTotal
        )

        counterEpoch = snapshot.counterEpoch
        lastObservedUpTotal = snapshot.upTotal
        lastObservedDownTotal = snapshot.downTotal

        if upDelta == 0, downDelta == 0 {
            // Even when no bytes were credited, the baseline may have
            // moved (e.g. first sample after launch); persist on the
            // next flush window so we don't reseed the same baseline
            // repeatedly across cold launches.
            dirty = true
            scheduleFlush()
            return
        }

        let day = DailyUsage.dayKey(for: date, calendar: calendar)
        entries = DailyUsage.merge(
            entries: entries,
            addingDayKey: day,
            up: upDelta,
            down: downDelta
        )
        dirty = true
        scheduleFlush()
    }

    /// Drops the on-disk + in-memory log and forgets the cumulative
    /// baseline so the next sample seeds a fresh one. Used by the
    /// "Reset statistics" action in the UI.
    public func reset() {
        entries = []
        counterEpoch = nil
        lastObservedUpTotal = nil
        lastObservedDownTotal = nil
        dirty = false
        flushTask?.cancel()
        flushTask = nil
        // Queue behind any in-flight write so an older snapshot cannot
        // land after the reset and resurrect the cleared totals.
        enqueuePersist(
            DailyUsageLog(entries: [], lastObservedUpTotal: nil, lastObservedDownTotal: nil)
        )
    }

    /// Force-flush any pending state to disk. Called from the host app
    /// on willResignActive so a backgrounded session keeps its last
    /// few seconds of traffic on the next launch.
    public func flushNow() {
        guard dirty else { return }
        flushTask?.cancel()
        flushTask = nil
        persist()
    }

    private func scheduleFlush() {
        guard flushTask == nil else { return }
        let delay = persistInterval
        flushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.flushTask = nil
            if self.dirty {
                self.persist()
            }
        }
    }

    private func persist() {
        let snapshot = DailyUsageLog(
            entries: entries,
            lastObservedUpTotal: lastObservedUpTotal,
            lastObservedDownTotal: lastObservedDownTotal,
            counterEpoch: counterEpoch
        )
        // Optimistically clear `dirty`; any record() arriving while the
        // write is queued will set it back to true and the next scheduled
        // flush will pick the new state up. On write failure we re-mark
        // dirty so the data isn't silently lost.
        dirty = false
        enqueuePersist(snapshot)
    }

    private func enqueuePersist(_ snapshot: DailyUsageLog) {
        writeQueue.async { [weak self, persistPath] in
            let ok = JSONFileStore.saveOrLog(
                snapshot,
                to: persistPath,
                category: "DailyUsageStore"
            )
            guard !ok else { return }
            Task { @MainActor in
                self?.markDirty()
            }
        }
    }

    private func markDirty() {
        dirty = true
    }
}
