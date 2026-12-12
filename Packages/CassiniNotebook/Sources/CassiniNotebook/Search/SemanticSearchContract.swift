import CryptoKit
import Foundation
import CassiniCore

/// Shared D119 constants and identity types (`contract/SEMANTIC-SEARCH.md`).
public enum SemanticSearchContract {
    public static let chunkerVersion = "turn-1"
    public static let recipeVersion = "r2"
    public static let passagePrefix = "title: none | text: "
    public static let queryPrefix = "task: search result | query: "
    public static let bosTokenID: Int64 = 2
    public static let eosTokenID: Int64 = 1
    public static let padTokenID: Int64 = 0
    public static let maxWordsPerPassage = 120
    public static let maxInputTokens = 512
    public static let pauseSplitMs: Int64 = 2000
    public static let fullDimension = 768
    public static let mrlDimension = 256
    public static let rrfK: Int64 = 60
    public static let mobileModelDistID = "embeddinggemma-2-text-int8"

    /// ASCII whitespace characters trimmed by D119 (`" \t\r\n\v\f"`).
    public static func trimASCIIWhitespace(_ text: String) -> String {
        let bytes = Array(text.utf8)
        var start = 0
        var end = bytes.count
        while start < end && isASCIIWhitespace(bytes[start]) { start += 1 }
        while end > start && isASCIIWhitespace(bytes[end - 1]) { end -= 1 }
        if start == 0 && end == bytes.count { return text }
        return String(decoding: bytes[start..<end], as: UTF8.self)
    }

    @inline(__always)
    static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D || byte == 0x0B || byte == 0x0C
    }

    /// Lowercase hex SHA-256 of UTF-8 LF-joined fields without trailing LF.
    public static func embedKey(
        payloadSHA256: String,
        modelRevision: String,
        chunkerVersion: String = Self.chunkerVersion,
        recipeVersion: String = Self.recipeVersion
    ) -> String {
        embedKey(fields: [payloadSHA256, modelRevision, chunkerVersion, recipeVersion])
    }

    /// Lowercase hex SHA-256 of arbitrary UTF-8 LF-joined fields without trailing LF.
    public static func embedKey(fields: [String]) -> String {
        let joined = fields.joined(separator: "\n")
        return sha256Hex(Data(joined.utf8))
    }

    /// Canonical SHA-256 of transcript word items (words, original speaker IDs, and timing).
    public static func payloadSHA256(for items: [SemanticWordItem]) -> String {
        let words = items.map { Word($0.speaker, $0.startMs, $0.endMs, $0.text) }
        return sha256Hex(Data(Transcript(words).json().utf8))
    }

    /// Lowercase hex SHA-256 of raw bytes.
    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Compare two strings by unsigned UTF-8 byte order (D119 tie-breaking).
    public static func utf8LessThan(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
    }
}

/// Exact rational RRF score (`sum 1/(60+rank)`) so mathematical ties are never distorted by floating-point rounding.
public struct RRFScore: Hashable, Comparable, Sendable, CustomStringConvertible {
    public let numerator: Int64
    public let denominator: Int64

    public static let zero = RRFScore(numerator: 0, denominator: 1)

    public init(numerator: Int64, denominator: Int64) {
        precondition(denominator > 0, "RRFScore denominator must be positive")
        if numerator == 0 {
            self.numerator = 0
            self.denominator = 1
        } else {
            let g = Self.gcd(abs(numerator), denominator)
            self.numerator = numerator / g
            self.denominator = denominator / g
        }
    }

    /// Reciprocal rank contribution `1 / (k + rank)` for one-based `rank >= 1`.
    public static func reciprocal(rank: Int, k: Int64 = SemanticSearchContract.rrfK) -> RRFScore {
        precondition(rank >= 1, "RRF rank must be 1-based")
        return RRFScore(numerator: 1, denominator: k + Int64(rank))
    }

    public static func + (lhs: RRFScore, rhs: RRFScore) -> RRFScore {
        if lhs.numerator == 0 { return rhs }
        if rhs.numerator == 0 { return lhs }
        let g = gcd(lhs.denominator, rhs.denominator)
        let lhsScale = rhs.denominator / g
        let rhsScale = lhs.denominator / g
        let num = lhs.numerator * lhsScale + rhs.numerator * rhsScale
        let den = lhs.denominator * lhsScale
        return RRFScore(numerator: num, denominator: den)
    }

    public static func < (lhs: RRFScore, rhs: RRFScore) -> Bool {
        // Use 128-bit cross-multiplication to avoid any possibility of Int64 overflow.
        let left = lhs.numerator.multipliedFullWidth(by: rhs.denominator)
        let right = rhs.numerator.multipliedFullWidth(by: lhs.denominator)
        if left.high != right.high { return left.high < right.high }
        return left.low < right.low
    }

    public var doubleValue: Double { Double(numerator) / Double(denominator) }

    public var description: String {
        denominator == 1 ? "\(numerator)" : "\(numerator)/\(denominator)"
    }

    private static func gcd(_ a: Int64, _ b: Int64) -> Int64 {
        var x = a, y = b
        while y != 0 {
            let r = x % y
            x = y
            y = r
        }
        return x == 0 ? 1 : x
    }
}
