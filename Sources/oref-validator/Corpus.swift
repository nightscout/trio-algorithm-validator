import Foundation

/// One input file, identified by the path the comparison step will join on.
struct CorpusFile {
    let relativePath: String
    let function: OrefFunction
    let timezone: String
}

enum Corpus {
    /// What a walk of the input tree turned up.
    struct Discovery {
        /// Routed, filtered and limited: what the run will actually process.
        var files: [CorpusFile] = []
        /// Every `.json` file under the root, before any filtering.
        var found = 0
        /// Files skipped without being read because their output already
        /// exists (`--resume`).
        var resumed = 0
        /// JSON that carried no usable `timezone` and `function` pair, so
        /// there was no way to say where it belongs.
        var unroutable: [String] = []
        /// How long the walk and the routing pass took together.
        var seconds: Double = 0
    }

    /// Files per parallel routing chunk, and how often the progress callback
    /// fires. Small enough that lanes stay balanced, large enough that the
    /// shared counter is not contended once per file.
    private static let routingChunk = 64

    /// Finds every `.json` file under `root`, at any depth, and asks each
    /// record where it belongs.
    ///
    /// Layout is not part of the contract. The current corpus happens to be
    /// bucketed as `<function>Input/<Region>/<City>/`, but nothing here reads
    /// that: `function` and `timezone` come out of the record itself, which is
    /// the only place they are authoritative anyway. A tree organized some
    /// other way -- or flat -- routes just as well.
    ///
    /// Relative paths are preserved exactly, so the output tree still mirrors
    /// whatever shape the input tree has, and a comparer can still join two
    /// runs on relative path.
    ///
    /// The price is that routing has to read and parse every file. It runs in
    /// parallel, and with `--resume` a file whose output already exists is
    /// skipped before it is read.
    ///
    /// - Parameter progress: called with (routed so far, total to route).
    static func discover(
        root: URL,
        functions: Set<OrefFunction>,
        timezones: Set<String>,
        limit: Int?,
        resumingInto outputRoot: URL?,
        jobs: Int,
        progress: (Int, Int) -> Void = { _, _ in }
    ) throws -> Discovery {
        let clock = MonotonicClock()
        var discovery = Discovery()

        let relativePaths = try walk(root: root)
        discovery.found = relativePaths.count

        let routings = route(
            relativePaths: relativePaths,
            root: root,
            outputRoot: outputRoot,
            jobs: jobs,
            progress: progress
        )

        // `--limit` is per (function, timezone), which used to be one leaf
        // directory and is now just a pair read off the records.
        var taken: [String: Int] = [:]

        for routing in routings {
            switch routing {
            case let .routed(file):
                guard functions.isEmpty || functions.contains(file.function) else { continue }
                guard timezones.isEmpty || timezones.contains(file.timezone) else { continue }
                if let limit {
                    let key = "\(file.function.rawValue)\t\(file.timezone)"
                    let count = taken[key, default: 0]
                    guard count < limit else { continue }
                    taken[key] = count + 1
                }
                discovery.files.append(file)
            case .resumed:
                discovery.resumed += 1
            case let .unroutable(path):
                discovery.unroutable.append(path)
            case let .unknownTimezone(path, function, identifier):
                // Filters first, so a narrowed run is not held up by a record
                // it was never going to replay. `--timezone` always excludes
                // this record: the identifiers it names are checked against
                // the system, and this one is not one of them.
                guard functions.isEmpty || functions.contains(function) else { continue }
                guard timezones.isEmpty else { continue }
                throw ValidatorError.unknownRecordTimezone(path: path, identifier: identifier)
            case let .unreadable(path, message):
                throw ValidatorError.io("could not read \(path): \(message)")
            }
        }

        discovery.seconds = clock.elapsed()
        return discovery
    }

    /// The directories the run will write into, created up front so workers
    /// never race on `createDirectory`.
    static func createOutputDirectories(for files: [CorpusFile], outputRoot: URL) throws {
        let fileManager = FileManager.default
        var created: Set<String> = []

        // The root explicitly: a corpus is free to keep records at its top
        // level, and then no subdirectory implies it -- nor does manifest.json.
        try createDirectory(at: outputRoot, fileManager: fileManager)

        for file in files {
            let directory = (file.relativePath as NSString).deletingLastPathComponent
            guard !directory.isEmpty, created.insert(directory).inserted else { continue }
            try createDirectory(
                at: outputRoot.appendingPathComponent(directory),
                fileManager: fileManager
            )
        }
    }

    private static func createDirectory(at url: URL, fileManager: FileManager) throws {
        do {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            throw ValidatorError.io("could not create \(url.path): \(error.localizedDescription)")
        }
    }

    // MARK: - Walk

    /// Every `.json` file under `root`, relative to it, in sorted order.
    ///
    /// Ordering is deterministic so that `--limit` picks the same records on
    /// every run and two runs shard identically.
    private static func walk(root: URL) throws -> [String] {
        let fileManager = FileManager.default
        var results: [String] = []
        var followedLinks: Set<String> = []
        try descend(
            into: root,
            prefix: "",
            results: &results,
            followedLinks: &followedLinks,
            fileManager: fileManager
        )
        return results
    }

