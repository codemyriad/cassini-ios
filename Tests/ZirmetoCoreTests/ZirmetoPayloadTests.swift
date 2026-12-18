@testable import ZirmetoCore
import Foundation
import Testing

@Suite struct ZirmetoPayloadTests {
    // ports: ZirmetoDocumentTest#strictPayloadRejectsDuplicatesTrailingGzipAndBadLengths
    @Test func strictPayloadRejectsDuplicatesTrailingGzipAndBadLengths() throws {
        for text in [#"{"x":1,"x":2}"#, #"{"a":{"x":1,"x":2}}"#, #"{"x":NaN}"#, #"{"x":01}"#, "{'x':1}"] {
            #expect(throws: ZirmetoError.self, "\(text)") { try JSON.parseObject(text) }
        }
        let (ref, tags) = try ZirmetoPayload.encode(prefix: "TEST_", mime: ZirmetoPayload.mime, text: #"{"ok":true}"#)
        let chunk = String(tags.last!.split(separator: "=", maxSplits: 1)[1])
        #expect(try ZirmetoPayload.decode([chunk], rawBytes: ref.number("rawBytes"), gzipBytes: ref.number("gzipBytes"), sha256: ref.string("sha256")) == #"{"ok":true}"#)
        let compressed = try ref.number("gzipBytes")
        var standard = chunk.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        standard += String(repeating: "=", count: (4 - standard.count % 4) % 4)
        let raw = [UInt8](Data(base64Encoded: standard)!)
        let doubled = ZirmetoPayload.base64url(raw + raw)
        #expect(throws: ZirmetoError.self) {
            try ZirmetoPayload.decode([doubled], rawBytes: ref.number("rawBytes"), gzipBytes: compressed * 2, sha256: ref.string("sha256"))
        }
    }

    /** Swift reads "\r\n" as one Character, so a filter over Characters kept a lone LF or CR in the chunk text. */
    @Test(arguments: ["\n", "\r", "\r\n", " \t", "\n\n\r"])
    func whitespaceInsideChunksIsStripped(_ whitespace: String) throws {
        let text = #"{"words":["# + String(repeating: "\"hello\",", count: 40) + #""end"]}"#
        let (ref, tags) = try ZirmetoPayload.encode(prefix: "TEST_", mime: ZirmetoPayload.mime, text: text)
        let encoded = String(tags.last!.split(separator: "=", maxSplits: 1)[1])
        let chunks = stride(from: 0, to: encoded.count, by: 7).map { start -> String in
            let from = encoded.index(encoded.startIndex, offsetBy: start)
            return whitespace + String(encoded[from..<(encoded.index(from, offsetBy: 7, limitedBy: encoded.endIndex) ?? encoded.endIndex)])
        }
        #expect(try ZirmetoPayload.decode(chunks, rawBytes: ref.number("rawBytes"), gzipBytes: ref.number("gzipBytes"), sha256: ref.string("sha256")) == text)
    }

    @Test func aWrongDigestOrSizeSaysWhich() throws {
        let (ref, tags) = try ZirmetoPayload.encode(prefix: "TEST_", mime: ZirmetoPayload.mime, text: #"{"ok":true}"#)
        let chunk = String(tags.last!.split(separator: "=", maxSplits: 1)[1])
        let digest = String(repeating: "0", count: 64)
        let error = #expect(throws: ZirmetoError.self) {
            try ZirmetoPayload.decode([chunk], rawBytes: ref.number("rawBytes"), gzipBytes: ref.number("gzipBytes"), sha256: digest)
        }
        #expect(error?.message == "payload-sha256-mismatch")
    }
}

@Suite struct JSONTests {
    @Test func numbersKeepTheirExactSpellingAndConsumeTheWholeToken() throws {
        let valid = ["0", "-0", "7", "123", "-0.0", "1.20E+03", "-1e-8", "0e0", "9007199254740993",
                     "1" + String(repeating: "0", count: 300), "1e9999"]
        for token in valid {
            let text = #"{"n":\#(token)}"#
            #expect(try JSON.parseObject(text).serialized() == text)
        }
        let invalid = ["", "-", "+0", "--1", "00", "-01", "0x10", "0.", ".1", "1.e1", "1.1.1",
                       "1e", "1e-", "1e+", "1e1.1", "1e-+1", "1E2e3", "1 2", "1\t.0", "1e 1",
                       "1\u{85}", "1\u{2028}", "1\u{2029}", "١", "NaN", "inf"]
        for token in invalid {
            #expect(throws: ZirmetoError.self, "\(token.debugDescription)") {
                try JSON.parseObject(#"{"n":\#(token)}"#)
            }
        }
    }

    @Test func unicodeEscapesTakeExactlyFourHexDigitsAndValidatePairs() throws {
        let decoded = try JSON.parseObject(#"{"s":"\u0000\u00Af\u20AC\ud83d\uDE03"}"#)
        #expect(decoded["s"] == .string("\0¯€😃"))
        for escape in [#"\u"#, #"\u00"#, #"\u+123"#, #"\u 123"#, #"\u0xyz"#, #"\uD800"#,
                       #"\uDC00"#, #"\uD800\u0000"#, #"\uD800\uD800"#] {
            #expect(throws: ZirmetoError.self, "\(escape)") { try JSON.parseObject(#"{"s":"\#(escape)"}"#) }
        }
    }

    @Test func quotingKeepsPlainUTF8AndEscapesEachSpecialByte() throws {
        let plain = "e\u{301}/東京😀\u{7f}\u{80}\u{2028}\u{2029}"
        #expect(JSON.string(plain).serialized().utf8.elementsEqual("\"\(plain)\"".utf8))
        for byte in Array(0...31) + [0x22, 0x5c] {
            let value = plain + String(Unicode.Scalar(byte)!)
            let encoded = JSON.string(value).serialized()
            let decoded = try JSON.parseObject(#"{"v":\#(encoded)}"#).string("v")
            #expect(decoded.utf8.elementsEqual(value.utf8))
        }
    }

    /** "é" precomposed and decomposed are canonically equivalent but different bytes: different keys to the format. */
    @Test func keysAndStringsCompareByTheirBytes() throws {
        let object = try JSON.parseObject("{\"\u{E9}\":1,\"e\u{301}\":2}")
        #expect(object.keys.count == 2)
        #expect(try object.number("\u{E9}") == 1)
        #expect(try object.number("e\u{301}") == 2)
        #expect(JSON.string("\u{E9}") != JSON.string("e\u{301}"))
        #expect(JSONObject([("\u{E9}", .int(1))]) != JSONObject([("e\u{301}", .int(1))]))
        #expect(JSONObject([("a", .int(1)), ("b", .int(2))]) == JSONObject([("b", .int(2)), ("a", .int(1))]))
    }
}
