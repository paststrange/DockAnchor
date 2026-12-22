//
//  DockAnchorTests.swift
//  DockAnchorTests
//
//  Created by Bradley Wyatt on 7/2/25.
//

import CoreGraphics
import Foundation
import Testing
@testable import DockAnchor

struct DockAnchorTests {
    // MARK: - Version Comparison

    @Test func comparesSemanticVersionsAccurately() {
        #expect(UpdateChecker.isNewerVersion("2.2.0", than: "2.1.0") == true)
        #expect(UpdateChecker.isNewerVersion("v2.1.1", than: "2.1.0") == true)
        #expect(UpdateChecker.isNewerVersion("2.1.1", than: "2.1") == true)
        #expect(UpdateChecker.isNewerVersion("2.10.0", than: "2.2.0") == true)
        #expect(UpdateChecker.isNewerVersion("2.1.0", than: "2.1") == false)
        #expect(UpdateChecker.isNewerVersion("2.0.9", than: "2.1.0") == false)
        #expect(UpdateChecker.isNewerVersion("2.2.0-beta.1", than: "2.1.0") == false)
        #expect(UpdateChecker.isNewerVersion("invalid", than: "2.1.0") == false)
    }

    // MARK: - Display Fingerprint Matching

    @Test func extractsBaseUUIDAndMatchesLegacyFormats() {
        let base = "37D8832A-2D66-02CA-B9F7-8F30A301B230"
        let withSerial = "\(base)-SN123456"
        let withVendorModel = "\(base)-V1552M40998"

        #expect(DisplayFingerprint.extractBaseUUID(from: base) == base)
        #expect(DisplayFingerprint.extractBaseUUID(from: withSerial) == base)
        #expect(DisplayFingerprint.extractBaseUUID(from: withVendorModel) == base)

        #expect(DisplayFingerprint.matches(base, withSerial) == true)
        #expect(DisplayFingerprint.matches(withSerial, withVendorModel) == true)
        #expect(DisplayFingerprint.matches(withSerial, "OTHER-UUID-SN123456") == false)
    }

    // MARK: - Dock Geometry

    @Test func computesBottomTriggerAndCornerZones() {
        let frame = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let zone = DockGeometry.triggerZone(for: frame, dockPosition: .bottom)
        #expect(zone == CGRect(x: 0, y: 1070, width: 1920, height: 10))

        #expect(DockGeometry.isPointInCornerZone(CGPoint(x: 0.5, y: 1079.5), frame: frame, dockPosition: .bottom) == true)
        #expect(DockGeometry.isPointInCornerZone(CGPoint(x: 1919.5, y: 1079.5), frame: frame, dockPosition: .bottom) == true)
        #expect(DockGeometry.isPointInCornerZone(CGPoint(x: 960, y: 1079.5), frame: frame, dockPosition: .bottom) == false)
    }

    @Test func computesLeftAndRightTriggerZonesAndWarpTargets() {
        let frame = CGRect(x: 100, y: 50, width: 1000, height: 800)

        let leftZone = DockGeometry.triggerZone(for: frame, dockPosition: .left)
        #expect(leftZone == CGRect(x: 100, y: 50, width: 10, height: 800))
        #expect(DockGeometry.warpPointAwayFromEdge(from: CGPoint(x: 100, y: 400), frame: frame, dockPosition: .left) == CGPoint(x: 115, y: 400))

        let rightZone = DockGeometry.triggerZone(for: frame, dockPosition: .right)
        #expect(rightZone == CGRect(x: 1090, y: 50, width: 10, height: 800))
        #expect(DockGeometry.warpPointAwayFromEdge(from: CGPoint(x: 1099, y: 400), frame: frame, dockPosition: .right) == CGPoint(x: 1085, y: 400))
    }

    @Test func clampsHorizontalTriggerOffsetWithinDisplayBounds() {
        let frame = CGRect(x: 100, y: 0, width: 1000, height: 800)

        #expect(DockGeometry.horizontalTriggerX(for: frame, cursorPosition: .center, cursorOffset: 50) == 600)
        #expect(DockGeometry.horizontalTriggerX(for: frame, cursorPosition: .left, cursorOffset: 50) == 150)
        #expect(DockGeometry.horizontalTriggerX(for: frame, cursorPosition: .right, cursorOffset: 50) == 1050)
        #expect(DockGeometry.horizontalTriggerX(for: frame, cursorPosition: .left, cursorOffset: -20) == 101)
        #expect(DockGeometry.horizontalTriggerX(for: frame, cursorPosition: .left, cursorOffset: 5000) == 1099)
    }