    private static func descend(
        into directory: URL,
        prefix: String,
        results: inout [String],
        followedLinks: inout Set<String>,
        fileManager: FileManager
    ) throws {
        for name in try directoryEntries(at: directory, fileManager: fileManager) {
            let url = directory.appendingPathComponent(name)
            let relativePath = prefix.isEmpty ? name : "\(prefix)/\(name)"

            guard isDirectory(url, fileManager: fileManager) else {
                if name.hasSuffix(".json") { results.append(relativePath) }
                continue
            }

            // Symlinked directories are followed: a corpus this size is often
            // assembled out of them. Each resolved target is visited once, so
            // a link pointing back up the tree cannot loop forever.
            if isSymbolicLink(url, fileManager: fileManager) {
                let resolved = url.resolvingSymlinksInPath().standardizedFileURL.path
                guard followedLinks.insert(resolved).inserted else { continue }
            }

            try descend(
                into: url,
                prefix: relativePath,
                results: &results,
                followedLinks: &followedLinks,
                fileManager: fileManager
            )
        }
    }

    // MARK: - Routing

    /// The two fields that decide where a record belongs.
    ///
    /// Decoding only these still parses the whole document -- Foundation has
    /// no partial decode -- but it keeps the payload from being materialized,
    /// which is most of the cost and all of the memory.
    private struct RoutingProbe: Decodable {
        let timezone: String
        let function: OrefFunction
    }

    /// One file's fate. Failures are carried rather than thrown so the
    /// parallel pass can report the *first* one in path order, not whichever
    /// lane happened to reach one first.
    private enum Routing {
        case routed(CorpusFile)
        case resumed
        case unroutable(String)
        case unknownTimezone(path: String, function: OrefFunction, identifier: String)
        case unreadable(path: String, message: String)
    }

    private static func route(
        relativePaths: [String],
        root: URL,
        outputRoot: URL?,
        jobs: Int,
        progress: (Int, Int) -> Void
    ) -> [Routing] {
        guard !relativePaths.isEmpty else { return [] }

        let laneCount = max(1, min(max(jobs, 1), (relativePaths.count + routingChunk - 1) / routingChunk))
        var lanes = [[Routing]](repeating: [], count: laneCount)
        let lock = NSLock()
        var completed = 0

        // Strided rather than contiguous, for the same reason the workers
        // themselves are: records vary several-fold in size, and a stride
        // gives every lane the same mix.
        DispatchQueue.concurrentPerform(iterations: laneCount) { lane in
            let fileManager = FileManager.default
            let decoder = Coding.makeDecoder()
            var local: [Routing] = []
            var sinceReport = 0

            for index in stride(from: lane, to: relativePaths.count, by: laneCount) {
                let relativePath = relativePaths[index]
                local.append(routeOne(
                    relativePath: relativePath,
                    root: root,
                    outputRoot: outputRoot,
                    decoder: decoder,
                    fileManager: fileManager
                ))

                sinceReport += 1
                if sinceReport == routingChunk {
                    sinceReport = 0
                    lock.lock()
                    completed += routingChunk
                    progress(completed, relativePaths.count)
                    lock.unlock()
                }
            }

            lock.lock()
            lanes[lane] = local
            completed += sinceReport
            progress(completed, relativePaths.count)
            lock.unlock()
        }

        // Back into path order: lane `l` holds indices l, l + laneCount, ...
        var routings: [Routing] = []
        routings.reserveCapacity(relativePaths.count)
        for index in relativePaths.indices {
            routings.append(lanes[index % laneCount][index / laneCount])
        }
        return routings
    }

    private static func routeOne(
        relativePath: String,
        root: URL,
        outputRoot: URL?,
        decoder: JSONDecoder,
        fileManager: FileManager
    ) -> Routing {
        if let outputRoot,
           fileManager.fileExists(atPath: outputRoot.appendingPathComponent(relativePath).path)
        {
            return .resumed
        }

        let url = root.appendingPathComponent(relativePath)
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            return .unreadable(path: url.path, message: error.localizedDescription)
        }

        // A file that will not give up these two fields is not a record this
        // tool knows how to place. That is the same "skip what does not match"
        // the directory walk used to do, just decided by content: a stray
        // manifest.json or a scratch file in the corpus is not an error.
        guard let probe = try? decoder.decode(RoutingProbe.self, from: data) else {
            return .unroutable(relativePath)
        }
        guard TimeZone(identifier: probe.timezone) != nil else {
            return .unknownTimezone(
                path: relativePath,
                function: probe.function,
                identifier: probe.timezone
            )
        }

        return .routed(CorpusFile(
            relativePath: relativePath,
            function: probe.function,
            timezone: probe.timezone
        ))
    }

    // MARK: - Helpers

    private static func directoryEntries(at url: URL, fileManager: FileManager) throws -> [String] {
        do {
            return try fileManager.contentsOfDirectory(atPath: url.path).sorted()
        } catch {
            throw ValidatorError.io("could not read \(url.path): \(error.localizedDescription)")
        }
    }

    /// Follows symlinks, so a symlinked directory reads as a directory.
    private static func isDirectory(_ url: URL, fileManager: FileManager) -> Bool {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return false }
        return isDirectory.boolValue
    }

    private static func isSymbolicLink(_ url: URL, fileManager: FileManager) -> Bool {
        (try? fileManager.destinationOfSymbolicLink(atPath: url.path)) != nil
    }
}
