import Foundation

enum ToolInfo {
    static let name = "oref-validator"
    static let version = "1"

    static var buildConfiguration: String {
        #if DEBUG
            return "debug"
        #else
            return "release"
        #endif
    }
}

/// Run-level provenance, written once per run.
///
/// This is what lets the comparison step work from the output tree alone: it
/// records which algorithm revision produced the tree and which keys to
/// ignore when diffing.
struct Manifest: Encodable {
    struct Tool: Encodable {
        let name: String
        let version: String
    }

    struct TrioRevision: Encodable {
        let commit: String?
        let branch: String?
        let dirty: Bool?
    }

    struct Options: Encodable {
        let jobs: Int
        let resume: Bool
        let failFast: Bool
        let stripNondeterministic: Bool
        let limit: Int?
        let functions: [String]
        let timezones: [String]
    }

    struct StatusCounts: Encodable {
        var ok = 0
        var error = 0
        var decodeError = 0
    }

    struct Counts: Encodable {
        var total = 0
        var ok = 0
        var error = 0
        var decodeError = 0
        var skipped = 0
        var byFunction: [String: StatusCounts] = [:]
        var byTimezone: [String: StatusCounts] = [:]
    }

    let tool: Tool
    let startedAt: Date
    let finishedAt: Date
    let wallSeconds: Double
    let inputRoot: String
    let outputRoot: String
    let trio: TrioRevision
    let swiftVersion: String?
    let buildConfiguration: String
    let options: Options
    let counts: Counts
    /// Keys *within `output`* the comparison step must ignore, by function.
    /// `DeterminationGenerator` mints a fresh `UUID()` for `Determination.id`
    /// on every call, so that key is never stable across runs; nothing else in
    /// the algorithm reads ambient state. Matches the archived
    /// `OrefFunction.keysToIgnore()`.
    let nondeterministicKeys: [String: [String]]
    /// Keys of the *envelope itself* that vary between runs regardless of
    /// function. Timing is not a property of the algorithm, so two trees that
    /// agree everywhere else still agree.
    let nondeterministicEnvelopeKeys: [String]

    static let defaultNondeterministicKeys: [String: [String]] = [
        OrefFunction.determineBasal.rawValue: ["id"]
    ]

    static let defaultNondeterministicEnvelopeKeys = ["durationSeconds"]
}

enum Provenance {
    /// The single most important field in the manifest: which algorithm
    /// revision produced this tree.
    static func trioRevision(at root: URL) -> Manifest.TrioRevision {
        let commit = git(["rev-parse", "HEAD"], in: root)
        let branch = git(["rev-parse", "--abbrev-ref", "HEAD"], in: root)
        let status = git(["status", "--porcelain"], in: root)
        return Manifest.TrioRevision(
            commit: commit,
            branch: branch,
            dirty: status.map { !$0.isEmpty }
        )
    }

    static func swiftVersion() -> String? {
        guard let output = capture("/usr/bin/env", ["swift", "--version"]) else { return nil }
        return output.split(separator: "\n").first.map(String.init)
    }

    private static func git(_ arguments: [String], in root: URL) -> String? {
        capture("/usr/bin/env", ["git", "-C", root.path] + arguments)
    }

    /// Runs a command and returns its trimmed stdout, or nil if it could not
    /// be run or exited non-zero. Provenance is best-effort: a missing `git`
    /// should not fail a run that otherwise succeeded.
    private static func capture(_ launchPath: String, _ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = arguments

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return nil
        }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }

        return String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
