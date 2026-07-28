import Foundation

/// The parent process.
///
/// It never runs the algorithm itself. `TZ` has to be set before a process
/// starts for `TimeZone.current` to move, so the parent is a supervisor over
/// copies of its own binary: one group of workers per timezone, each spawned
/// with `TZ` set to that zone.
///
/// Zones are processed one at a time and each zone is fully parallel, so
/// utilization stays high even though `America/Los_Angeles` holds about half
/// the corpus.
enum RunCommand {
    /// Below this many files a zone does not need the full job count.
    private static let filesPerWorkerFloor = 64

    static func run(options: RunOptions) throws -> Int32 {
        let startedAt = Date()
        let clock = MonotonicClock()
        let outputRoot = try options.resolvedOutputRoot()
        let reporter = Reporter(quiet: options.quiet, verbose: options.verbose)

        let discovered = try Corpus.discover(
            root: options.inputRoot,
            functions: options.functions,
            timezones: options.timezones,
            limit: options.limit
        )
        reporter.log("discovered \(discovered.count) input files")

        let pending: [CorpusFile]
        var skipped = 0
        if options.resume {
            let fileManager = FileManager.default
            pending = discovered.filter { file in
                let exists = fileManager.fileExists(
                    atPath: outputRoot.appendingPathComponent(file.relativePath).path
                )
                if exists { skipped += 1 }
                return !exists
            }
            reporter.log("resume: skipping \(skipped) already-written outputs")
        } else {
            pending = discovered
        }

        try Corpus.createOutputDirectories(for: pending, outputRoot: outputRoot)

        let tally = Tally()
        tally.skipped = skipped

        let temporaryDirectory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

        let executable = try executableURL()
        let byTimezone = Dictionary(grouping: pending, by: \.timezone).sorted { $0.key < $1.key }

        var failed = false
        for (timezone, files) in byTimezone {
            reporter.log("\(timezone): \(files.count) files")
            let zoneFailed = try runTimezone(
                timezone: timezone,
                files: files,
                executable: executable,
                temporaryDirectory: temporaryDirectory,
                outputRoot: outputRoot,
                options: options,
                tally: tally,
                reporter: reporter
            )
            failed = failed || zoneFailed
            if failed, options.failFast { break }
        }

        reporter.finish(total: pending.count, tally: tally)

        let finishedAt = Date()
        let manifest = Manifest(
            tool: Manifest.Tool(name: ToolInfo.name, version: ToolInfo.version),
            startedAt: startedAt,
            finishedAt: finishedAt,
            wallSeconds: clock.elapsed(),
            inputRoot: absolutePath(options.inputRoot),
            outputRoot: absolutePath(outputRoot),
            trio: Provenance.trioRevision(at: options.trioRoot),
            swiftVersion: Provenance.swiftVersion(),
            buildConfiguration: ToolInfo.buildConfiguration,
            options: Manifest.Options(
                jobs: options.jobs,
                resume: options.resume,
                failFast: options.failFast,
                stripNondeterministic: options.stripNondeterministic,
                limit: options.limit,
                functions: options.functions.map(\.rawValue).sorted(),
                timezones: options.timezones.sorted()
            ),
            counts: tally.counts(total: pending.count),
            nondeterministicKeys: Manifest.defaultNondeterministicKeys,
            nondeterministicEnvelopeKeys: Manifest.defaultNondeterministicEnvelopeKeys
        )

        let manifestEncoder = Coding.makeEncoder()
        manifestEncoder.outputFormatting.insert(.prettyPrinted)
        do {
            let encoded = try manifestEncoder.encode(manifest)
            try encoded.write(to: outputRoot.appendingPathComponent("manifest.json"))
        } catch {
            throw ValidatorError.io("could not write manifest.json: \(error.localizedDescription)")
        }

        return failed ? ExitCode.fileFailures : ExitCode.success
    }

    // MARK: - One timezone

    /// Returns true if any record in this zone failed.
    private static func runTimezone(
        timezone: String,
        files: [CorpusFile],
        executable: URL,
        temporaryDirectory: URL,
        outputRoot: URL,
        options: RunOptions,
        tally: Tally,
        reporter: Reporter
    ) throws -> Bool {
        let workerCount = min(
            max(options.jobs, 1),
            max(1, (files.count + filesPerWorkerFloor - 1) / filesPerWorkerFloor)
        )

        // Round-robin, so every worker gets the same mix of input types --
        // cost per record varies about threefold, from determineBasal at the
        // fast end to autosens, which runs its generator twice.
        var shards = [[String]](repeating: [], count: workerCount)
        for (offset, file) in files.enumerated() {
            shards[offset % workerCount].append(file.relativePath)
        }

        var processes: [(process: Process, listPath: String)] = []
        var collectors: [OutputCollector] = []

        for (index, shard) in shards.enumerated() where !shard.isEmpty {
            let listURL = temporaryDirectory.appendingPathComponent(
                "\(timezone.replacingOccurrences(of: "/", with: "-")).\(index).list"
            )
            do {
                try Data(shard.joined(separator: "\n").utf8).write(to: listURL)
            } catch {
                throw ValidatorError.io("could not write file list: \(error.localizedDescription)")
            }

            var arguments = [
                "run-worker",
                "--timezone", timezone,
                "--file-list", listURL.path,
                "--input", absolutePath(options.inputRoot),
                "--output", absolutePath(outputRoot)
            ]
            if options.failFast { arguments.append("--fail-fast") }
            if options.stripNondeterministic { arguments.append("--strip-nondeterministic") }

            let process = Process()
            process.executableURL = executable
            process.arguments = arguments

            // The one thing that actually makes the algorithm resolve
            // schedules against the right local midnight.
            var environment = ProcessInfo.processInfo.environment
            environment["TZ"] = timezone
            process.environment = environment

            let pipe = Pipe()
            process.standardOutput = pipe
            let collector = OutputCollector(tally: tally, reporter: reporter)
            collector.attach(to: pipe)

            do {
                try process.run()
            } catch {
                throw ValidatorError.io("could not spawn worker: \(error.localizedDescription)")
            }

            processes.append((process, listURL.path))
            collectors.append(collector)
        }

        var failed = false
        for (index, entry) in processes.enumerated() {
            entry.process.waitUntilExit()
            collectors[index].finish()

            switch entry.process.terminationStatus {
            case ExitCode.success:
                continue
            case ExitCode.fileFailures:
                failed = true
            default:
                throw ValidatorError.workerFailed(
                    timezone: timezone,
                    fileList: entry.listPath,
                    status: entry.process.terminationStatus
                )
            }
        }

        return failed
    }

    // MARK: - Helpers

    private static func executableURL() throws -> URL {
        if let url = Bundle.main.executableURL, FileManager.default.isExecutableFile(atPath: url.path) {
            return url
        }
        guard let first = CommandLine.arguments.first else {
            throw ValidatorError.io("could not determine this executable's path")
        }
        return URL(fileURLWithPath: first).standardizedFileURL
    }

    private static func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("oref-validator-\(ProcessInfo.processInfo.processIdentifier)")
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            throw ValidatorError.io("could not create temp directory: \(error.localizedDescription)")
        }
        return url
    }

    private static func absolutePath(_ url: URL) -> String {
        url.standardizedFileURL.path.hasPrefix("/")
            ? url.standardizedFileURL.path
            : URL(fileURLWithPath: url.path).standardizedFileURL.path
    }
}
