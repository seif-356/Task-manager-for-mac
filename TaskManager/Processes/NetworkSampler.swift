import Foundation

/// Per-process network throughput, read from `/usr/bin/nettop`, which needs no
/// admin rights and covers every process (including system ones).
///
/// Measured on macOS 27: a one-shot `nettop -L 1` takes about 5 seconds but
/// only ~0.02 s of CPU, while nettop's continuous mode burns more than a full
/// core. So instead of one long-running nettop, a one-shot run is started every
/// `launchInterval` seconds (two overlap at any time). nettop reports running
/// totals, so each finished run gives a fresh snapshot and rates come from the
/// difference between consecutive snapshots. Every run ends on its own, so
/// nothing is left behind if the app crashes.
final class NetworkSampler: @unchecked Sendable {
    struct Rate {
        let receivedPerSecond: Double
        let sentPerSecond: Double
        var total: Double { receivedPerSecond + sentPerSecond }
    }

    static let shared = NetworkSampler()

    private let launchInterval: TimeInterval = 2.5
    private let maxConcurrentRuns = 2
    private let queue = DispatchQueue(label: "TaskManager.NetworkSampler")

    // Guarded by `lock`: read from the main thread, written on `queue`.
    private let lock = NSLock()
    private var latestRates: [pid_t: Rate] = [:]
    private var latestUpdate: Date?
    private var failing = false

    // Only touched on `queue`.
    private var timer: DispatchSourceTimer?
    private var runs: [UUID: Process] = [:]
    private var previousTotals: [pid_t: (received: UInt64, sent: UInt64)] = [:]
    private var previousLaunch: Date?
    private var consecutiveFailures = 0
    private var lastAttempt = Date.distantPast

    /// A run normally takes ~5 s; a hung one is killed after this.
    private let runTimeLimit: TimeInterval = 20
    /// After repeated failures, retry this rarely instead of every few seconds.
    private let failureRetryInterval: TimeInterval = 30

    private init() {}

