import Foundation

/// One input file, identified by the path the comparison step will join on.
struct CorpusFile {
    let relativePath: String
    let function: OrefFunction
    let timezone: String
}

enum Corpus {
    /// Walks `<root>/<function>Input/<Region>/<City>/*.json`, skipping
    /// anything that does not match that shape.
    ///
    /// The set of types and zones is discovered, never hardcoded -- a corpus
    /// may gain a `makeProfileInput/` directory, and the current one has none.
    static func discover(
        root: URL,
        functions: Set<OrefFunction>,
        timezones: Set<String>,
        limit: Int?
    ) throws -> [CorpusFile] {
        let fileManager = FileManager.default
        var files: [CorpusFile] = []

        for typeName in try directoryEntries(at: root, fileManager: fileManager) {
            guard let function = OrefFunction(inputDirectoryName: typeName) else { continue }
            guard functions.isEmpty || functions.contains(function) else { continue }

            let typeURL = root.appendingPathComponent(typeName)
            guard isDirectory(typeURL, fileManager: fileManager) else { continue }

            for region in try directoryEntries(at: typeURL, fileManager: fileManager) {
                let regionURL = typeURL.appendingPathComponent(region)
                guard isDirectory(regionURL, fileManager: fileManager) else { continue }

                for city in try directoryEntries(at: regionURL, fileManager: fileManager) {
                    let cityURL = regionURL.appendingPathComponent(city)
                    guard isDirectory(cityURL, fileManager: fileManager) else { continue }

                    let zone = "\(region)/\(city)"
                    guard timezones.isEmpty || timezones.contains(zone) else { continue }
                    guard TimeZone(identifier: zone) != nil else {
                        throw ValidatorError.unknownTimezone(zone)
                    }

                    // `--limit` is per (function, timezone), which is exactly
                    // one leaf directory.
                    var taken = 0
                    for name in try directoryEntries(at: cityURL, fileManager: fileManager) {
                        guard name.hasSuffix(".json") else { continue }
                        if let limit, taken >= limit { break }
                        files.append(CorpusFile(
                            relativePath: "\(typeName)/\(zone)/\(name)",
                            function: function,
                            timezone: zone
                        ))
                        taken += 1
                    }
                }
            }
        }

        return files
    }

    /// The `<function>Input/<Region>/<City>` directories the run will write
    /// into. Created up front so workers never race on `createDirectory`.
    static func createOutputDirectories(for files: [CorpusFile], outputRoot: URL) throws {
        let fileManager = FileManager.default
        var created: Set<String> = []

        for file in files {
            let directory = (file.relativePath as NSString).deletingLastPathComponent
            guard !directory.isEmpty, created.insert(directory).inserted else { continue }
            let url = outputRoot.appendingPathComponent(directory)
            do {
                try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
            } catch {
                throw ValidatorError.io("could not create \(url.path): \(error.localizedDescription)")
            }
        }
    }

    private static func directoryEntries(at url: URL, fileManager: FileManager) throws -> [String] {
        do {
            return try fileManager.contentsOfDirectory(atPath: url.path).sorted()
        } catch {
            throw ValidatorError.io("could not read \(url.path): \(error.localizedDescription)")
        }
    }

    private static func isDirectory(_ url: URL, fileManager: FileManager) -> Bool {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return false }
        return isDirectory.boolValue
    }
}
