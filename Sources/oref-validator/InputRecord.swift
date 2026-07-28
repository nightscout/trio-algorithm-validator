import Foundation
@testable import Trio

/// The oref entry points the corpus records.
///
/// This lived in the archived `Logging/` directory on the `oref-swift-port`
/// branch and does not exist on `dev`, so it is redeclared here. The raw
/// values are the ones actually present in the corpus.
enum OrefFunction: String, Codable, CaseIterable {
    case autosens
    case iob
    case meal
    case makeProfile
    case determineBasal

    /// The corpus this was built against buckets inputs into
    /// `<function>Input/` directories. Nothing depends on that layout -- the
    /// walk routes on record contents -- but `--function mealInput` is still
    /// accepted so a pasted directory name works.
    init?(inputDirectoryName: String) {
        let suffix = "Input"
        guard inputDirectoryName.hasSuffix(suffix) else { return nil }
        self.init(rawValue: String(inputDirectoryName.dropLast(suffix.count)))
    }
}

/// One serialized `AlgorithmComparison` record.
///
/// The archived envelope also carries comparison metadata (`resultType`,
/// `differences`, `jsDuration`, `swiftDuration`, `isSimulator`,
/// `isDebugBuild`, `version`, exceptions) that this tool has no use for.
/// Decoding a subset simply ignores the rest.
struct InputRecord: Decodable {
    let id: UUID
    let createdAt: Date
    let timezone: String
    let function: OrefFunction

    let autosensInput: AutosensInputs?
    let determineBasalInput: DetermineBasalInputs?
    let iobInput: IobInputs?
    let makeProfileInput: MakeProfileInputs?
    let mealInput: MealInputs?
}

// MARK: - Payloads
//
// Field names are the archived ones and they are not uniform: iob and
// autosens call the pump history `history`, meal and determineBasal call it
// `pumpHistory`.

struct IobInputs: Decodable {
    let history: [PumpHistoryEvent]
    let profile: Profile
    let clock: Date
    let autosens: Autosens?
}

struct MealInputs: Decodable {
    let pumpHistory: [PumpHistoryEvent]
    let profile: Profile
    let basalProfile: [BasalProfileEntry]
    let clock: Date
    let carbs: [CarbsEntry]
    let glucose: [BloodGlucose]
}

struct AutosensInputs: Decodable {
    let glucose: [BloodGlucose]
    let history: [PumpHistoryEvent]
    let basalProfile: [BasalProfileEntry]
    let profile: Profile
    let carbs: [CarbsEntry]
    let tempTargets: [TempTarget]
    let clock: Date
}

struct DetermineBasalInputs: Decodable {
    let glucose: [BloodGlucose]
    let currentTemp: TempBasal
    let iob: [IobResult]
    let profile: Profile
    let autosens: Autosens?
    let meal: ComputedCarbs?
    let microBolusAllowed: Bool
    let reservoir: Decimal?
    let pumpHistory: [PumpHistoryEvent]
    let preferences: Preferences
    let basalProfile: [BasalProfileEntry]
    let trioCustomOrefVariables: TrioCustomOrefVariables
    let clock: Date
}

struct MakeProfileInputs: Decodable {
    let preferences: Preferences
    let pumpSettings: PumpSettings
    let bgTargets: BGTargets
    let basalProfile: [BasalProfileEntry]
    let isf: InsulinSensitivities
    let carbRatios: CarbRatios
    let tempTargets: [TempTarget]
    let model: String
    let clock: Date
}
