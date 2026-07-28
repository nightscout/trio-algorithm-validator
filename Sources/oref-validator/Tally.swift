import Foundation

/// Run-wide counters. Written from several workers' reader queues at once.
final class Tally {
    private let lock = NSLock()
    private var ok = 0
    private var error = 0
    private var decodeError = 0
    private var byFunction: [String: Manifest.StatusCounts] = [:]
    private var byTimezone: [String: Manifest.StatusCounts] = [:]

    /// Set once, before any worker starts.
    var skipped = 0

    var processed: Int {
        lock.lock()
        defer { lock.unlock() }
        return ok + error + decodeError
    }

    /// `function` and `timezone` are reported by the worker rather than read
    /// off the path: they are properties of the record, and the input tree is
    /// free to be laid out however it likes.
    func record(function: String?, timezone: String, status: String) {
        lock.lock()
        defer { lock.unlock() }

        switch status {
        case OutputEnvelope.Status.ok.rawValue:
            ok += 1
        case OutputEnvelope.Status.decodeError.rawValue:
            decodeError += 1
        default:
            error += 1
        }

        if let function {
            var counts = byFunction[function] ?? Manifest.StatusCounts()
            Tally.increment(&counts, status: status)
            byFunction[function] = counts
        }
        var zoneCounts = byTimezone[timezone] ?? Manifest.StatusCounts()
        Tally.increment(&zoneCounts, status: status)
        byTimezone[timezone] = zoneCounts
    }

    func counts(total: Int) -> Manifest.Counts {
        lock.lock()
        defer { lock.unlock() }
        var counts = Manifest.Counts()
        counts.total = total
        counts.ok = ok
        counts.error = error
        counts.decodeError = decodeError
        counts.skipped = skipped
        counts.byFunction = byFunction
        counts.byTimezone = byTimezone
        return counts
    }

    private static func increment(_ counts: inout Manifest.StatusCounts, status: String) {
        switch status {
        case OutputEnvelope.Status.ok.rawValue:
            counts.ok += 1
        case OutputEnvelope.Status.decodeError.rawValue:
            counts.decodeError += 1
        default:
            counts.error += 1
        }
    }
}

/// Progress output. Everything goes to stderr so stdout stays usable.
final class Reporter {
    private let quiet: Bool
    private let verbose: Bool
    private let lock = NSLock()
    private var lastTick = Date.distantPast
    /// A progress tick is rewritten in place, so anything printed after one
    /// has to clear the line first or it lands on top of the leftovers.
    private var tickPending = false
    /// Redrawing in place only makes sense on a terminal; piped to a file or
    /// another process, the control codes would just be litter.
    private let isInteractive = isatty(STDERR_FILENO) == 1

    init(quiet: Bool, verbose: Bool) {
        self.quiet = quiet
        self.verbose = verbose
    }

    func log(_ message: String) {
        guard !quiet else { return }
        writeLine("\(message)\n")
    }

    func recorded(path: String, status: String, processed: Int) {
        guard !quiet else { return }

        if status != OutputEnvelope.Status.ok.rawValue {
            writeLine("  \(status): \(path)\n")
        } else if verbose {
            writeLine("  ok: \(path)\n")
        }

        tick("\(processed) processed")
    }

    /// A rate-limited status line, rewritten in place on a terminal.
    ///
    /// Callable from several threads: the routing pass reports through it too,
    /// and that one runs before any worker exists.
    func tick(_ message: @autoclosure () -> String) {
        guard !quiet else { return }

        // Off the terminal, tick far less often: these lines are permanent
        // there, and one per second over a 10-minute run is just noise.
        let interval: TimeInterval = isInteractive ? 1 : 30
        lock.lock()
        let now = Date()
        let due = now.timeIntervalSince(lastTick) >= interval
        if due {
            lastTick = now
            tickPending = isInteractive
        }
        lock.unlock()

        guard due else { return }
        write(isInteractive ? "  \(message())\r" : "  \(message())\n")
    }

    /// Clears any in-place progress tick before writing a durable line.
    private func writeLine(_ string: String) {
        lock.lock()
        let needsClear = tickPending
        tickPending = false
        lock.unlock()
        write(needsClear ? "\r\u{1B}[K" + string : string)
    }

    func finish(total: Int, tally: Tally) {
        guard !quiet else { return }
        let counts = tally.counts(total: total)
        writeLine("""
        \ndone: \(counts.ok) ok, \(counts.error) error, \
        \(counts.decodeError) decodeError, \(counts.skipped) skipped \
        (of \(total) to process)\n
        """)
    }

    private func write(_ string: String) {
        FileHandle.standardError.write(Data(string.utf8))
    }
}

/// Reads a worker's NDJSON progress stream.
///
/// The pipe is drained continuously rather than after the worker exits: a
/// worker producing 80k progress lines would otherwise block on a full pipe
/// buffer while the parent waited for it to finish.
final class OutputCollector {
    /// Constant for the whole worker, so it stays out of the NDJSON.
    private let timezone: String
    private let tally: Tally
    private let reporter: Reporter
    private let finished = DispatchSemaphore(value: 0)
    private var buffer = Data()

    private struct Progress: Decodable {
        let path: String
        let function: String?
        let status: String
    }

    init(timezone: String, tally: Tally, reporter: Reporter) {
        self.timezone = timezone
        self.tally = tally
        self.reporter = reporter
    }

    func attach(to pipe: Pipe) {
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            guard let self else { return }
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                self.finished.signal()
                return
            }
            self.consume(data)
        }
    }

    /// Blocks until the worker's stream has hit EOF and every line is counted.
    func finish() {
        finished.wait()
        if !buffer.isEmpty {
            handle(line: buffer)
            buffer.removeAll()
        }
    }

    /// Called only from the pipe's own serial reader queue.
    private func consume(_ data: Data) {
        buffer.append(data)
        let newline = Data("\n".utf8)
        while let range = buffer.firstRange(of: newline) {
            let line = buffer.subdata(in: buffer.startIndex ..< range.lowerBound)
            buffer.removeSubrange(buffer.startIndex ..< range.upperBound)
            handle(line: line)
        }
    }

    private func handle(line: Data) {
        guard !line.isEmpty, let progress = try? JSONDecoder().decode(Progress.self, from: line) else { return }
        tally.record(function: progress.function, timezone: timezone, status: progress.status)
        reporter.recorded(path: progress.path, status: progress.status, processed: tally.processed)
    }
}
