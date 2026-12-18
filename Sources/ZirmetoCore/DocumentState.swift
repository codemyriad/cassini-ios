import CryptoKit
import Foundation

/**
 * What a reader concluded about a file. The raw value is the state name of SPEC.md "Trust and integrity";
 * [unreadable] is reported only by [ZirmetoDocument.readChecked], for a file that could not be opened or read.
 */
public enum DocumentState: String, Codable, CaseIterable, Hashable, Sendable {
    case plainAudio = "plain-audio"
    case unknownFormat = "unknown-cassini-format"
    case invalidMetadata = "invalid-cassini-metadata"
    case unverified
    case staleAudio = "stale-audio"
    case ok
    case unreadable

    public var code: String { rawValue }
}

extension ZirmetoDocument {
    /**
     * [read], except that a file that cannot be opened or read is [DocumentState.unreadable], with the error in
     * [warnings], instead of plain audio. A read error later in the audio leaves the document unverified, as in [read].
     */
    public static func readChecked(_ url: URL, verify: Bool = true) -> ZirmetoDocument {
        read(verify: verify, reportsIOErrors: true) { try FileSource(url) }
    }

    /// An upgraded import must still be the exact file originally copied, including
    /// its private metadata. Hash the bytes of the reader's full verification pass.
    package static func readOriginal(_ url: URL, sha256: String) -> ZirmetoDocument? {
        var header: FingerprintedSource?, source: FingerprintedSource?
        let document = read(verify: true, reportsIOErrors: true) {
            let opened = try FingerprintedSource(url, header: header)
            if header == nil { header = opened }
            source = opened
            return opened
        }
        guard document.state == .ok, let source, source.matchesHeader,
              OggOpus.hex(Array(source.digest.finalize())) == sha256 else { return nil }
        return document
    }

    private final class FingerprintedSource: ByteSource {
        let file: FileSource
        let header: FingerprintedSource?
        var bytes = 0
        var matchesHeader = false
        var digest = SHA256()
        init(_ url: URL, header: FingerprintedSource?) throws {
            file = try FileSource(url)
            self.header = header
        }
        func read(into buffer: UnsafeMutablePointer<UInt8>, count: Int) throws -> Int {
            let read = try file.read(into: buffer, count: count)
            guard read > 0 else { return read }
            digest.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: read))
            bytes += read
            // The reader opens the file again to scan its audio. Reject a replacement
            // between opens even when it has identical audio and different private tags.
            if let header, bytes == header.bytes {
                let prefix = digest
                matchesHeader = prefix.finalize() == header.digest.finalize()
            }
            return read
        }
    }

    /// Reads and verifies only the comment envelope and manifest payload. Transcript descriptors are
    /// retained, but no transcript body is decompressed or parsed and audio is never scanned. A valid
    /// result is `.unverified`; IO errors remain `.unreadable`, distinct from invalid/unknown metadata.
    public static func readMetadataChecked(_ url: URL) -> ZirmetoDocument {
        read(verify: false, reportsIOErrors: true, decodeTranscripts: false) { try FileSource(url) }
    }
}

extension ZirmetoDocument {
    /**
     * Whether the Ogg Opus file at [url] names itself Zirmeto, with either portable format marker (Android
     * `AudioFiles.isZirmeto`); nil when its headers or comments do not parse, the comment header too large included.
     * Only the headers are read. Throws when the file cannot be opened or read.
     */
    public static func namesZirmetoFormat(_ url: URL) throws -> Bool? {
        let tags: [UInt8]
        do {
            tags = try OggOpus.headers(FileSource(url)).tags
        } catch is OggOpus.HeaderTooLarge {
            return nil
        } catch is ZirmetoError {
            return nil
        }
        guard let comments = try? rawComments(tags) else { return nil }
        return comments.contains {
            let name = tagName($0)
            return sameBytes(name, currentPrefix + "FORMAT") || sameBytes(name, legacyPrefix + "FORMAT")
        }
    }
}
