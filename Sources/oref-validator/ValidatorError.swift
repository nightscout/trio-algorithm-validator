import Foundation

enum ExitCode {
    /// Everything processed cleanly.
    static let success: Int32 = 0
    /// The run completed but some records failed to decode or threw.
    static let fileFailures: Int32 = 1
    /// Usage, configuration, or IO error; the run did not complete.
    static let usage: Int32 = 2
}

/// Run-level failures, all fatal.
///
/// Per-file problems are deliberately *not* modeled here: a record that
/// fails to decode or whose algorithm throws is recorded in that record's
/// output envelope and the run keeps going. The cases below are the ones
/// where continuing would mean writing silently wrong numbers, or where
/// the tool was invoked in a way it cannot honor.
enum ValidatorError: LocalizedError {
    case usage(String)
    case io(String)
    case unknownFunction(String)
    case unknownTimezone(String)
    case unknownRecordTimezone(path: String, identifier: String)
    case timezoneNotApplied(expected: String, timeZoneCurrent: String, calendarCurrent: String)
    case timezoneMismatch(path: String, recordTimezone: String, expected: String)
    case functionMismatch(path: String, recordFunction: String, expected: String)
    case workerFailed(timezone: String, fileList: String, status: Int32)

    var errorDescription: String? {
        switch self {
        case let .usage(message):
            return message
        case let .io(message):
            return message
        case let .unknownFunction(name):
            let known = OrefFunction.allCases.map(\.rawValue).joined(separator: ", ")
            return "unknown function '\(name)'; expected one of: \(known)"
        case let .unknownTimezone(identifier):
            return "'\(identifier)' is not a timezone identifier this system recognizes"
        case let .unknownRecordTimezone(path, identifier):
            return """
            \(path): record timezone '\(identifier)' is not a timezone identifier this system \
            recognizes, so the record cannot be replayed under the zone it was recorded in.
            """
        case let .timezoneNotApplied(expected, timeZoneCurrent, calendarCurrent):
            return """
            TZ did not take effect: expected \(expected), but TimeZone.current is \
            \(timeZoneCurrent) and Calendar.current.timeZone is \(calendarCurrent). \
            The algorithm resolves schedules by local time, so continuing would \
            produce wrong numbers with no other symptom.
            """
        case let .timezoneMismatch(path, recordTimezone, expected):
            return """
            \(path): record timezone '\(recordTimezone)' disagrees with the zone it is \
            being replayed under ('\(expected)'). Refusing to write a result that would \
            be silently wrong.
            """
        case let .functionMismatch(path, recordFunction, expected):
            return """
            \(path): record function '\(recordFunction)' disagrees with the function it was \
            routed as ('\(expected)'), so the file changed under the run
            """
        case let .workerFailed(timezone, fileList, status):
            return "worker for \(timezone) exited with status \(status) (file list: \(fileList))"
        }
    }

    var exitCode: Int32 {
        ExitCode.usage
    }
}
