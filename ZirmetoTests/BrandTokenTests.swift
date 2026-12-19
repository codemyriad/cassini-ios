import SwiftUI
import Testing
import CryptoKit
import ZirmetoNotebook
@testable import Zirmeto

@MainActor @Suite struct BrandTokenTests {
    private struct Pin: Decodable { let repository: String; let commit: String; let path: String; let sha256: String; let files: [String: String] }
    private struct Value: Decodable { let light: String; let dark: String; let status: String }
    private struct Sheet: Decodable { let tokens: [String: Value]; let derived: [String: Value] }

    @Test func speakerAndAvatarRolesUseTheDecidedSixPlusStonePalette() {
        for scheme in [ColorScheme.light, .dark] {
            for ordinal in 0..<13 {
                let slot = ordinal % 6 + 1
                let expected = ZirmetoTokens.color(ZirmetoTokens.Role(rawValue: "speaker-\(slot)")!)
                let wash = ZirmetoTokens.color(ZirmetoTokens.Role(rawValue: "avatar-\(slot)")!)
                for (actual, reference) in [(SpeakerAvatar(name: "Mira", tint: SpeakerTint.named(ordinal)).tint, expected),
                                            (SpeakerAvatar(name: "Mira", tint: SpeakerTint.named(ordinal)).wash, wash),
                                            (SpeakerAvatar(name: "Speaker 2", tint: SpeakerTint.stone).tint, ZirmetoTokens.color(.speaker0)),
                                            (SpeakerAvatar(name: "Speaker 2", tint: SpeakerTint.stone).wash, ZirmetoTokens.color(.avatar0))] {
                    let a = ContrastTests.resolved(actual, scheme), b = ContrastTests.resolved(reference, scheme)
                    #expect(a.red == b.red && a.green == b.green && a.blue == b.blue && a.opacity == b.opacity)
                }
            }
        }
    }

