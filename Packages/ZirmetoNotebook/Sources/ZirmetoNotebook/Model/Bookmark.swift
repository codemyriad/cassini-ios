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

    /// Maximum portable millisecond timestamp (`2^53 - 1`, shared JSON safe-integer schema ceiling).
    public static let maxAtMs: Int64 = 9_007_199_254_740_991

    /// Converts seconds to a bounded, non-negative integer millisecond timestamp without trapping on non-finite or overflow values.
    public static func milliseconds(from seconds: Double) -> Int64 {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        let scaled = (seconds * 1000).rounded()
        guard scaled.isFinite, scaled >= 0 else { return 0 }
        if scaled >= Double(maxAtMs) { return maxAtMs }
        return Int64(scaled)
    }

    /// Integer millisecond timestamp (`atMs`, `0...maxAtMs`) for the shared `D116` contract.
    public var atMs: Int64 { Self.milliseconds(from: time) }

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
        self.time = time.isFinite ? max(0, time) : 0
        self.label = Self.normalizedLabel(label)
        self.portableID = portableID
        self.extraFieldsJSON = extraFieldsJSON
    }

    public init(id: UUID = UUID(), atMs: Int64, label: String? = nil,
                portableID: String? = nil, extraFieldsJSON: String? = nil) {
        self.id = id
        let clamped = min(max(0, atMs), Self.maxAtMs)
        self.time = Double(clamped) / 1000.0
        self.label = Self.normalizedLabel(label)
        self.portableID = portableID
        self.extraFieldsJSON = extraFieldsJSON
    }

    /// Merges portable moments from an imported document with pre-existing local bookmarks during D116 upgrade.
    /// Keeps all imported moments (preserving portable IDs and unknown fields) and retains every local bookmark
    /// that is not a duplicate by id or within the 1 s dedupe window, sorted ascending by `atMs`.
    /// When collapsing two moments with distinct nonempty labels, both annotations are preserved.
    public static func merged(imported: [Bookmark], local: [Bookmark]) -> [Bookmark] {
        var result: [Bookmark] = []
        for moment in imported.sorted(by: { $0.atMs < $1.atMs }) {
            if let index = result.firstIndex(where: {
                $0.id == moment.id || $0.resolvedPortableID == moment.resolvedPortableID
                    || abs($0.atMs - moment.atMs) < Note.momentDedupeWindowMs
            }) {
                result[index].label = Self.mergedLabel(result[index].label, with: moment.label)
                continue
            }
            result.append(moment)
        }
        for bookmark in local.sorted(by: { $0.atMs < $1.atMs }) {
            if let index = result.firstIndex(where: {
                $0.id == bookmark.id || $0.resolvedPortableID == bookmark.resolvedPortableID
                    || abs($0.atMs - bookmark.atMs) < Note.momentDedupeWindowMs
            }) {
                result[index].label = Self.mergedLabel(result[index].label, with: bookmark.label)
                continue
            }
            result.append(bookmark)
        }
        return result.sorted { $0.atMs < $1.atMs }
    }

    /// Combines two moment labels when collapsing conflicting moments, preserving both distinct annotations
    /// without duplicating identical text.
    public static func mergedLabel(_ existing: String?, with incoming: String?) -> String? {
        let first = Self.normalizedLabel(existing)
        let second = Self.normalizedLabel(incoming)
        switch (first, second) {
        case (nil, nil):
            return nil
        case (let label?, nil), (nil, let label?):
            return label
        case (let first?, let second?):
            let existingParts = first
                .components(separatedBy: " · ")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let incomingParts = second
                .components(separatedBy: " · ")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            var seen = Set(existingParts)
            var additions: [String] = []
            for part in incomingParts where seen.insert(part).inserted {
                additions.append(part)
            }
            guard !additions.isEmpty else { return first }
            let base = first.trimmingCharacters(in: .whitespacesAndNewlines)
            return ([base] + additions).joined(separator: " · ")
        }
    }
}

extension Bookmark: Codable {
    private enum CodingKeys: String, CodingKey { case id, time, label, portableID, extraFieldsJSON }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        let decodedTime = try c.decode(Double.self, forKey: .time)
        time = decodedTime.isFinite ? max(0, decodedTime) : 0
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
