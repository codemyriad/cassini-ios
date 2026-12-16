import Foundation

extension Note {
    /// D116 dedupe window in milliseconds (1 second).
    public static let momentDedupeWindowMs: Int64 = 1000

    /// Marks a moment, unless one is already within a second (`< 1000 ms`) of it; bookmarks stay in ascending `atMs` order.
    /// The caller makes the id, so a note edit that adds a bookmark gives the same bookmark each time it runs.
    @discardableResult
    public mutating func addBookmark(at time: Double, id: UUID) -> Bool {
        let clampedTime = time.isFinite ? max(0, time) : 0
        let candidateMs = Bookmark.milliseconds(from: clampedTime)
        guard !bookmarks.contains(where: { abs($0.atMs - candidateMs) < Self.momentDedupeWindowMs }) else { return false }
        bookmarks.append(Bookmark(id: id, time: min(clampedTime, max(duration, clampedTime))))
        bookmarks.sort { $0.atMs < $1.atMs }
        return true
    }

    /// Marks a moment at an integer millisecond offset (`D116`), applying the 1 s dedupe window and ascending `atMs` sort.
    @discardableResult
    public mutating func addBookmark(atMs: Int64, id: UUID, label: String? = nil,
                                     portableID: String? = nil, extraFieldsJSON: String? = nil) -> Bool {
        let clamped = min(max(0, atMs), Bookmark.maxAtMs)
        guard !bookmarks.contains(where: { abs($0.atMs - clamped) < Self.momentDedupeWindowMs }) else { return false }
        bookmarks.append(Bookmark(id: id, atMs: clamped, label: label,
                                  portableID: portableID, extraFieldsJSON: extraFieldsJSON))
        bookmarks.sort { $0.atMs < $1.atMs }
        return true
    }

    /// Removes the bookmark; an unknown id changes nothing.
    public mutating func removeBookmark(_ id: UUID) {
        bookmarks.removeAll { $0.id == id }
    }
}
