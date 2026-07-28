import Foundation

/// The half of the tool that actually runs the algorithm.
///
/// It exists as a separate process because `TZ` only takes effect at process
/// start (see `TimeZoneGuard`), so each timezone in the corpus needs its own
/// processes. Workers are single-threaded; parallelism comes from the parent
/// running several of them.
enum WorkerCommand {
    /// One line of NDJSON per record, read by the parent.
    struct Progress: Encodable {
        let path: String
        let status: String
        let ms: Double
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
        let relativePaths = listContents.split(separator: "\n").map(String.init)

        let decoder = Coding.makeDecoder()
        let encoder = Coding.makeEncoder()
        let progressEncoder = JSONEncoder()
        let standardOutput = FileHandle.standardOutput
        var sawFailure = false

        for relativePath in relativePaths {
            let clock = MonotonicClock()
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
                    expectedFunction: functionFromPath(relativePath),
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

    /// The function implied by the input directory, used to catch a record
    /// that has been filed under the wrong type.
    private static func functionFromPath(_ relativePath: String) -> OrefFunction? {
        guard let first = relativePath.split(separator: "/").first else { return nil }
        return OrefFunction(inputDirectoryName: String(first))
    }
}
