import Foundation

enum Coding {
    /// The corpus was written by a bare `JSONEncoder` with
    /// `.secondsSince1970`, so every `Date` in it is a bare epoch number.
    /// Notably this is *not* `JSONCoding.decoder` from the Trio sources,
    /// which is `.customISO8601` and fails on every file here.
    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }

    /// `.sortedKeys` is what makes two runs byte-comparable. Pretty-printing
    /// is deliberately off: iob outputs are ~15 KB each, 82k of them.
    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}

/// Type-erased `Encodable`, so one code path can carry any generator's result.
struct AnyEncodable: Encodable {
    private let encodeValue: (Encoder) throws -> Void

    init<Value: Encodable>(_ value: Value) {
        encodeValue = { try value.encode(to: $0) }
    }

    func encode(to encoder: Encoder) throws {
        try encodeValue(encoder)
    }
}

/// A `CodingKey` built from a string, for the few places that need to name a
/// key the compiler does not know about.
struct StringCodingKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }

    init(_ stringValue: String) {
        self.stringValue = stringValue
    }

    init?(stringValue: String) {
        self.stringValue = stringValue
    }

    init?(intValue _: Int) {
        nil
    }
}
