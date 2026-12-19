import Foundation
import CoreGraphics
import Testing

struct RowScrollGeometryTests {
    let band = CGRect(x: 0, y: 100, width: 320, height: 600)

    @Test func measuredCorrectionEndsTheOldFullSwipeOscillation() throws {
        let below = CGRect(x: 0, y: 640, width: 320, height: 140)
        let above = below.offsetBy(dx: 0, dy: -600)
        #expect(above.minY < band.minY)
        #expect(above.offsetBy(dx: 0, dy: 600) == below)
        let correction = try #require(RowScrollGeometry.correction(for: below, within: band))
        #expect(correction == -80)
        let placed = below.offsetBy(dx: 0, dy: correction)
        #expect(RowScrollGeometry.correction(for: placed, within: band) == 0)
        #expect(placed.minY >= band.minY && placed.maxY <= band.maxY)
    }

    @Test func gesturesStayWithinTheClearBandAndConvergeInBothDirections() throws {
        let positions: [CGFloat] = [-800, 40, 100, 560, 640, 1600]
        for initialY in positions {
            var row = CGRect(x: 0, y: initialY, width: 320, height: 140)
            for _ in 0..<12 {
                let movement = try #require(RowScrollGeometry.correction(for: row, within: band))
                if movement == 0 { break }
                #expect(abs(movement) < band.height / 2)
                #expect(band.midY + movement > band.minY && band.midY + movement < band.maxY)
                row = row.offsetBy(dx: 0, dy: movement)
            }
            #expect(row.minY >= band.minY && row.maxY <= band.maxY)
        }
    }

    @Test func shortCorrectionsCrossTheDragThresholdWithoutHidingTheRow() throws {
        for row in [CGRect(x: 0, y: 86.3, width: 320, height: 140),
                    CGRect(x: 0, y: 573.7, width: 320, height: 140)] {
            let movement = try #require(RowScrollGeometry.correction(for: row, within: band))
            #expect(abs(movement) == 32)
            let placed = row.offsetBy(dx: 0, dy: movement)
            #expect(placed.minY >= band.minY && placed.maxY <= band.maxY)
            #expect(RowScrollGeometry.correction(for: placed, within: band) == 0)
        }
        let almostFull = CGRect(x: 0, y: 99, width: 320, height: 596)
        let movement = try #require(RowScrollGeometry.correction(for: almostFull, within: band))
        #expect(movement == 4, "Never overshoot the spare clearance")
        #expect(RowScrollGeometry.correction(for: almostFull.offsetBy(dx: 0, dy: movement), within: band) == 0)
    }

    @Test func impossibleGeometryFailsRatherThanDroppingTheClearanceRequirement() {
        let validCard = CGRect(x: 0, y: 200, width: 320, height: 120)
        let validControl = CGRect(x: 240, y: 240, width: 60, height: 28)
        let nanRect = CGRect(x: 0, y: CGFloat.nan, width: 100, height: 40)
        #expect(RowScrollGeometry.correction(for: .zero, within: band) == nil)
        #expect(RowScrollGeometry.correction(for: band, within: .zero) == nil)
        #expect(RowScrollGeometry.correction(for: band.insetBy(dx: 0, dy: -1), within: band) == nil)
        #expect(RowScrollGeometry.correction(for: .zero, control: validControl, within: band) == nil)
        #expect(RowScrollGeometry.correction(for: validCard, control: .zero, within: band) == nil)
        #expect(RowScrollGeometry.correction(for: .null, control: validControl, within: band) == nil)
        #expect(RowScrollGeometry.correction(for: validCard, control: .infinite, within: band) == nil)
        #expect(RowScrollGeometry.correction(for: nanRect, control: validControl, within: band) == nil)
        #expect(RowScrollGeometry.correction(for: validCard, control: validControl, within: .zero) == nil)
    }

