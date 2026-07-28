import Foundation
@testable import Trio

/// Runs one decoded record through the algorithm entry point it names.
///
/// The call shapes here follow `Sources/APS/OpenAPS/OpenAPS.swift` on `dev`,
/// cross-checked against the archived `OpenAPSSwift.swift` that produced the
/// corpus. Where the two differ, the archived wrapper wins -- the point is to
/// reproduce what was recorded.
enum AlgorithmDispatch {
    static func run(_ record: InputRecord, stripNondeterministic: Bool) throws -> AnyEncodable {
        switch record.function {
        case .iob:
            guard let input = record.iobInput else { throw PayloadError.missing(.iob) }
            return try runIob(input)
        case .meal:
            guard let input = record.mealInput else { throw PayloadError.missing(.meal) }
            return try runMeal(input)
        case .autosens:
            guard let input = record.autosensInput else { throw PayloadError.missing(.autosens) }
            return try runAutosens(input)
        case .determineBasal:
            guard let input = record.determineBasalInput else { throw PayloadError.missing(.determineBasal) }
            return try runDetermineBasal(input, stripNondeterministic: stripNondeterministic)
        case .makeProfile:
            guard let input = record.makeProfileInput else { throw PayloadError.missing(.makeProfile) }
            return try runMakeProfile(input)
        }
    }

    /// A record that names a function but carries no payload for it. That is a
    /// per-file data problem, so it surfaces as a failed record rather than
    /// aborting the run.
    enum PayloadError: LocalizedError {
        case missing(OrefFunction)

        var errorDescription: String? {
            switch self {
            case let .missing(function):
                return "record declares function '\(function.rawValue)' but carries no \(function.rawValue)Input payload"
            }
        }
    }

    // MARK: - Entry points

    private static func runIob(_ input: IobInputs) throws -> AnyEncodable {
        // `OpenAPS.swift` applies `.removingDuplicateSuspendResumeEvents()`
        // before calling. It is deliberately not re-applied here: on the
        // archived branch that dedup ran before the inputs were logged, so
        // `input.history` already reflects it.
        let result: [IobResult] = try IobGenerator.generate(
            history: input.history,
            profile: input.profile,
            clock: input.clock,
            autosens: input.autosens
        )
        return AnyEncodable(result)
    }

    private static func runMeal(_ input: MealInputs) throws -> AnyEncodable {
        // A `nil` result is a legitimate outcome, encoded as JSON null.
        let result: ComputedCarbs? = try MealGenerator.generate(
            pumpHistory: input.pumpHistory,
            profile: input.profile,
            basalProfile: input.basalProfile,
            clock: input.clock,
            carbHistory: input.carbs,
            glucoseHistory: input.glucose
        )
        return AnyEncodable(result)
    }

    /// `maxDeviations` is not part of the recorded input. It is fixed by the
    /// port of `prepare/autosens.js`: run the generator over an 8h and a 24h
    /// window and keep whichever gives the lower ratio.
    private static func runAutosens(_ input: AutosensInputs) throws -> AnyEncodable {
        let ratio8h = try AutosensGenerator.generate(
            glucose: input.glucose,
            pumpHistory: input.history,
            basalProfile: input.basalProfile,
            profile: input.profile,
            carbs: input.carbs,
            tempTargets: input.tempTargets,
            maxDeviations: 96,
            clock: input.clock
        )
        let ratio24h = try AutosensGenerator.generate(
            glucose: input.glucose,
            pumpHistory: input.history,
            basalProfile: input.basalProfile,
            profile: input.profile,
            carbs: input.carbs,
            tempTargets: input.tempTargets,
            maxDeviations: 288,
            clock: input.clock
        )
        let result: Autosens = ratio8h.ratio < ratio24h.ratio ? ratio8h : ratio24h
        return AnyEncodable(result)
    }

    private static func runDetermineBasal(
        _ input: DetermineBasalInputs,
        stripNondeterministic: Bool
    ) throws -> AnyEncodable {
        do {
            guard let mealData = input.meal, let autosensData = input.autosens else {
                throw DeterminationError.missingInputs
            }

            let result: Determination? = try DeterminationGenerator.generate(
                profile: input.profile,
                preferences: input.preferences,
                currentTemp: input.currentTemp,
                iobData: input.iob,
                mealData: mealData,
                autosensData: autosensData,
                // The archived default. The corpus stores 0xDEADBEEF here
                // (Trio's "reservoir unknown" sentinel) and `determineBasal`
                // discards the value anyway, but match what was recorded.
                reservoirData: input.reservoir ?? 100,
                glucose: input.glucose,
                microBolusAllowed: input.microBolusAllowed,
                trioCustomOrefVariables: input.trioCustomOrefVariables,
                // Production passes `Date()`; the recorded `clock` is what was
                // actually passed at log time.
                currentTime: input.clock
            )

            guard stripNondeterministic, let result else {
                return AnyEncodable(result)
            }
            return AnyEncodable(DeterminationWithoutID(determination: result))
        } catch let error as DeterminationError {
            // Not a tool failure. The archived wrapper turned this into a
            // successful `{"error": ...}` payload to match what the JS
            // implementation returned, so the run records it as `ok`.
            return AnyEncodable(AlgorithmErrorPayload(error: error.localizedDescription))
        }
    }

    private static func runMakeProfile(_ input: MakeProfileInputs) throws -> AnyEncodable {
        let result: Profile = try ProfileGenerator.generate(
            pumpSettings: input.pumpSettings,
            bgTargets: input.bgTargets,
            basalProfile: input.basalProfile,
            isf: input.isf,
            preferences: input.preferences,
            carbRatios: input.carbRatios,
            tempTargets: input.tempTargets,
            model: input.model,
            clock: input.clock
        )
        return AnyEncodable(result)
    }
}

/// The shape `determineBasal` returns in place of a determination when the
/// algorithm declines to produce one.
private struct AlgorithmErrorPayload: Encodable {
    let error: String
}

/// A `Determination` with its `id` nulled out, for `--strip-nondeterministic`.
///
/// `DeterminationGenerator` mints a fresh `UUID()` per call, so `id` is the
/// only part of the output that is not stable across runs. Writing the key
/// after the determination has encoded itself overwrites it in the encoder's
/// keyed storage, which leaves every other value byte-for-byte untouched --
/// re-serializing the whole object would risk reformatting numbers.
private struct DeterminationWithoutID: Encodable {
    let determination: Determination

    func encode(to encoder: Encoder) throws {
        try determination.encode(to: encoder)
        var container = encoder.container(keyedBy: StringCodingKey.self)
        try container.encodeNil(forKey: StringCodingKey("id"))
    }
}
