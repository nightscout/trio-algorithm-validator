import Foundation

/// Turns one input file into one output envelope.
///
/// Shared by `run-worker` and `run-one` so both produce identical bytes for
/// the same input.
enum RecordProcessor {
    struct Options {
        /// The zone the process is actually running under. Also what gets
        /// written to the envelope.
        let timezone: String
        /// The function the parent read out of this record when it routed the
        /// file. Checked again here, so a file that changed between routing
        /// and processing cannot be written under the wrong type. Absent for
        /// `run-one`, which routes nothing.
        let expectedFunction: OrefFunction?
        /// Relaxed only by `run-one --force-timezone`, whose entire purpose is
        /// to replay a record under a zone that is not its own.
        let enforceTimezoneMatch: Bool
        let stripNondeterministic: Bool
    }

    static func process(
        data: Data,
        relativePath: String,
        options: Options,
        decoder: JSONDecoder,
        clock: MonotonicClock = MonotonicClock()
    ) throws -> OutputEnvelope {
        let record: InputRecord
        do {
            record = try decoder.decode(InputRecord.self, from: data)
        } catch {
            return OutputEnvelope(
                id: nil,
                createdAt: nil,
                timezone: options.timezone,
                function: options.expectedFunction,
                status: .decodeError,
                output: nil,
                error: OutputEnvelope.ErrorInfo(describing: error),
                durationSeconds: clock.elapsed(),
                stripNondeterministic: options.stripNondeterministic
            )
        }

        // Both of these mean the tool is about to replay a record under the
        // wrong assumptions and write a wrong answer with no other symptom.
        if options.enforceTimezoneMatch, record.timezone != options.timezone {
            throw ValidatorError.timezoneMismatch(
                path: relativePath,
                recordTimezone: record.timezone,
                expected: options.timezone
            )
        }
        if let expected = options.expectedFunction, record.function != expected {
            throw ValidatorError.functionMismatch(
                path: relativePath,
                recordFunction: record.function.rawValue,
                expected: expected.rawValue
            )
        }

        do {
            let output = try AlgorithmDispatch.run(
                record,
                stripNondeterministic: options.stripNondeterministic
            )
            return OutputEnvelope(
                id: record.id,
                createdAt: record.createdAt,
                timezone: options.timezone,
                function: record.function,
                status: .ok,
                output: output,
                error: nil,
                durationSeconds: clock.elapsed(),
                stripNondeterministic: options.stripNondeterministic
            )
        } catch {
            return OutputEnvelope(
                id: record.id,
                createdAt: record.createdAt,
                timezone: options.timezone,
                function: record.function,
                status: .error,
                output: nil,
                error: OutputEnvelope.ErrorInfo(describing: error),
                durationSeconds: clock.elapsed(),
                stripNondeterministic: options.stripNondeterministic
            )
        }
    }
}

/// Elapsed-time measurement that is immune to wall-clock adjustments.
struct MonotonicClock {
    private let start = DispatchTime.now()

    func elapsed() -> Double {
        let now = DispatchTime.now()
        return Double(now.uptimeNanoseconds &- start.uptimeNanoseconds) / 1_000_000_000
    }
}

enum TimeZoneGuard {
    /// Refuses to run unless `TZ` actually took effect.
    ///
    /// Only the environment variable moves both of these. Assigning
    /// `NSTimeZone.default` moves `Calendar.current` but leaves
    /// `TimeZone.current` pinned to the machine zone, which would give
    /// plausible-looking numbers while `DetermineBasal+Helpers` reported the
    /// wrong zone name in the determination `reason`.
    static func verify(expected: String) throws {
        let timeZoneCurrent = TimeZone.current.identifier
        let calendarCurrent = Calendar.current.timeZone.identifier
        guard timeZoneCurrent == expected, calendarCurrent == expected else {
            throw ValidatorError.timezoneNotApplied(
                expected: expected,
                timeZoneCurrent: timeZoneCurrent,
                calendarCurrent: calendarCurrent
            )
        }
    }

    static func isApplied(_ expected: String) -> Bool {
        TimeZone.current.identifier == expected && Calendar.current.timeZone.identifier == expected
    }
}
