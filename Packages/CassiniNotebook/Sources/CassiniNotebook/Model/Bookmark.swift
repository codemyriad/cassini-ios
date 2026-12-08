import Foundation

/// A marked moment of a note (`D116`, portable in `.opus` `x["codemyriad.io"].meeting.moments`).
public struct Bookmark: Identifiable, Hashable, Sendable {
    public var id: UUID
    public var time: Double
    /// The words the user gave the moment; nil for a moment marked without any, which the screen names from the
    /// transcript or timestamp.
    public var label: String?
    /// The exact `id` string read from a portable `.opus` moment, when present; nil for moments created locally
    /// or read without an `id` (on write, `id.uuidString.lowercased()` is emitted).
    public var portableID: String?
    /// Compact JSON object string holding unknown fields on a portable `.opus` moment (preserved on round-trip).
    public var extraFieldsJSON: String?

    /// Integer millisecond timestamp (`atMs`, >= 0) for the shared `D116` contract.
    public var atMs: Int64 { Int64((max(0, time) * 1000).rounded()) }

    /// Non-empty string `id` to emit in `.opus` `x["codemyriad.io"].meeting.moments`.
    public var resolvedPortableID: String {
        if let portableID, !portableID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return portableID
        }
        return id.uuidString.lowercased()
    }

    public init(id: UUID = UUID(), time: Double, label: String? = nil,
                portableID: String? = nil, extraFieldsJSON: String? = nil) {
        self.id = id
        self.time = max(0, time)
        self.label = Self.normalizedLabel(label)
        self.portableID = portableID
        self.extraFieldsJSON = extraFieldsJSON
    }

    public init(id: UUID = UUID(), atMs: Int64, label: String? = nil,
                portableID: String? = nil, extraFieldsJSON: String? = nil) {
        self.id = id
        self.time = Double(max(0, atMs)) / 1000.0
        self.label = Self.normalizedLabel(label)
        self.portableID = portableID
        self.extraFieldsJSON = extraFieldsJSON
    }
}

extension Bookmark: Codable {
    private enum CodingKeys: String, CodingKey { case id, time, label, portableID, extraFieldsJSON }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        time = max(0, try c.decode(Double.self, forKey: .time))
        label = Self.normalizedLabel(try c.decodeIfPresent(String.self, forKey: .label))
        portableID = try c.decodeIfPresent(String.self, forKey: .portableID)
        extraFieldsJSON = try c.decodeIfPresent(String.self, forKey: .extraFieldsJSON)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(time, forKey: .time)
        // Builds from before unlabelled moments require a label; they get the English default, which this build
        // reads back as no label.
        try c.encode(label ?? Self.legacyDefault, forKey: .label)
        try c.encodeIfPresent(portableID, forKey: .portableID)
        try c.encodeIfPresent(extraFieldsJSON, forKey: .extraFieldsJSON)
    }

    static let legacyDefault = "Marked moment"

    /// Normalizes a moment label per `D116`: trims whitespace-only strings and strips legacy iOS defaults
    /// (`"Marked moment"`, `"Moment at 0:04"`, `"Moment at 1:02:03"`).
    public static func normalizedLabel(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isLegacyDefault(trimmed) else { return nil }
        return raw
    }

    /// Earlier builds stored the English default label ("Marked moment", "Moment at 1:05") on every bookmark.
    static func isLegacyDefault(_ label: String) -> Bool {
        label == legacyDefault || label.wholeMatch(of: /Moment at (\d+:)?\d{1,2}:\d{2}/) != nil
    }
}
