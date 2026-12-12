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

    // Only touched on `queue`.
    private var timer: DispatchSourceTimer?
    private var runs: [UUID: Process] = [:]
    private var previousTotals: [pid_t: (received: UInt64, sent: UInt64)] = [:]
    private var previousLaunch: Date?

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

        let nettop = Process()
        nettop.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
        nettop.arguments = ["-P", "-L", "1", "-x", "-J", "bytes_in,bytes_out"]
        let output = Pipe()
        nettop.standardOutput = output
        nettop.standardError = FileHandle.nullDevice
        nettop.standardInput = FileHandle.nullDevice

        do {
            try nettop.run()
        } catch {
            return
        }
        let id = UUID()
        let launched = Date()
        runs[id] = nettop

        // Read on another thread so a large output can never fill the pipe and
        // block nettop; EOF arrives when nettop exits.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let data = output.fileHandleForReading.readDataToEndOfFile()
            nettop.waitUntilExit()
            let succeeded = nettop.terminationReason == .exit && nettop.terminationStatus == 0
            self?.queue.async {
                guard let self else { return }
                self.runs[id] = nil
                if succeeded {
                    self.record(Self.parse(data), launchedAt: launched)
                }
            }
        }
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
