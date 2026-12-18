import Foundation

/// The style requested from a decoder that supports both modes. A missing
/// value on saved words means unknown, even when the engine was Cohere.
public enum TranscriptStyle: String, Codable, Hashable, CaseIterable, Sendable {
    case clean
    case verbatim
}

/// D127. Resolve the old default and body bindings *before* changing a
/// descriptor. Keys compare as UTF-8 bytes, like the rest of the format.
package enum TranscriptStyleIndex {
    private static let library = "codemyriad.io"
    private static let shared = "gocassini.com"
    private static let bindings = "transcriptStylePayloads"
    private static let styles = "transcriptStyles"

    private static func native(_ x: JSONObject) -> JSONObject? {
        guard let domain = x[library]?.object, case .number("1")? = domain["schema"] else { return nil }
        return domain
    }

    private static func valid(_ digest: String?) -> Bool {
        guard let digest, digest.utf8.count == 64 else { return false }
        return digest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func payloads(_ manifest: JSONObject) -> JSONObject {
        var result = JSONObject()
        for variant in manifest["transcripts"]?.array ?? [] {
            guard let item = variant.object, let id = item["id"]?.string else { continue }
            result[id] = item["payloadRef"]?.object?["sha256"] ?? .null
        }
        return result
    }

    package static func read(x: JSONObject, defaultID: String?, payloads: JSONObject,
                             allTimedBodiesEmpty: Bool = false,
                             preservingAlternates: Bool = false) -> [Data: TranscriptStyle] {
        let local = native(x)
        // D12. Unfinished empty files show no styles. When adding a version,
        // preserve bound alternates but never revive the unfinished default,
        // even if the new result has the same digest.
        let unfinished = allTimedBodiesEmpty && x[library] != nil &&
            local?["meeting"]?.object?["transcript"]?.object?["status"]?.string != "done"
        if unfinished && (!preservingAlternates || local == nil) { return [:] }
        let details = local?["meeting"]?.object?["recordingDetails"]?.object
        let portable = x[shared]?.object
        let useShared = details?["writingDown"] == nil && portable?[bindings] != nil
        guard let domain = useShared ? portable : local else { return [:] }
        let writing = (useShared ? domain["recordingDetails"]?.object : details)?["writingDown"]?.object
        let bound = allTimedBodiesEmpty || useShared || domain.has(bindings) || writing?["transcriptId"] != nil
        var result = [Data: TranscriptStyle]()
        for (id, value) in payloads.pairs {
            guard valid(value.string) else { continue }
            let current = sameBytes(id, defaultID)
            if unfinished && current { continue }
            if bound {
                guard sameBytes(domain[bindings]?.object?[id]?.string, value.string),
                      !current || sameBytes(writing?["transcriptId"]?.string, id) else { continue }
            }
            let raw = current ? writing?["transcriptStyle"] : domain[styles]?.object?[id]
            result[Data(id.utf8)] = raw?.string.flatMap(TranscriptStyle.init(rawValue:))
        }
        return result
    }

    /// An iOS note has no complete Library write-down. Keep using the shared
    /// extension until a native writer has supplied the actual recording facts.
    package static func write(_ known: [Data: TranscriptStyle], x: inout JSONObject,
                              defaultID: String, payloads: JSONObject, completedEmpty: Bool = false) {
        let local = native(x)
        let nativeDetails = local?["meeting"]?.object?["recordingDetails"]
        let useLocal = nativeDetails?.object?["writingDown"] != nil
        let blocked = !useLocal && x.has(shared) && x[shared]?.object == nil
        let selected = useLocal ? nativeDetails : x[shared]?.object?["recordingDetails"]
        let writing = selected?.object?["writingDown"]
        let canWriteDefault = !blocked && (selected == nil || selected?.object != nil) &&
            (writing == nil || writing?.object != nil)
        var hashes = JSONObject(), values = JSONObject()
        for (id, value) in payloads.pairs {
            guard let style = known[Data(id.utf8)], valid(value.string) else { continue }
            if sameBytes(id, defaultID), !canWriteDefault { continue }
            // An opaque shared namespace cannot receive new facts. Prune stale
            // legacy claims while retaining unaffected alternates.
            if blocked, local?[styles]?.object?[id]?.string != style.rawValue { continue }
            hashes[id] = value
            values[id] = .string(style.rawValue)
        }
        for key in [library, shared] {
            let isLocal = key == library
            if isLocal && local == nil { continue } // preserve unknown schemas opaquely
            if x[key] != nil && x[key]?.object == nil { continue }
            let target = (useLocal || blocked) == isLocal
            var domain = x[key]?.object ?? JSONObject()
            domain[styles] = target && !values.pairs.isEmpty && payloads.pairs.count > 1 ? .object(values) : nil
            let writeHashes = target && !hashes.pairs.isEmpty && (!blocked || domain.has(bindings))
            domain[bindings] = writeHashes ? .object(hashes) : nil
            let originalDetails = (isLocal ? domain["meeting"]?.object : domain)?["recordingDetails"]
            var details = originalDetails?.object ?? JSONObject()
            var writing = details["writingDown"]?.object ?? JSONObject()
            let current = target ? values[defaultID] : nil
            if originalDetails == nil || originalDetails?.object != nil,
               details["writingDown"] == nil || details["writingDown"]?.object != nil,
               current != nil || writing.has("transcriptStyle") || writing.has("transcriptId") {
                writing["transcriptId"] = current == nil ? nil : .string(defaultID)
                writing["transcriptStyle"] = current
                details["writingDown"] = writing.pairs.isEmpty ? nil : .object(writing)
                let updated: JSON? = details.pairs.isEmpty ? nil : .object(details)
                if isLocal {
                    var meeting = domain["meeting"]?.object ?? JSONObject()
                    meeting["recordingDetails"] = updated
                    domain["meeting"] = .object(meeting)
                } else {
                    domain["recordingDetails"] = updated
                }
            }
            if !domain.pairs.isEmpty { x[key] = .object(domain) }
            else if x[key]?.object != nil { x[key] = nil }
        }
        // Only a newly bound default proves completion. Resolve the old styles
        // first so a failed run with the same empty digest cannot come back.
        if completedEmpty, values[defaultID] != nil, var domain = native(x),
           var meeting = domain["meeting"]?.object, var transcript = meeting["transcript"]?.object,
           let status = transcript["status"]?.string, ["none", "queued", "running", "failed", "damaged"].contains(status) {
            transcript["status"] = .string("done")
            meeting["transcript"] = .object(transcript)
            meeting["error"] = .null
            meeting["etaMinutes"] = .null
            domain["meeting"] = .object(meeting)
            x[library] = .object(domain)
        }
    }
}

extension ZirmetoDocument {
    package var transcriptStyles: [Data: TranscriptStyle] { transcriptStyles(preservingAlternates: false) }

    func transcriptStyles(preservingAlternates: Bool) -> [Data: TranscriptStyle] {
        guard let manifest, let x = manifest["x"]?.object else { return [:] }
        let timed = variants.filter { $0.descriptor["format"] == .string(Transcript.format) }
        let empty = !timed.isEmpty && timed.allSatisfy { $0.transcript?.words.isEmpty == true }
        if empty && state != .ok { return [:] }
        return TranscriptStyleIndex.read(x: x, defaultID: defaultId, payloads: TranscriptStyleIndex.payloads(manifest),
                                         allTimedBodiesEmpty: empty, preservingAlternates: preservingAlternates)
    }
}
