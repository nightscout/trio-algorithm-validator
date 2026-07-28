import Foundation

/// The half of the tool that actually runs the algorithm.
///
/// It exists as a separate process because `TZ` only takes effect at process
/// start (see `TimeZoneGuard`), so each timezone in the corpus needs its own
/// processes. Workers are single-threaded; parallelism comes from the parent
/// running several of them.
enum WorkerCommand {
    /// One line of NDJSON per record, read by the parent.
    ///
    /// `function` is in here because the parent can no longer read it off the
    /// path: it is a property of the record, and the worker is the one holding
    /// the record.
    struct Progress: Encodable {
        let path: String
        let function: String?
        let status: String
        let ms: Double
    }

    /// One line of a file list: the path to process and the function the
    /// parent routed it as.
    private struct Entry {
        let function: OrefFunction
        let relativePath: String
    }

    static func run(options: WorkerOptions) throws -> Int32 {
        guard let timezone = options.timezone else {
            throw ValidatorError.usage("run-worker requires --timezone")
        }
        guard let fileList = options.fileList else {
            throw ValidatorError.usage("run-worker requires --file-list")
        }
        guard let inputRoot = options.inputRoot else {
            throw ValidatorError.usage("run-worker requires --input")
        }
        guard let outputRoot = options.outputRoot else {
            throw ValidatorError.usage("run-worker requires --output")
        }

        try TimeZoneGuard.verify(expected: timezone)

        let listContents: String
        do {
            listContents = try String(contentsOf: fileList, encoding: .utf8)
        } catch {
            throw ValidatorError.io("could not read file list \(fileList.path): \(error.localizedDescription)")
        }
        let entries = try listContents.split(separator: "\n").map(parse(line:))

        let decoder = Coding.makeDecoder()
        let encoder = Coding.makeEncoder()
        let progressEncoder = JSONEncoder()
        let standardOutput = FileHandle.standardOutput
        var sawFailure = false

        for entry in entries {
            let clock = MonotonicClock()
            let relativePath = entry.relativePath
            let inputURL = inputRoot.appendingPathComponent(relativePath)
            let outputURL = outputRoot.appendingPathComponent(relativePath)

            let data: Data
            do {
                data = try Data(contentsOf: inputURL)
            } catch {
                throw ValidatorError.io("could not read \(inputURL.path): \(error.localizedDescription)")
            }

            let envelope = try RecordProcessor.process(
                data: data,
                relativePath: relativePath,
                options: RecordProcessor.Options(
                    timezone: timezone,
                    expectedFunction: entry.function,
                    enforceTimezoneMatch: true,
                    stripNondeterministic: options.stripNondeterministic
                ),
                decoder: decoder,
                clock: clock
            )

            do {
                let encoded = try encoder.encode(envelope)
                try encoded.write(to: outputURL)
            } catch {
                throw ValidatorError.io("could not write \(outputURL.path): \(error.localizedDescription)")
            }

            if envelope.status != .ok {
                sawFailure = true
            }

            let progress = Progress(
                path: relativePath,
                function: envelope.function?.rawValue,
                status: envelope.status.rawValue,
                ms: clock.elapsed() * 1000
            )
            if let line = try? progressEncoder.encode(progress) {
                standardOutput.write(line + Data("\n".utf8))
            }

            if sawFailure, options.failFast {
                return ExitCode.fileFailures
            }
        }

        return sawFailure ? ExitCode.fileFailures : ExitCode.success
    }

    /// Parses `<function>\t<relative path>`.
    ///
    /// A malformed line means the parent and the worker disagree about the
    /// format, which is a bug rather than a bad record, so it aborts.
    private static func parse(line: Substring) throws -> Entry {
        guard let tab = line.firstIndex(of: "\t") else {
            throw ValidatorError.usage("malformed file list line: '\(line)'")
        }
        let name = String(line[line.startIndex ..< tab])
        guard let function = OrefFunction(rawValue: name) else {
            throw ValidatorError.usage("file list names an unknown function '\(name)'")
        }
        return Entry(function: function, relativePath: String(line[line.index(after: tab)...]))
    }
}