    @Test func subpixelSnapshotNoiseDoesNotCauseAnotherGesture() {
        let row = CGRect(x: 0, y: band.minY - 0.00001, width: 320, height: band.height)
        #expect(RowScrollGeometry.correction(for: row, within: band) == 0)
    }

    @Test func sheetSwitchAboveViewportAndCardBelowSaveBothRecoverWithoutOvershoot() throws {
        let sheetBand = CGRect(x: 162, y: 120, width: 700, height: 520)

        let aboveScreenCard = CGRect(x: 186, y: -43.5, width: 652, height: 140)
        let aboveScreenSwitch = CGRect(x: 711.0, y: -43.5, width: 63.0, height: 28.0)
        let down = try #require(RowScrollGeometry.correction(for: aboveScreenCard, control: aboveScreenSwitch, within: sheetBand))
        #expect(down > 0)
        #expect(down == 163.5)
        let recoveredCard = aboveScreenCard.offsetBy(dx: 0, dy: down)
        let recoveredSwitch = aboveScreenSwitch.offsetBy(dx: 0, dy: down)
        #expect(recoveredSwitch.minY >= sheetBand.minY && recoveredSwitch.maxY <= sheetBand.maxY)
        #expect(recoveredCard.maxY <= sheetBand.maxY)
        #expect(RowScrollGeometry.correction(for: recoveredCard, control: recoveredSwitch, within: sheetBand) == 0)

        let partiallyHiddenBelowSave = CGRect(x: 186, y: 580, width: 652, height: 140)
        let switchInCard = CGRect(x: 711, y: 600, width: 63, height: 28)
        let up = try #require(RowScrollGeometry.correction(for: partiallyHiddenBelowSave, control: switchInCard, within: sheetBand))
        #expect(up < 0)
        #expect(up == -80)
        let clearedCard = partiallyHiddenBelowSave.offsetBy(dx: 0, dy: up)
        let clearedSwitch = switchInCard.offsetBy(dx: 0, dy: up)
        #expect(clearedCard.minY >= sheetBand.minY && clearedCard.maxY <= sheetBand.maxY)
        #expect(clearedSwitch.minY >= sheetBand.minY && clearedSwitch.maxY <= sheetBand.maxY)
        #expect(RowScrollGeometry.correction(for: clearedCard, control: clearedSwitch, within: sheetBand) == 0)
    }

    @Test func oversizedCardStillClearsSaveAndFailsWhenRequiredSpanCannotFit() throws {
        let sheetBand = CGRect(x: 162, y: 120, width: 700, height: 520)

        // Card exceeds the viewport height; switch is already visible, but card bottom sits below Save.
        let oversizedCard = CGRect(x: 186, y: 80, width: 652, height: 620)
        let visibleSwitch = CGRect(x: 711, y: 360, width: 63, height: 28)
        #expect(RowScrollGeometry.correction(for: oversizedCard, within: sheetBand) == nil)
        #expect(RowScrollGeometry.correction(for: visibleSwitch, within: sheetBand) == 0)
        let up = try #require(RowScrollGeometry.correction(for: oversizedCard, control: visibleSwitch, within: sheetBand))
        #expect(up == -60)
        let placedCard = oversizedCard.offsetBy(dx: 0, dy: up)
        let placedSwitch = visibleSwitch.offsetBy(dx: 0, dy: up)
        #expect(placedSwitch.minY >= sheetBand.minY && placedSwitch.maxY <= sheetBand.maxY)
        #expect(placedCard.maxY <= sheetBand.maxY)
        #expect(RowScrollGeometry.correction(for: placedCard, control: placedSwitch, within: sheetBand) == 0)

        // Required span from switch top (200) to card bottom (780) is 580 pt, taller than the 520 pt band.
        let unplaceableCard = CGRect(x: 186, y: 80, width: 652, height: 700)
        let highSwitch = CGRect(x: 711, y: 200, width: 63, height: 28)
        #expect(RowScrollGeometry.correction(for: unplaceableCard, control: highSwitch, within: sheetBand) == nil)
    }
}
