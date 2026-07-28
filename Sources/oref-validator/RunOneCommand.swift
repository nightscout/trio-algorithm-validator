import Foundation
@testable import Trio

/// Replays a single record, for debugging and for the timezone regression
/// test.
///
/// Because `TZ` only takes effect at process start, this re-executes itself
/// once with the right zone rather than trying to fix the zone in-process.
enum RunOneCommand {
    /// Set on the re-executed child so a zone that still will not apply fails
    /// loudly instead of forking forever.
    private static let reexecMarker = "OREF_VALIDATOR_REEXEC"

    static func run(options: RunOneOptions) throws -> Int32 {
        guard let input = options.input else {
            throw ValidatorError.usage("run-one requires --input <file>")
        }

        let data: Data
        do {
            data = try Data(contentsOf: input)
        } catch {
            throw ValidatorError.io("could not read \(input.path): \(error.localizedDescription)")
        }

        let decoder = Coding.makeDecoder()
        // Peek at the record's own zone; a full decode may fail, and a
        // decodeError is a result worth reporting rather than a reason to bail.
        let recordTimezone = (try? decoder.decode(TimezoneProbe.self, from: data))?.timezone
        guard let timezone = options.forceTimezone ?? recordTimezone else {
            throw ValidatorError.io("\(input.path): no timezone field, and no --force-timezone given")
        }

        if !TimeZoneGuard.isApplied(timezone) {
            guard ProcessInfo.processInfo.environment[reexecMarker] == nil else {
                try TimeZoneGuard.verify(expected: timezone)
                return ExitCode.usage
            }
            return try reexec(timezone: timezone)
        }

        if options.log {
            // Safe here only because run-one is single-threaded.
            algorithmLogSink = { category, message in
                FileHandle.standardError.write(Data("[\(category.rawValue)] \(message)\n".utf8))
            }
        }

        let envelope = try RecordProcessor.process(
            data: data,
            relativePath: input.lastPathComponent,
            options: RecordProcessor.Options(
                timezone: timezone,
                expectedFunction: nil,
                // Forcing a foreign zone is the entire point of the flag.
                enforceTimezoneMatch: options.forceTimezone == nil,
                stripNondeterministic: false
            ),
            decoder: decoder
        )

        let encoded = try Coding.makeEncoder().encode(envelope)
        if let output = options.output {
            do {
                try encoded.write(to: output)
            } catch {
                throw ValidatorError.io("could not write \(output.path): \(error.localizedDescription)")
            }
        } else {
            FileHandle.standardOutput.write(encoded + Data("\n".utf8))
        }

        return envelope.status == .ok ? ExitCode.success : ExitCode.fileFailures
    }

    private struct TimezoneProbe: Decodable {
        let timezone: String
    }

    private static func reexec(timezone: String) throws -> Int32 {
        guard let executable = Bundle.main.executableURL ?? CommandLine.arguments.first.map(
            { URL(fileURLWithPath: $0).standardizedFileURL }
        ) else {
            throw ValidatorError.io("could not determine this executable's path")
        }

        let process = Process()
        process.executableURL = executable
        process.arguments = Array(CommandLine.arguments.dropFirst())

        var environment = ProcessInfo.processInfo.environment
        environment["TZ"] = timezone
        environment[reexecMarker] = "1"
        process.environment = environment

        do {
            try process.run()
        } catch {
            throw ValidatorError.io("could not re-exec under TZ=\(timezone): \(error.localizedDescription)")
        }
        process.waitUntilExit()
        return process.terminationStatus
    }
}
