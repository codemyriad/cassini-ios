import Foundation
import CoreGraphics

/// Test-only geometry, shared with the UI target. Positive movement drags content down.
enum RowScrollGeometry {
    private static func isValid(_ rect: CGRect) -> Bool {
        !rect.isNull && !rect.isInfinite && !rect.isEmpty
            && rect.size.width > 0 && rect.size.height > 0
            && rect.minX.isFinite && rect.maxX.isFinite
            && rect.minY.isFinite && rect.maxY.isFinite
    }

    static func correction(for row: CGRect, within clear: CGRect) -> CGFloat? {
        guard isValid(row), isValid(clear), clear.height > 2,
              row.height <= clear.height else { return nil }
        // The UI caller already leaves an eight-point buffer around the actual bars.
        let epsilon: CGFloat = 0.25
        let overflow: CGFloat
        if row.minY < clear.minY - epsilon { overflow = clear.minY - row.minY }
        else if row.maxY > clear.maxY + epsilon { overflow = clear.maxY - row.maxY }
        else { return 0 }
        let limit = clear.height / 2 - 1
        // A tiny drag can be recognized as a row tap. Overshoot by at most the
        // spare clearance, so crossing the drag threshold cannot hide the row.
        let minimumDrag = min(32, clear.height - row.height)
        let magnitude = min(limit, max(abs(overflow), minimumDrag))
        return overflow < 0 ? -magnitude : magnitude
    }

    /// Clearance for a card and its interactive control. Keeps the whole card and control inside
    /// `clear` when they fit; if an oversized card exceeds `clear`, keeps the control clear at
    /// both edges and the card's bottom clear of the bottom bar.
    static func correction(for card: CGRect, control: CGRect, within clear: CGRect) -> CGFloat? {
        guard isValid(card), isValid(control), isValid(clear) else { return nil }
        if let whole = correction(for: card.union(control), within: clear) {
            return whole
        }
        let requiredSpan = CGRect(
            x: control.minX,
            y: control.minY,
            width: control.width,
            height: max(control.maxY, card.maxY) - control.minY
        )
        return correction(for: requiredSpan, within: clear)
    }
}
