import Foundation

// `run-worker` is intentionally left out: it is an implementation detail of
// how `run` applies TZ, not something to invoke by hand.
let usageText = """
usage: oref-validator <command> [options]

  run [options]
    --input <dir>              corpus root (default: ./fixed_bug_inputs)
    --output <dir>             required; mirrors the input tree
    --function <name>          repeatable; default: every type found
    --timezone <id>            repeatable; default: every zone found
    --jobs <n>                 default: \(ProcessInfo.processInfo.activeProcessorCount)
    --limit <n>                per (function, timezone); for smoke tests
    --resume                   skip inputs whose output already exists
    --fail-fast                stop on the first per-file failure
    --strip-nondeterministic   null out keys that vary between runs
    --trio <dir>               Trio checkout for provenance (default: ./Trio)
    --quiet / --verbose

  run-one --input <file> [--output <file>] [--log]
    --force-timezone <id>      replay under a zone other than the record's own

  --help / --version

exit: 0 clean, 1 completed with per-file failures, 2 usage/configuration/IO
"""

func writeStandardError(_ string: String) {
    FileHandle.standardError.write(Data(string.utf8))
}

func runMain(_ arguments: [String]) -> Int32 {
    guard let command = arguments.first else {
        writeStandardError(usageText + "\n")
        return ExitCode.usage
    }

    let rest = Array(arguments.dropFirst())

    do {
        switch command {
        case "run":
            return try RunCommand.run(options: try RunOptions(parsing: rest))
        case "run-worker":
            return try WorkerCommand.run(options: try WorkerOptions(parsing: rest))
        case "run-one":
            return try RunOneCommand.run(options: try RunOneOptions(parsing: rest))
        case "--help", "-h", "help":
            print(usageText)
            return ExitCode.success
        case "--version":
            print("\(ToolInfo.name) \(ToolInfo.version)")
            return ExitCode.success
        default:
            writeStandardError("oref-validator: unknown command '\(command)'\n\n" + usageText + "\n")
            return ExitCode.usage
        }
    } catch let error as ValidatorError {
        writeStandardError("oref-validator: \(error.localizedDescription)\n")
        return error.exitCode
    } catch {
        writeStandardError("oref-validator: \(error.localizedDescription)\n")
        return ExitCode.usage
    }
}

exit(runMain(Array(CommandLine.arguments.dropFirst())))