    @Test func excludesSharedEdgesFromExposedTriggerZones() {
        // Matches a stacked dual-display setup where an external 1920x1080 monitor sits above a 1512x982 primary.
        let topExternal = CGRect(x: -214, y: -1080, width: 1920, height: 1080)
        let bottomPrimary = CGRect(x: 0, y: 0, width: 1512, height: 982)

        let exposedBottom = DockGeometry.exposedTriggerZones(
            for: topExternal,
            otherFrames: [bottomPrimary],
            dockPosition: .bottom
        )
        #expect(exposedBottom == [
            CGRect(x: -214, y: -10, width: 214, height: 10),
            CGRect(x: 1512, y: -10, width: 194, height: 10)
        ])

        // Side-by-side monitors sharing a vertical edge exclude that shared edge for left/right Dock positions.
        let left = CGRect(x: 0, y: 0, width: 1280, height: 800)
        let right = CGRect(x: 1280, y: 0, width: 1280, height: 800)
        #expect(DockGeometry.exposedTriggerZones(for: left, otherFrames: [right], dockPosition: .right).isEmpty)
        #expect(DockGeometry.exposedTriggerZones(for: right, otherFrames: [left], dockPosition: .left).isEmpty)
        #expect(DockGeometry.exposedTriggerZones(for: left, otherFrames: [right], dockPosition: .bottom) == [
            CGRect(x: 0, y: 790, width: 1280, height: 10)
        ])
    }

    @Test func selectsExposedRelocationTargetWhenPreferredPointIsOnSharedEdge() {
        let topExternal = CGRect(x: -214, y: -1080, width: 1920, height: 1080)
        let bottomPrimary = CGRect(x: 0, y: 0, width: 1512, height: 982)

        // Center (x=746) sits on the shared y=0 seam; should fall back to the midpoint of the closer overhang [-214, 0].
        let centerTargets = DockGeometry.relocationTargets(
            for: topExternal,
            otherFrames: [bottomPrimary],
            dockPosition: .bottom,
            cursorPosition: .center,
            cursorOffset: 50
        )
        #expect(centerTargets == DockGeometry.RelocationTargets(
            approachPoint: CGPoint(x: -107, y: -50),
            triggerPoint: CGPoint(x: -107, y: -1)
        ))

        // Right offset (x=1656) is already on the exposed right overhang [1512, 1706] and should be preserved.
        let rightTargets = DockGeometry.relocationTargets(
            for: topExternal,
            otherFrames: [bottomPrimary],
            dockPosition: .bottom,
            cursorPosition: .right,
            cursorOffset: 50
        )
        #expect(rightTargets == DockGeometry.RelocationTargets(
            approachPoint: CGPoint(x: 1656, y: -50),
            triggerPoint: CGPoint(x: 1656, y: -1)
        ))

        // Completely occluded bottom edge returns nil instead of clicking a shared seam.
        let narrowerTop = CGRect(x: 100, y: -1080, width: 1000, height: 1080)
        #expect(DockGeometry.relocationTargets(
            for: narrowerTop,
            otherFrames: [bottomPrimary],
            dockPosition: .bottom,
            cursorPosition: .center,
            cursorOffset: 50
        ) == nil)
    }

    // MARK: - Profile Migration

    @Test func decodesLegacyProfileWithoutAutoActivate() throws {
        let id = UUID()
        let json = """
        {
          "id": "\(id.uuidString)",
          "name": "Office",
          "anchorDisplayUUID": "ABC-123",
          "createdAt": 0
        }
        """
        let profile = try JSONDecoder().decode(DockProfile.self, from: Data(json.utf8))
        #expect(profile.id == id)
        #expect(profile.name == "Office")
        #expect(profile.anchorDisplayUUID == "ABC-123")
        #expect(profile.autoActivate == false)
    }

    @Test func migratesLegacyPreferencesWithoutOverwritingExistingValues() {
        let suiteName = "io.github.paststrange.DockAnchorTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(false, forKey: "showStatusIcon")

        let sandboxLegacy: [String: Any] = [
            "autoRelocateDock": false,
            "showStatusIcon": true,
            "hideFromDock": true,
            "selectedDisplayUUID": "SANDBOX-UUID",
            "startAtLogin": true,
            "NSWindow Frame main": "0 0 420 680"
        ]
        let nonSandboxLegacy: [String: Any] = [
            "selectedDisplayUUID": "NON-SANDBOX-UUID",
            "cursorOffset": 75.0
        ]

        AppSettings.mergeLegacyPreferences(from: [sandboxLegacy, nonSandboxLegacy], into: defaults)

        #expect(defaults.object(forKey: "showStatusIcon") as? Bool == false)
        #expect(defaults.object(forKey: "autoRelocateDock") as? Bool == false)
        #expect(defaults.object(forKey: "hideFromDock") as? Bool == true)
        #expect(defaults.string(forKey: "selectedDisplayUUID") == "SANDBOX-UUID")
        #expect(defaults.object(forKey: "cursorOffset") as? Double == 75.0)
        #expect(defaults.object(forKey: "startAtLogin") == nil)
        #expect(defaults.object(forKey: "NSWindow Frame main") == nil)
    }
}