    @Test func forcedDarkRecordingUsesOnlyTheDarkBrandRolesInEitherAppearance() {
        let pairs: [(Color, ZirmetoTokens.Role)] = [(.recordingBackground, .ground), (.recordingText, .ink),
            (.recordingSecondary, .ink2), (.recordingLine, .line),
            (.recordingAccent, .recordInk), (RecordingActivityColors.background, .ground),
            (RecordingActivityColors.secondary, .ink2)]
        for scheme in [ColorScheme.light, .dark] {
            let wash = ZirmetoTokens.color(.ink, forcedDark: true).opacity(0.1)
            #expect(ContrastTests.resolved(Color.recordingButtonWash, scheme) == ContrastTests.resolved(wash, scheme))
            #expect(ContrastTests.resolved(RecordingActivityColors.button, scheme) == ContrastTests.resolved(wash, scheme))
            // L-08: the night ground is the canonical dark ground #110C08 in both appearances.
            let ground = ContrastTests.resolved(Color.recordingBackground, scheme)
            #expect(Int((ground.red * 255).rounded()) == 0x11 && Int((ground.green * 255).rounded()) == 0x0C
                && Int((ground.blue * 255).rounded()) == 0x08)
            for (color, role) in pairs {
                let actual = ContrastTests.resolved(color, scheme)
                let expected = ContrastTests.resolved(ZirmetoTokens.color(role), .dark)
                #expect(actual.red == expected.red && actual.green == expected.green
                    && actual.blue == expected.blue && actual.opacity == expected.opacity)
            }
        }
    }


    @Test func derivedRestingCardAndNeutralPillsUseTheDecidedRoles() throws {
        let file = try #require(ZirmetoTokens.bundle.url(forResource: "tokens", withExtension: "json"))
        let sheet = try JSONDecoder().decode(Sheet.self, from: Data(contentsOf: file))
        #expect(Set(sheet.derived.keys) == ["card-rest"])
        let card = try #require(sheet.derived["card-rest"])
        #expect(card.status == "decided")
        for (scheme, hex) in [(ColorScheme.light, card.light), (.dark, card.dark)] {
            let actual = ContrastTests.resolved(Color.cardRest, scheme)
            let raw = Array(hex.dropFirst())
            let bytes = try stride(from: 0, to: raw.count, by: 2).map { offset in
                try #require(UInt8(String(raw[offset..<(offset + 2)]), radix: 16))
            }
            for (component, byte) in zip([actual.red, actual.green, actual.blue], bytes) {
                #expect(abs(Double(component) - Double(byte) / 255) < 0.0001)
            }
            #expect(actual.opacity == 1)
            for status in [LibraryRow.Status.transcribing, .queued, .audioOnly] {
                let pill = PhoneStatusBadgeView(status: status).colors
                #expect(ContrastTests.resolved(pill.tint, scheme) == ContrastTests.resolved(Color.ink.opacity(0.1), scheme))
                #expect(ContrastTests.contrast(pill.ink, on: [Color.cardRest, pill.tint], scheme) >= 4.5)
            }
            let outline = PhoneStatusBadgeView(status: .newerFormat).colors
            #expect(ContrastTests.resolved(outline.tint, scheme).opacity == 0)
            #expect(ContrastTests.resolved(outline.ink, scheme) == ContrastTests.resolved(Color.ink2, scheme))
            for status in [LibraryRow.Status.failed, .unplayable, .unreadable] {
                let problem = PhoneStatusBadgeView(status: status).colors
                #expect(ContrastTests.resolved(problem.ink, scheme) == ContrastTests.resolved(Color.error, scheme))
                #expect(ContrastTests.resolved(problem.tint, scheme) == ContrastTests.resolved(Color.errorTint, scheme))
            }
        }
    }

    @Test func systemAccentAssetMatchesThePinnedRoleInBothModes() {
        for scheme in [ColorScheme.light, .dark] {
            let asset = ContrastTests.resolved(Color("AccentColor", bundle: ZirmetoTokens.bundle), scheme)
            let role = ContrastTests.resolved(ZirmetoTokens.color(.accent), scheme)
            #expect(abs(asset.red - role.red) < 0.0001 && abs(asset.green - role.green) < 0.0001
                && abs(asset.blue - role.blue) < 0.0001 && asset.opacity == role.opacity)
        }
    }

    @Test func darkSheetsUseSidebarGnomeGroundAndRaisedSurfacesWhilePreservingLightMode() {
        #expect(ContrastTests.resolved(.sheetGround, .dark) == ContrastTests.resolved(.sidebarGnome, .dark))
        #expect(ContrastTests.resolved(.sheetPresentationGround, .dark) == ContrastTests.resolved(.sidebarGnome, .dark))
        #expect(ContrastTests.resolved(.sheetChip, .dark) == ContrastTests.resolved(.raised, .dark))
        #expect(ContrastTests.resolved(.sheetWell, .dark) == ContrastTests.resolved(.raised, .dark))

        // Exact dark hex values from D-1562 / D-1569: #1B1612 sheet ground, #27211C raised cards/fields/rows, #211B16 iPad sidebar.
        let darkGround = ContrastTests.resolved(.sheetGround, .dark)
        #expect(Int((darkGround.red * 255).rounded()) == 0x1B && Int((darkGround.green * 255).rounded()) == 0x16
            && Int((darkGround.blue * 255).rounded()) == 0x12)
        let darkRaised = ContrastTests.resolved(.raised, .dark)
        #expect(Int((darkRaised.red * 255).rounded()) == 0x27 && Int((darkRaised.green * 255).rounded()) == 0x21
            && Int((darkRaised.blue * 255).rounded()) == 0x1C)
        let darkSidebar = ContrastTests.resolved(.sidebar, .dark)
        #expect(Int((darkSidebar.red * 255).rounded()) == 0x21 && Int((darkSidebar.green * 255).rounded()) == 0x1B
            && Int((darkSidebar.blue * 255).rounded()) == 0x16)

        // Light mode does not change.
        #expect(ContrastTests.resolved(.sheetGround, .light) == ContrastTests.resolved(.ground, .light))
        #expect(ContrastTests.resolved(.sheetPresentationGround, .light) == ContrastTests.resolved(.raised, .light))
        #expect(ContrastTests.resolved(.sheetChip, .light) == ContrastTests.resolved(Color.sunken.opacity(0.6), .light))
        #expect(ContrastTests.resolved(.sheetWell, .light) == ContrastTests.resolved(.sunken, .light))
    }

    @Test func vendoredFileMatchesItsPinAndEveryActiveRoleInBothModes() throws {
        let bundle = ZirmetoTokens.bundle
        let file = try #require(bundle.url(forResource: "tokens", withExtension: "json"))
        let data = try Data(contentsOf: file)
        let pinURL = try #require(bundle.url(forResource: "UPSTREAM", withExtension: "json"))
        let pin = try JSONDecoder().decode(Pin.self, from: Data(contentsOf: pinURL))
        #expect(pin.repository == "https://github.com/codemyriad/cassini-ux")
        #expect(pin.path == "brand/tokens.json")
        #expect(pin.commit == "05e4681ce97847acadee9af256edca8b8d791a09")
        #expect(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == pin.sha256)
        let markURL = try #require(bundle.url(forResource: "saturn-nav", withExtension: "svg"))
        let mark = try Data(contentsOf: markURL)
        #expect(SHA256.hash(data: mark).map { String(format: "%02x", $0) }.joined() == pin.files["brand/mark/saturn-nav.svg"])
        #expect(UIImage(named: "SaturnNav", in: bundle, compatibleWith: nil) != nil)
        #expect(UIImage(named: "Pinecone", in: bundle, compatibleWith: nil)?.renderingMode == .alwaysTemplate)
        let sheet = try JSONDecoder().decode(Sheet.self, from: data)
        let active = sheet.tokens.filter { $0.value.status == "decided" }
        #expect(active.count == 55 && active.count == sheet.tokens.count, "All 55 pinned roles are decided")
        #expect(Set(ZirmetoTokens.Role.allCases.map(\.rawValue)) == Set(active.keys), "No missing or extra decided roles")
        // These two desktop roles are generated/tested but unused by iOS/iPadOS, by name, never a wildcard.
        let desktopUnused: Set<ZirmetoTokens.Role> = [.sidebarMac, .fieldLine]
        #expect(desktopUnused.count == 2 && desktopUnused.allSatisfy { active[$0.rawValue] != nil })
        for role in ZirmetoTokens.Role.allCases {
            let value = try #require(active[role.rawValue])
            for (scheme, hex) in [(ColorScheme.light, value.light), (.dark, value.dark)] {
                let color = ContrastTests.resolved(ZirmetoTokens.color(role), scheme)
                let components = [color.red, color.green, color.blue, color.opacity]
                let raw = Array(hex.dropFirst())
                var bytes: [UInt8] = []
                for i in stride(from: 0, to: raw.count, by: 2) {
                    bytes.append(try #require(UInt8(String(raw[i..<(i + 2)]), radix: 16)))
                }
                if bytes.count == 3 { bytes.append(255) }
                #expect(components.count == bytes.count)
                for (actual, expected) in zip(components, bytes) {
                    #expect(abs(Double(actual) - Double(expected) / 255) < 0.0001, "\(role) \(scheme) \(hex)")
                }
            }
        }
    }

    @Test func settingsAboutRowPineconeDrawsAtFullIconHeightInBothModes() throws {
        let mark = PineconeMark(drawnHeight: 28, frameSize: 30)
        #expect(mark.frameSize == 30)
        #expect(PineconeMark(size: 64).canvasSize == 64)
        #expect(PineconeMark(size: 64).frameSize == 64)

        let scale: CGFloat = 2
        let pad: CGFloat = 8
        for scheme in [ColorScheme.light, .dark] {
            let renderer = ImageRenderer(
                content: mark.padding(pad).environment(\.colorScheme, scheme)
            )
            renderer.scale = scale
            let cgImage = try #require(renderer.cgImage)
            let width = cgImage.width
            let height = cgImage.height
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            let context = try #require(CGContext(
                data: &pixels,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

            var minX = width, maxX = -1, minY = height, maxY = -1
            var samplePixel: (UInt8, UInt8, UInt8)?
            for y in 0..<height {
                for x in 0..<width {
                    let offset = (y * width + x) * 4
                    let alpha = pixels[offset + 3]
                    if alpha > 16 {
                        minX = min(minX, x); maxX = max(maxX, x)
                        minY = min(minY, y); maxY = max(maxY, y)
                        if alpha == 255 && samplePixel == nil {
                            samplePixel = (pixels[offset], pixels[offset + 1], pixels[offset + 2])
                        }
                    }
                }
            }
            let drawnHeightPt = CGFloat(maxY - minY + 1) / scale
            let drawnWidthPt = CGFloat(maxX - minX + 1) / scale
            let centerXPt = (CGFloat(minX + maxX) / 2) / scale - pad

            #expect(drawnHeightPt >= 27.0 && drawnHeightPt <= 29.5, "Expected ~28 pt tall in \(scheme), got \(drawnHeightPt)")
            #expect(drawnWidthPt >= 22.0 && drawnWidthPt <= 26.0, "Expected ~23.4 pt wide in \(scheme), got \(drawnWidthPt)")
            #expect(abs(centerXPt - 15.0) <= 1.0, "Expected centered in 30 pt icon column in \(scheme), got \(centerXPt)")

            let ink = ContrastTests.resolved(Color.ink, scheme)
            let sample = try #require(samplePixel, "Expected opaque ink pixels in \(scheme)")
            #expect(abs(Double(sample.0) / 255 - Double(ink.red)) < 0.03)
            #expect(abs(Double(sample.1) / 255 - Double(ink.green)) < 0.03)
            #expect(abs(Double(sample.2) / 255 - Double(ink.blue)) < 0.03)
        }
    }
}
