import Foundation

/// One output file.
///
/// The envelope exists so the comparison step can distinguish "the generator
/// returned null" from "the generator threw" from "the input did not decode"
/// -- all three are things the corpus actually contains.
struct OutputEnvelope: Encodable {
    enum Status: String, Encodable {
        case ok
        case error
        case decodeError
    }

    /// Shaped like the archived `AlgorithmException`.
    struct ErrorInfo: Encodable {
        let errorType: String
        let message: String

        init(errorType: String, message: String) {
            self.errorType = errorType
            self.message = message
        }

        /// Prefers a `LocalizedError`'s own description; falls back to the
        /// full structural description, which for a `DecodingError` names the
        /// offending key and is the fastest way to spot corpus drift.
        init(describing error: Error) {
            errorType = String(describing: type(of: error))
            if let message = (error as? LocalizedError)?.errorDescription {
                self.message = message
            } else {
                message = String(describing: error)
            }
        }
    }

    /// Absent when the record did not decode far enough to have one.
    let id: UUID?
    let createdAt: Date?
    let timezone: String
    let function: OrefFunction?
    let status: Status
    /// Present exactly when `status == .ok`, and may itself encode as JSON
    /// null when the generator legitimately returned nil.
    let output: AnyEncodable?
    let error: ErrorInfo?
    /// How long this record took. Inherently varies between runs, so
    /// `--strip-nondeterministic` nulls it out; see
    /// `Manifest.nondeterministicEnvelopeKeys`.
    let durationSeconds: Double
    let stripNondeterministic: Bool

    private enum CodingKeys: String, CodingKey {
        case id
        case createdAt
        case timezone
        case function
        case status
        case output
        case error
        case durationSeconds
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(id, forKey: .id)
        try container.encodeIfPresent(createdAt, forKey: .createdAt)
        try container.encode(timezone, forKey: .timezone)
        try container.encodeIfPresent(function, forKey: .function)
        try container.encode(status, forKey: .status)
        // Written unconditionally when present so that a generator's nil
        // result stays distinguishable from no result at all.
        if let output {
            try container.encode(output, forKey: .output)
        }
        try container.encodeIfPresent(error, forKey: .error)
        if stripNondeterministic {
            try container.encodeNil(forKey: .durationSeconds)
        } else {
            try container.encode(durationSeconds, forKey: .durationSeconds)
        }
    }
}