    func start() {
        queue.async {
            guard self.timer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now(), repeating: self.launchInterval)
            timer.setEventHandler { self.launchRun() } // `shared` lives for the whole app.
            self.timer = timer
            timer.resume()
        }
    }

    /// Call when the app quits so no nettop is left running.
    func stop() {
        queue.sync {
            timer?.cancel()
            timer = nil
            for run in runs.values where run.isRunning {
                run.terminate()
            }
            runs.removeAll()
        }
    }

    /// True when nettop keeps failing (missing, hanging or printing nothing).
    var isFailing: Bool {
        lock.lock()
        defer { lock.unlock() }
        return failing
    }

    /// Latest bytes-per-second by PID, or nil while no fresh data is
    /// available (nettop missing, failing, or the first two runs not done yet).
    func snapshot() -> [pid_t: Rate]? {
        lock.lock()
        defer { lock.unlock() }
        guard let latestUpdate, Date().timeIntervalSince(latestUpdate) < 4 * launchInterval else { return nil }
        return latestRates
    }

    // MARK: Runs

    private func launchRun() {
        guard runs.count < maxConcurrentRuns else { return }
        if consecutiveFailures >= 3, Date().timeIntervalSince(lastAttempt) < failureRetryInterval { return }
        lastAttempt = Date()

        let nettop = Process()
        nettop.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
        nettop.arguments = ["-P", "-L", "1", "-x", "-J", "bytes_in,bytes_out"]
        let output = Pipe()
        nettop.standardOutput = output
        nettop.standardError = FileHandle.nullDevice
        nettop.standardInput = FileHandle.nullDevice

        // A run is done when nettop has exited AND its output is fully read.
        // (Not waitUntilExit(): on macOS 27 it was seen blocking forever after
        // nettop had already exited, which left both slots taken and stopped
        // all network updates.)
        let finished = DispatchGroup()
        let collected = OutputBox()
        finished.enter()
        nettop.terminationHandler = { _ in finished.leave() }

        do {
            try nettop.run()
        } catch {
            noteResult(succeeded: false)
            return
        }
        let id = UUID()
        let launched = Date()
        runs[id] = nettop

        // Read on another thread so a large output can never fill the pipe and
        // block nettop; EOF arrives when nettop exits.
        finished.enter()
        DispatchQueue.global(qos: .utility).async {
            collected.data = output.fileHandleForReading.readDataToEndOfFile()
            finished.leave()
        }

        finished.notify(queue: queue) { [weak self] in
            // Gone already if stop() or the time limit below freed the slot.
            guard let self, self.runs.removeValue(forKey: id) != nil else { return }
            let succeeded = nettop.terminationReason == .exit && nettop.terminationStatus == 0
            let totals = succeeded ? Self.parse(collected.data) : [:]
            self.noteResult(succeeded: !totals.isEmpty)
            if !totals.isEmpty {
                self.record(totals, launchedAt: launched)
            }
        }

        // Whatever happens to this run, free its slot after the time limit so
        // the sampler can never stall for good.
        queue.asyncAfter(deadline: .now() + runTimeLimit) { [weak self] in
            guard let self, let run = self.runs.removeValue(forKey: id) else { return }
            if run.isRunning {
                run.terminate()
                kill(run.processIdentifier, SIGKILL)
            }
            self.noteResult(succeeded: false)
        }
    }

    private func noteResult(succeeded: Bool) {
        consecutiveFailures = succeeded ? 0 : consecutiveFailures + 1
        lock.lock()
        failing = consecutiveFailures >= 3
        lock.unlock()
    }

    /// Turns a new snapshot of running totals into rates against the previous one.
    private func record(_ totals: [pid_t: (received: UInt64, sent: UInt64)], launchedAt launched: Date) {
        guard !totals.isEmpty else { return }
        // Runs overlap; ignore one that finishes after a newer run's result.
        if let previousLaunch, launched <= previousLaunch { return }
        defer {
            previousTotals = totals
            previousLaunch = launched
        }
        guard let previousLaunch else { return }

        // Every run takes the same time, so the gap between launches is the
        // gap between the moments they measured.
        let seconds = launched.timeIntervalSince(previousLaunch)
        guard seconds > 0.5 else { return }

        var rates: [pid_t: Rate] = [:]
        for (pid, now) in totals {
            guard let before = previousTotals[pid] else { continue }
            // Totals only grow; a drop means the counters were reset.
            let received = now.received >= before.received ? now.received - before.received : 0
            let sent = now.sent >= before.sent ? now.sent - before.sent : 0
            rates[pid] = Rate(receivedPerSecond: Double(received) / seconds, sentPerSecond: Double(sent) / seconds)
        }
        lock.lock()
        latestRates = rates
        latestUpdate = Date()
        lock.unlock()
    }

    /// nettop's CSV: a header ",bytes_in,bytes_out," then one
    /// "name.pid,received,sent," line per process (names may contain dots).
    static func parse(_ data: Data) -> [pid_t: (received: UInt64, sent: UInt64)] {
        var totals: [pid_t: (received: UInt64, sent: UInt64)] = [:]
        for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: ",", omittingEmptySubsequences: false)
            guard fields.count >= 3,
                  let dot = fields[0].lastIndex(of: "."),
                  let pid = pid_t(fields[0][fields[0].index(after: dot)...]),
                  let received = UInt64(fields[1].trimmingCharacters(in: .whitespaces)),
                  let sent = UInt64(fields[2].trimmingCharacters(in: .whitespaces)) else { continue }
            totals[pid] = (received, sent)
        }
        return totals
    }
}

/// Hands a run's output from the reading thread to the completion handler
/// (the DispatchGroup orders the write before the read).
private final class OutputBox: @unchecked Sendable {
    var data = Data()
}
