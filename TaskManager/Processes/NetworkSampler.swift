import Darwin
import Foundation

/// Per-process network throughput, read from `/usr/bin/nettop`, which needs no
/// admin rights and covers every process (including system ones).
///
/// A single nettop run takes a few seconds to start, too slow to call on every
/// refresh, so nettop runs continuously and streams one sample per second.
/// Two details matter:
/// - nettop only flushes its output promptly when writing to a terminal, so it
///   gets a pseudo-terminal instead of a pipe.
/// - nettop is not killed when its parent dies, so each run is limited to
///   `samplesPerRun` samples and then restarted. If the app crashes or is force
///   quit, the leftover nettop exits on its own within that many seconds.
final class NetworkSampler: @unchecked Sendable {
    struct Rate {
        let receivedPerSecond: Double
        let sentPerSecond: Double
        var total: Double { receivedPerSecond + sentPerSecond }
    }

    static let shared = NetworkSampler()

    private let samplesPerRun = 30
    private let queue = DispatchQueue(label: "TaskManager.NetworkSampler")

    // Guarded by `lock`: read from the main thread, written on `queue`.
    private let lock = NSLock()
    private var latestRates: [pid_t: Rate] = [:]
    private var latestUpdate: Date?
    private var isStopped = false
    private var process: Process?

    // Only touched on `queue`.
    private var pending = Data()
    private var currentSample: [pid_t: (received: UInt64, sent: UInt64)] = [:]
    private var previousSample: [pid_t: (received: UInt64, sent: UInt64)] = [:]
    private var previousSampleTime: Date?
    private var readSource: DispatchSourceRead?
    private var launchTime = Date.distantPast

    private init() {}

    func start() {
        lock.lock()
        let alreadyRunning = process != nil
        isStopped = false
        lock.unlock()
        guard !alreadyRunning else { return }
        queue.async { self.launch() }
    }

    /// Call when the app quits so nettop doesn't linger.
    func stop() {
        lock.lock()
        isStopped = true
        let running = process
        process = nil
        lock.unlock()
        running?.terminate()
    }

    /// Latest bytes-per-second by PID, or nil while no fresh data is
    /// available (nettop missing, failing or still starting).
    func snapshot() -> [pid_t: Rate]? {
        lock.lock()
        defer { lock.unlock() }
        guard let latestUpdate, Date().timeIntervalSince(latestUpdate) < 5 else { return nil }
        return latestRates
    }

    // MARK: Running nettop

    private func launch() {
        lock.lock()
        let stopped = isStopped
        lock.unlock()
        guard !stopped else { return }

        let master = posix_openpt(O_RDWR | O_NOCTTY)
        guard master >= 0 else { return }
        guard grantpt(master) == 0, unlockpt(master) == 0, let slaveName = ptsname(master) else {
            close(master)
            return
        }
        let slave = open(slaveName, O_RDWR | O_NOCTTY)
        guard slave >= 0 else {
            close(master)
            return
        }
        _ = fcntl(master, F_SETFL, fcntl(master, F_GETFL) | O_NONBLOCK)

        let nettop = Process()
        nettop.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
        nettop.arguments = ["-P", "-L", String(samplesPerRun), "-s", "1", "-x", "-J", "bytes_in,bytes_out"]
        let slaveHandle = FileHandle(fileDescriptor: slave, closeOnDealloc: true)
        nettop.standardOutput = slaveHandle
        nettop.standardError = FileHandle.nullDevice
        nettop.standardInput = FileHandle.nullDevice
        nettop.terminationHandler = { [weak self] _ in
            self?.queue.async { self?.didExit() }
        }

        // Read with read(2): FileHandle.availableData throws an Objective-C
        // exception on the EIO a pseudo-terminal returns once nettop exits.
        let source = DispatchSource.makeReadSource(fileDescriptor: master, queue: queue)
        source.setEventHandler { [weak self] in
            var chunk = [UInt8](repeating: 0, count: 16_384)
            let count = read(master, &chunk, chunk.count)
            if count > 0 {
                self?.consume(chunk[0..<count])
            } else if count == 0 || (errno != EAGAIN && errno != EINTR) {
                source.cancel()
            }
        }
        source.setCancelHandler {
            close(master)
        }

        do {
            try nettop.run()
        } catch {
            try? slaveHandle.close()
            close(master)
            return
        }
        try? slaveHandle.close() // nettop holds its own copy.

        lock.lock()
        process = nettop
        lock.unlock()
        launchTime = Date()
        pending.removeAll()
        currentSample.removeAll()
        readSource = source
        source.resume()
    }

    private func didExit() {
        readSource?.cancel()
        readSource = nil

        lock.lock()
        process = nil
        let stopped = isStopped
        lock.unlock()
        guard !stopped else { return }

        // A run that dies right away means nettop is failing: retry slowly.
        let delay: TimeInterval = Date().timeIntervalSince(launchTime) < 5 ? 30 : 0.2
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.launch()
        }
    }

    // MARK: Parsing

    /// nettop prints one block per sample: a header line ",bytes_in,bytes_out,"
    /// followed by one "name.pid,received,sent," line per process. Values are
    /// running totals, so rates come from the difference between samples.
    private func consume<Bytes: Sequence>(_ bytes: Bytes) where Bytes.Element == UInt8 {
        pending.append(contentsOf: bytes)
        while let newline = pending.firstIndex(of: 0x0A) {
            let line = String(decoding: pending[pending.startIndex..<newline], as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            pending.removeSubrange(pending.startIndex...newline)
            handle(line)
        }
    }

    private func handle(_ line: String) {
        if line.hasPrefix(",") {
            finishSample()
            return
        }
        let fields = line.split(separator: ",", omittingEmptySubsequences: false)
        guard fields.count >= 3,
              let dot = fields[0].lastIndex(of: "."),
              let pid = pid_t(fields[0][fields[0].index(after: dot)...]),
              let received = UInt64(fields[1]),
              let sent = UInt64(fields[2]) else { return }
        currentSample[pid] = (received, sent)
    }

    private func finishSample() {
        guard !currentSample.isEmpty else { return }
        let now = Date()
        if let previousSampleTime {
            let seconds = now.timeIntervalSince(previousSampleTime)
            if seconds > 0.2 {
                var rates: [pid_t: Rate] = [:]
                for (pid, totals) in currentSample {
                    guard let before = previousSample[pid] else { continue }
                    // Totals only grow; a drop means the counters were reset.
                    let received = totals.received >= before.received ? totals.received - before.received : 0
                    let sent = totals.sent >= before.sent ? totals.sent - before.sent : 0
                    rates[pid] = Rate(receivedPerSecond: Double(received) / seconds, sentPerSecond: Double(sent) / seconds)
                }
                lock.lock()
                latestRates = rates
                latestUpdate = now
                lock.unlock()
            }
        }
        previousSample = currentSample
        previousSampleTime = now
        currentSample.removeAll(keepingCapacity: true)
    }
}
