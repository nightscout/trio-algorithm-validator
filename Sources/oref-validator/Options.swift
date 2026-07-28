import Foundation

/// Minimal flag parser.
///
/// Hand-rolled on purpose: the package has no external dependencies, so the
/// build stays hermetic and offline.
struct ArgumentParser {
    private let arguments: [String]
    private var index = 0

    init(_ arguments: [String]) {
        self.arguments = arguments
    }

    mutating func next() -> String? {
        guard index < arguments.count else { return nil }
        defer { index += 1 }
        return arguments[index]
    }

    /// Consumes the value that follows a flag.
    mutating func value(for flag: String) throws -> String {
        guard let value = next() else {
            throw ValidatorError.usage("\(flag) requires a value")
        }
        guard !value.hasPrefix("--") else {
            throw ValidatorError.usage("\(flag) requires a value, found '\(value)'")
        }
        return value
    }

    mutating func intValue(for flag: String) throws -> Int {
        let raw = try value(for: flag)
        guard let parsed = Int(raw), parsed > 0 else {
            throw ValidatorError.usage("\(flag) requires a positive integer, found '\(raw)'")
        }
        return parsed
    }
}

extension OrefFunction {
    static func parse(_ name: String) throws -> OrefFunction {
        // Accept both `meal` and `mealInput` so the directory names from a
        // shell completion can be pasted straight in.
        if let function = OrefFunction(rawValue: name) { return function }
        if let function = OrefFunction(inputDirectoryName: name) { return function }
        throw ValidatorError.unknownFunction(name)
    }
}

struct RunOptions {
    var inputRoot = URL(fileURLWithPath: "fixed_bug_inputs")
    var outputRoot: URL?
    var functions: Set<OrefFunction> = []
    var timezones: Set<String> = []
    var jobs = ProcessInfo.processInfo.activeProcessorCount
    var limit: Int?
    var resume = false
    var failFast = false
    var stripNondeterministic = false
    var quiet = false
    var verbose = false
    /// Where to read the algorithm's git provenance from. Defaults to `Trio`
    /// beside the working directory, matching `--input`'s default.
    var trioRoot = URL(fileURLWithPath: "Trio")

    init(parsing arguments: [String]) throws {
        var parser = ArgumentParser(arguments)
        while let argument = parser.next() {
            switch argument {
            case "--input":
                inputRoot = URL(fileURLWithPath: try parser.value(for: argument))
            case "--output":
                outputRoot = URL(fileURLWithPath: try parser.value(for: argument))
            case "--function":
                functions.insert(try OrefFunction.parse(try parser.value(for: argument)))
            case "--timezone":
                timezones.insert(try parser.value(for: argument))
            case "--jobs":
                jobs = try parser.intValue(for: argument)
            case "--limit":
                limit = try parser.intValue(for: argument)
            case "--trio":
                trioRoot = URL(fileURLWithPath: try parser.value(for: argument))
            case "--resume":
                resume = true
            case "--fail-fast":
                failFast = true
            case "--strip-nondeterministic":
                stripNondeterministic = true
            case "--quiet":
                quiet = true
            case "--verbose":
                verbose = true
            default:
                throw ValidatorError.usage("unknown option '\(argument)' for 'run'")
            }
        }

        for zone in timezones where TimeZone(identifier: zone) == nil {
            throw ValidatorError.unknownTimezone(zone)
        }
    }

    func resolvedOutputRoot() throws -> URL {
        guard let outputRoot else {
            throw ValidatorError.usage("run requires --output <dir>")
        }
        return outputRoot
    }
}

struct WorkerOptions {
    var timezone: String?
    var fileList: URL?
    var inputRoot: URL?
    var outputRoot: URL?
    var failFast = false
    var stripNondeterministic = false

    init(parsing arguments: [String]) throws {
        var parser = ArgumentParser(arguments)
        while let argument = parser.next() {
            switch argument {
            case "--timezone":
                timezone = try parser.value(for: argument)
            case "--file-list":
                fileList = URL(fileURLWithPath: try parser.value(for: argument))
            case "--input":
                inputRoot = URL(fileURLWithPath: try parser.value(for: argument))
            case "--output":
                outputRoot = URL(fileURLWithPath: try parser.value(for: argument))
            case "--fail-fast":
                failFast = true
            case "--strip-nondeterministic":
                stripNondeterministic = true
            default:
                throw ValidatorError.usage("unknown option '\(argument)' for 'run-worker'")
            }
        }
    }
}

struct RunOneOptions {
    var input: URL?
    var output: URL?
    var forceTimezone: String?
    var log = false

    init(parsing arguments: [String]) throws {
        var parser = ArgumentParser(arguments)
        while let argument = parser.next() {
            switch argument {
            case "--input":
                input = URL(fileURLWithPath: try parser.value(for: argument))
            case "--output":
                output = URL(fileURLWithPath: try parser.value(for: argument))
            case "--force-timezone":
                forceTimezone = try parser.value(for: argument)
            case "--log":
                log = true
            default:
                throw ValidatorError.usage("unknown option '\(argument)' for 'run-one'")
            }
        }

        if let forceTimezone, TimeZone(identifier: forceTimezone) == nil {
            throw ValidatorError.unknownTimezone(forceTimezone)
        }
    }
}
