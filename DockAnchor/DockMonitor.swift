//
//  DockMonitor.swift
//  DockAnchor
//
//  Created by Bradley Wyatt on 7/2/25.
//

import Foundation
import Cocoa
import ApplicationServices
import CoreGraphics
import Combine
import SwiftUI

// MARK: - Display Identification

/// Extracts the display serial number from CoreGraphics.
/// Note: `IODisplayConnect` / `IODisplayCreateInfoDictionary` are absent on Apple Silicon Macs,
/// so we rely on `CGDisplaySerialNumber` combined with `CGDisplayCreateUUIDFromDisplayID`.
private func getDisplaySerialNumber(for displayID: CGDirectDisplayID) -> UInt32? {
    let serial = CGDisplaySerialNumber(displayID)
    return serial != 0 ? serial : nil
}

/// Creates a stable display fingerprint combining UUID and serial number (or vendor/model fallback).
private func createStableDisplayFingerprint(for displayID: CGDirectDisplayID) -> String {
    var uuidString = "DisplayID-\(displayID)"
    if let uuid = CGDisplayCreateUUIDFromDisplayID(displayID) {
        let uuidRef = uuid.takeRetainedValue()
        uuidString = CFUUIDCreateString(nil, uuidRef) as String
    }

    if let serialNumber = getDisplaySerialNumber(for: displayID), serialNumber != 0 {
        return "\(uuidString)-SN\(serialNumber)"
    }

    let vendor = CGDisplayVendorNumber(displayID)
    let model = CGDisplayModelNumber(displayID)
    if vendor != 0 || model != 0 {
        return "\(uuidString)-V\(vendor)M\(model)"
    }

    return uuidString
}

// MARK: - Pure Dock Geometry Helpers

enum DockPosition: String, Sendable {
    case bottom
    case left
    case right
}

enum DockGeometry {
    static let triggerZoneThickness: CGFloat = 10
    static let defaultCornerZoneSize: CGFloat = 1
    static let defaultApproachOffset: CGFloat = 50
    static let defaultCornerEscapeOffset: CGFloat = 15

    static func triggerZone(for frame: CGRect, dockPosition: DockPosition) -> CGRect {
        switch dockPosition {
        case .bottom:
            return CGRect(
                x: frame.minX,
                y: frame.maxY - triggerZoneThickness,
                width: frame.width,
                height: triggerZoneThickness
            )
        case .left:
            return CGRect(
                x: frame.minX,
                y: frame.minY,
                width: triggerZoneThickness,
                height: frame.height
            )
        case .right:
            return CGRect(
                x: frame.maxX - triggerZoneThickness,
                y: frame.minY,
                width: triggerZoneThickness,
                height: frame.height
            )
        }
    }

    static func exposedTriggerZones(
        for frame: CGRect,
        otherFrames: [CGRect],
        dockPosition: DockPosition,
        tolerance: CGFloat = 1.0
    ) -> [CGRect] {
        let fullSpan: (start: CGFloat, end: CGFloat)
        var blockedIntervals: [(CGFloat, CGFloat)] = []

        switch dockPosition {
        case .bottom:
            fullSpan = (frame.minX, frame.maxX)
            for other in otherFrames {
                let sharesEdge = other.minY <= frame.maxY + tolerance && other.maxY > frame.maxY
                guard sharesEdge else { continue }
                let overlapStart = max(frame.minX, other.minX)
                let overlapEnd = min(frame.maxX, other.maxX)
                if overlapEnd > overlapStart {
                    blockedIntervals.append((overlapStart, overlapEnd))
                }
            }
        case .left:
            fullSpan = (frame.minY, frame.maxY)
            for other in otherFrames {
                let sharesEdge = other.maxX >= frame.minX - tolerance && other.minX < frame.minX
                guard sharesEdge else { continue }
                let overlapStart = max(frame.minY, other.minY)
                let overlapEnd = min(frame.maxY, other.maxY)
                if overlapEnd > overlapStart {
                    blockedIntervals.append((overlapStart, overlapEnd))
                }
            }
        case .right:
            fullSpan = (frame.minY, frame.maxY)
            for other in otherFrames {
                let sharesEdge = other.minX <= frame.maxX + tolerance && other.maxX > frame.maxX
                guard sharesEdge else { continue }
                let overlapStart = max(frame.minY, other.minY)
                let overlapEnd = min(frame.maxY, other.maxY)
                if overlapEnd > overlapStart {
                    blockedIntervals.append((overlapStart, overlapEnd))
                }
            }
        }

        let remaining = subtractIntervals(from: fullSpan.start, to: fullSpan.end, removing: blockedIntervals)
        return remaining.compactMap { start, end in
            let length = end - start
            guard length > 0 else { return nil }
            switch dockPosition {
            case .bottom:
                return CGRect(x: start, y: frame.maxY - triggerZoneThickness, width: length, height: triggerZoneThickness)
            case .left:
                return CGRect(x: frame.minX, y: start, width: triggerZoneThickness, height: length)
            case .right:
                return CGRect(x: frame.maxX - triggerZoneThickness, y: start, width: triggerZoneThickness, height: length)
            }
        }
    }

    private static func subtractIntervals(
        from start: CGFloat,
        to end: CGFloat,
        removing intervals: [(CGFloat, CGFloat)]
    ) -> [(CGFloat, CGFloat)] {
        guard end > start else { return [] }
        guard !intervals.isEmpty else { return [(start, end)] }

        let sorted = intervals.sorted { $0.0 < $1.0 }
        var result: [(CGFloat, CGFloat)] = []
        var cursor = start

        for (blockedStart, blockedEnd) in sorted {
            if blockedEnd <= cursor { continue }
            if blockedStart > cursor {
                result.append((cursor, min(blockedStart, end)))
            }
            cursor = max(cursor, blockedEnd)
            if cursor >= end { break }
        }

        if cursor < end {
            result.append((cursor, end))
        }
        return result
    }

    static func cornerZones(
        for frame: CGRect,
        dockPosition: DockPosition,
        cornerSize: CGFloat = defaultCornerZoneSize
    ) -> [CGRect] {
        switch dockPosition {
        case .bottom:
            return [
                CGRect(x: frame.minX, y: frame.maxY - cornerSize, width: cornerSize, height: cornerSize),
                CGRect(x: frame.maxX - cornerSize, y: frame.maxY - cornerSize, width: cornerSize, height: cornerSize)
            ]
        case .left:
            return [
                CGRect(x: frame.minX, y: frame.minY, width: cornerSize, height: cornerSize),
                CGRect(x: frame.minX, y: frame.maxY - cornerSize, width: cornerSize, height: cornerSize)
            ]
        case .right:
            return [
                CGRect(x: frame.maxX - cornerSize, y: frame.minY, width: cornerSize, height: cornerSize),
                CGRect(x: frame.maxX - cornerSize, y: frame.maxY - cornerSize, width: cornerSize, height: cornerSize)
            ]
        }
    }

    static func isPointInCornerZone(
        _ location: CGPoint,
        frame: CGRect,
        dockPosition: DockPosition,
        cornerSize: CGFloat = defaultCornerZoneSize
    ) -> Bool {
        cornerZones(for: frame, dockPosition: dockPosition, cornerSize: cornerSize)
            .contains { $0.contains(location) }
    }

    static func horizontalTriggerX(
        for frame: CGRect,
        cursorPosition: CursorXPosition,
        cursorOffset: CGFloat
    ) -> CGFloat {
        let clampedOffset = max(0, cursorOffset)
        let rawX: CGFloat
        switch cursorPosition {
        case .left:
            rawX = frame.minX + clampedOffset
        case .center:
            rawX = frame.midX
        case .right:
            rawX = frame.maxX - clampedOffset
        }

        guard frame.width > 2 else {
            return frame.midX
        }
        return min(max(rawX, frame.minX + 1), frame.maxX - 1)
    }

    struct RelocationTargets: Sendable, Equatable {
        let approachPoint: CGPoint
        let triggerPoint: CGPoint
    }

    /// Computes approach and trigger coordinates along an exposed edge of `frame`.
    /// When the preferred point falls on a seam shared with another display, falls back
    /// to the midpoint of the closest exposed segment. Returns `nil` if the entire edge is occluded.
    static func relocationTargets(
        for frame: CGRect,
        otherFrames: [CGRect],
        dockPosition: DockPosition,
        cursorPosition: CursorXPosition,
        cursorOffset: CGFloat,
        approachOffset: CGFloat = defaultApproachOffset
    ) -> RelocationTargets? {
        let exposed = exposedTriggerZones(for: frame, otherFrames: otherFrames, dockPosition: dockPosition)
        guard !exposed.isEmpty else { return nil }

        switch dockPosition {
        case .bottom:
            let preferredX = horizontalTriggerX(for: frame, cursorPosition: cursorPosition, cursorOffset: cursorOffset)
            let chosenX = selectCoordinate(
                preferred: preferredX,
                intervals: exposed.map { ($0.minX, $0.maxX) }
            )
            return RelocationTargets(
                approachPoint: CGPoint(x: chosenX, y: max(frame.minY, frame.maxY - approachOffset)),
                triggerPoint: CGPoint(x: chosenX, y: frame.maxY - 1)
            )
        case .left:
            let chosenY = selectCoordinate(
                preferred: frame.midY,
                intervals: exposed.map { ($0.minY, $0.maxY) }
            )
            return RelocationTargets(
                approachPoint: CGPoint(x: min(frame.maxX, frame.minX + approachOffset), y: chosenY),
                triggerPoint: CGPoint(x: frame.minX + 1, y: chosenY)
            )
        case .right:
            let chosenY = selectCoordinate(
                preferred: frame.midY,
                intervals: exposed.map { ($0.minY, $0.maxY) }
            )
            return RelocationTargets(
                approachPoint: CGPoint(x: max(frame.minX, frame.maxX - approachOffset), y: chosenY),
                triggerPoint: CGPoint(x: frame.maxX - 1, y: chosenY)
            )
        }
    }

    private static func selectCoordinate(preferred: CGFloat, intervals: [(CGFloat, CGFloat)]) -> CGFloat {
        if let containing = intervals.first(where: { preferred >= $0.0 && preferred <= $0.1 }) {
            let width = containing.1 - containing.0
            guard width > 2 else { return (containing.0 + containing.1) / 2 }
            return min(max(preferred, containing.0 + 1), containing.1 - 1)
        }

        let closest = intervals.min { a, b in
            let distA = preferred < a.0 ? a.0 - preferred : preferred - a.1
            let distB = preferred < b.0 ? b.0 - preferred : preferred - b.1
            return distA < distB
        } ?? intervals[0]

        return (closest.0 + closest.1) / 2
    }

    static func approachPoint(
        for frame: CGRect,
        dockPosition: DockPosition,
        cursorPosition: CursorXPosition,
        cursorOffset: CGFloat,
        approachOffset: CGFloat = defaultApproachOffset
    ) -> CGPoint {
        switch dockPosition {
        case .bottom:
            let xPos = horizontalTriggerX(for: frame, cursorPosition: cursorPosition, cursorOffset: cursorOffset)
            return CGPoint(x: xPos, y: max(frame.minY, frame.maxY - approachOffset))
        case .left:
            return CGPoint(x: min(frame.maxX, frame.minX + approachOffset), y: frame.midY)
        case .right:
            return CGPoint(x: max(frame.minX, frame.maxX - approachOffset), y: frame.midY)
        }
    }

    static func triggerPoint(
        for frame: CGRect,
        dockPosition: DockPosition,
        cursorPosition: CursorXPosition,
        cursorOffset: CGFloat
    ) -> CGPoint {
        switch dockPosition {
        case .bottom:
            let xPos = horizontalTriggerX(for: frame, cursorPosition: cursorPosition, cursorOffset: cursorOffset)
            return CGPoint(x: xPos, y: frame.maxY - 1)
        case .left:
            return CGPoint(x: frame.minX + 1, y: frame.midY)
        case .right:
            return CGPoint(x: frame.maxX - 1, y: frame.midY)
        }
    }

    static func warpPointAwayFromEdge(
        from location: CGPoint,
        frame: CGRect,
        dockPosition: DockPosition,
        offset: CGFloat = defaultCornerEscapeOffset
    ) -> CGPoint {
        var newLocation = location
        switch dockPosition {
        case .bottom:
            newLocation.y = max(frame.minY, frame.maxY - offset)
        case .left:
            newLocation.x = min(frame.maxX, frame.minX + offset)
        case .right:
            newLocation.x = max(frame.minX, frame.maxX - offset)
        }
        return newLocation
    }
}

// MARK: - Display Snapshot Model

struct DisplayInfo: Identifiable, Hashable, Sendable {
    let id: CGDirectDisplayID
    let uuid: String  // Stable fingerprint combining UUID + serial number / vendor+model
    let serialNumber: UInt32?
    let frame: CGRect
    let name: String
    let isPrimary: Bool
}

// MARK: - Thread-Safe Event Tap State

/// Shared state read/written by the `CGEventTap` C callback without locking the main actor.
private final class EventTapState: @unchecked Sendable {
    static let syntheticEventMarker: Int64 = 0xD0C4A5C4 // "DOCKASCR"
    private static let blockNotificationThrottle: TimeInterval = 0.5

    private let lock = NSLock()
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var isMonitoringActive = false
    private var isRelocating = false
    private var currentlyInCorner = false
    private var lastBlockedNotificationTime: TimeInterval = 0
    private struct NonAnchorMonitorRegion {
        let displayName: String
        let frame: CGRect
        let triggerZones: [CGRect]
        let cornerZones: [CGRect]
    }

    private var anchorDisplayID: CGDirectDisplayID = CGMainDisplayID()
    private var nonAnchorRegions: [NonAnchorMonitorRegion] = []
    private var dockPosition: DockPosition = .bottom

    var hasEventTap: Bool {
        lock.withLock { eventTap != nil }
    }

    var isCurrentlyRelocating: Bool {
        lock.withLock { isRelocating }
    }

    var isTapValid: Bool {
        let tap = lock.withLock { eventTap }
        guard let tap else { return false }
        return CFMachPortIsValid(tap)
    }

    func updateConfiguration(
        anchorDisplayID: CGDirectDisplayID,
        displays: [DisplayInfo],
        dockPosition: DockPosition
    ) {
        let regions: [NonAnchorMonitorRegion] = displays.compactMap { display in
            guard display.id != anchorDisplayID else { return nil }
            let otherFrames = displays
                .filter { $0.id != display.id }
                .map(\.frame)
            let triggerZones = DockGeometry.exposedTriggerZones(
                for: display.frame,
                otherFrames: otherFrames,
                dockPosition: dockPosition
            )
            guard !triggerZones.isEmpty else { return nil }
            let cornerZones = DockGeometry.cornerZones(for: display.frame, dockPosition: dockPosition)
                .filter { corner in
                    triggerZones.contains { $0.intersects(corner) }
                }
            return NonAnchorMonitorRegion(
                displayName: display.name,
                frame: display.frame,
                triggerZones: triggerZones,
                cornerZones: cornerZones
            )
        }

        lock.withLock {
            self.anchorDisplayID = anchorDisplayID
            self.nonAnchorRegions = regions
            self.dockPosition = dockPosition
        }
    }

    func setMonitoringActive(_ active: Bool) {
        lock.withLock {
            isMonitoringActive = active
            if !active {
                currentlyInCorner = false
            }
        }
    }

    func tryBeginRelocation() -> Bool {
        lock.withLock {
            guard !isRelocating else { return false }
            isRelocating = true
            return true
        }
    }

    func endRelocation() {
        lock.withLock {
            isRelocating = false
            currentlyInCorner = false
        }
    }

    func setInstalledTap(_ tap: CFMachPort, source: CFRunLoopSource) {
        lock.withLock {
            eventTap = tap
            runLoopSource = source
        }
    }

    /// Removes and returns any installed tap and run loop source so the caller can tear them down on the main run loop.
    func takeInstalledTap() -> (CFMachPort, CFRunLoopSource)? {
        lock.withLock {
            guard let tap = eventTap, let source = runLoopSource else {
                eventTap = nil
                runLoopSource = nil
                return nil
            }
            eventTap = nil
            runLoopSource = nil
            currentlyInCorner = false
            return (tap, source)
        }
    }

    func handleEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let snapshot = lock.withLock { (tap: eventTap, active: isMonitoringActive) }
            guard let tap = snapshot.tap, snapshot.active else {
                return Unmanaged.passUnretained(event)
            }

            // On macOS 27+, avoid re-enabling an event tap after Accessibility permission is revoked.
            if !AXIsProcessTrusted() {
                Task { @MainActor in
                    DockMonitor.shared.handleTapPermissionRevoked()
                }
                return Unmanaged.passUnretained(event)
            }

            CGEvent.tapEnable(tap: tap, enable: true)
            Task { @MainActor in
                DockMonitor.shared.handleTapRecovered()
            }
            return Unmanaged.passUnretained(event)
        }

        guard type == .mouseMoved else {
            return Unmanaged.passUnretained(event)
        }

        let location = event.location
        let userData = event.getIntegerValueField(.eventSourceUserData)
        let action = evaluateMouseMoved(at: location, userData: userData)

        switch action {
        case .pass:
            return Unmanaged.passUnretained(event)
        case .block(let displayName):
            if let displayName {
                Task { @MainActor in
                    DockMonitor.shared.handleDockMovementBlocked(displayName: displayName)
                }
            }
            return nil
        case .allowCornerAndWarp(let frame, let dockPosition):
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(10))
                let warpTarget = DockGeometry.warpPointAwayFromEdge(
                    from: location,
                    frame: frame,
                    dockPosition: dockPosition
                )
                CGWarpMouseCursorPosition(warpTarget)
            }
            return Unmanaged.passUnretained(event)
        }
    }

    private enum EventAction {
        case pass
        case block(notifyDisplayName: String?)
        case allowCornerAndWarp(frame: CGRect, dockPosition: DockPosition)
    }

    private func evaluateMouseMoved(at location: CGPoint, userData: Int64) -> EventAction {
        lock.withLock {
            if isRelocating {
                return userData == Self.syntheticEventMarker ? .pass : .block(notifyDisplayName: nil)
            }

            for region in nonAnchorRegions {
                if region.cornerZones.contains(where: { $0.contains(location) }) {
                    if !currentlyInCorner {
                        currentlyInCorner = true
                        return .allowCornerAndWarp(frame: region.frame, dockPosition: dockPosition)
                    }
                    return .block(notifyDisplayName: nil)
                }

                if region.triggerZones.contains(where: { $0.contains(location) }) {
                    currentlyInCorner = false
                    let now = CFAbsoluteTimeGetCurrent()
                    if now - lastBlockedNotificationTime >= Self.blockNotificationThrottle {
                        lastBlockedNotificationTime = now
                        return .block(notifyDisplayName: region.displayName)
                    }
                    return .block(notifyDisplayName: nil)
                }
            }

            currentlyInCorner = false
            return .pass
        }
    }

    /// Emergency port invalidation safe to call from any thread (e.g., `deinit`).
    func invalidatePortOnly() {
        let tap = lock.withLock {
            let existing = eventTap
            eventTap = nil
            runLoopSource = nil
            return existing
        }
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
    }
}

// MARK: - Top-Level C Callbacks

private func dockEventTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let refcon else {
        return Unmanaged.passUnretained(event)
    }
    let state = Unmanaged<EventTapState>.fromOpaque(refcon).takeUnretainedValue()
    return state.handleEvent(type: type, event: event)
}

private func displayReconfigurationCallback(
    displayID: CGDirectDisplayID,
    flags: CGDisplayChangeSummaryFlags,
    userInfo: UnsafeMutableRawPointer?
) {
    Task { @MainActor in
        DockMonitor.shared.handleDisplayConfigurationChange(displayID: displayID, flags: flags)
    }
}

// MARK: - DockMonitor

@MainActor
final class DockMonitor: NSObject, ObservableObject {
    static let shared = DockMonitor()

    /// System Settings pane name for granting input/accessibility control.
    /// On macOS 27.3, SecurityPrivacyExtension displays "System & App Protection Override"
    /// (while TCC notifications may still say "Device Control and Data Access").
    static var accessibilityPaneName: String {
        if #available(macOS 27, *) {
            return "System & App Protection Override"
        }
        return "Accessibility"
    }

    static var systemSettingsAppName: String { "System Settings" }

    @Published var isActive = false
    @Published var anchoredDisplay: String = "Primary"
    @Published var statusMessage = "Dock Anchor Ready"
    @Published var availableDisplays: [DisplayInfo] = []
    @Published var needsPermissionReset = false

    private let tapState = EventTapState()
    private var isMonitoring = false
    private var isDisplayCallbackRegistered = false
    private var isScreenLocked = false
    private var shouldRelocateAfterUnlock = false
    private var shouldRemoveTapAfterRelocation = false
    private var anchorDisplayUUID: String = ""
    private var dockPosition: DockPosition = .bottom
    private var cancellables = Set<AnyCancellable>()
    private var permissionCheckTimer: Timer?
    private var pendingRelocationWork: DispatchWorkItem?
    private var pendingRetryWork: DispatchWorkItem?
    private var statusResetWork: DispatchWorkItem?

    /// Gets the current anchor display ID (derived from UUID with flexible fingerprint matching).
    private var anchorDisplayID: CGDirectDisplayID {
        if let exact = availableDisplays.first(where: { $0.uuid == anchorDisplayUUID }) {
            return exact.id
        }
        if let matched = availableDisplays.first(where: { DisplayFingerprint.matches($0.uuid, anchorDisplayUUID) }) {
            return matched.id
        }
        return CGMainDisplayID()
    }

    private static func getDisplayUUID(for displayID: CGDirectDisplayID) -> String {
        createStableDisplayFingerprint(for: displayID)
    }

    private static func getSerialNumber(for displayID: CGDirectDisplayID) -> UInt32? {
        getDisplaySerialNumber(for: displayID)
    }

    // MARK: - Lifecycle

    override init() {
        super.init()
        setupInitialState()
        setupNotificationObservers()
    }

    nonisolated deinit {
        tapState.invalidatePortOnly()
    }

    func cleanup() {
        stopMonitoring(forceRemoveTap: true)
        cancelPendingRelocations()
        statusResetWork?.cancel()
        statusResetWork = nil

        if isDisplayCallbackRegistered {
            CGDisplayRemoveReconfigurationCallback(displayReconfigurationCallback, nil)
            isDisplayCallbackRegistered = false
        }

        cancellables.removeAll()
        NotificationCenter.default.removeObserver(self)
    }

    private func setupInitialState() {
        anchorDisplayUUID = Self.getDisplayUUID(for: CGMainDisplayID())
        updateAvailableDisplays()
        detectCurrentDockPosition()
        syncTapConfiguration()
        setupDisplayConfigurationMonitoring()
        _ = requestAccessibilityPermissions()
    }

    private func setupNotificationObservers() {
        NotificationCenter.default.publisher(for: .anchorDisplayChanged)
            .compactMap { $0.object as? String }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newDisplayUUID in
                guard let self else { return }
                let previousAnchorID = self.anchorDisplayID
                self.changeAnchorDisplay(toUUID: newDisplayUUID)
                if AppSettings.shared.autoRelocateDock && previousAnchorID != self.anchorDisplayID {
                    self.scheduleRelocation(after: 0.1)
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .defaultAnchorDisplayChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                if AppSettings.shared.activeProfileID == nil {
                    self.applyDefaultAnchorIfNeeded()
                }
            }
            .store(in: &cancellables)

        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.handleSystemWake()
            }
            .store(in: &cancellables)

        DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.screenIsLocked"))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.handleScreenLock()
            }
            .store(in: &cancellables)

        DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.screenIsUnlocked"))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.handleScreenUnlock()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshPermissionStatusOnActivation()
            }
            .store(in: &cancellables)
    }

    private func refreshPermissionStatusOnActivation() {
        guard !isMonitoring else { return }
        if AXIsProcessTrusted() {
            needsPermissionReset = false
            if statusMessage.lowercased().contains("permission") {
                statusMessage = "Dock Anchor Ready"
            }
        } else if statusMessage == "Dock Anchor Ready" {
            statusMessage = "\(Self.accessibilityPaneName) permission required"
        }
    }

    private func syncTapConfiguration() {
        tapState.updateConfiguration(
            anchorDisplayID: anchorDisplayID,
            displays: availableDisplays,
            dockPosition: dockPosition
        )
    }

    private func setTransientStatus(_ message: String, resetAfter delay: TimeInterval = 3.0) {
        statusResetWork?.cancel()
        statusMessage = message

        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.statusResetWork = nil
            if self.isActive {
                self.statusMessage = "Dock Anchor Active - Monitoring mouse movement"
            } else if !AXIsProcessTrusted() {
                self.statusMessage = "\(Self.accessibilityPaneName) permission required"
            } else {
                self.statusMessage = "Dock Anchor Ready"
            }
        }
        statusResetWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: - Event Tap Callback Handlers (MainActor)

    func handleTapRecovered() {
        guard isMonitoring else { return }
        statusMessage = "Recovered event tap after system disable"
    }

    func handleTapPermissionRevoked() {
        statusMessage = "\(Self.accessibilityPaneName) permission revoked - stopping monitoring"
        stopMonitoring(forceRemoveTap: true)
    }

    func handleDockMovementBlocked(displayName: String) {
        setTransientStatus("Blocked dock movement attempt to \(displayName)", resetAfter: 2.0)
    }

    // MARK: - Display Lookup Public Interface

    func getDisplayID(forUUID uuid: String) -> CGDirectDisplayID? {
        if let exactMatch = availableDisplays.first(where: { $0.uuid == uuid }) {
            return exactMatch.id
        }
        return availableDisplays.first { DisplayFingerprint.matches($0.uuid, uuid) }?.id
    }

    func getDisplayUUID(forID displayID: CGDirectDisplayID) -> String? {
        availableDisplays.first { $0.id == displayID }?.uuid
    }

    func isDisplayAvailable(uuid: String) -> Bool {
        if availableDisplays.contains(where: { $0.uuid == uuid }) {
            return true
        }
        return availableDisplays.contains { DisplayFingerprint.matches($0.uuid, uuid) }
    }

    func getCurrentUUID(matching uuid: String) -> String? {
        if let exactMatch = availableDisplays.first(where: { $0.uuid == uuid }) {
            return exactMatch.uuid
        }
        return availableDisplays.first { DisplayFingerprint.matches($0.uuid, uuid) }?.uuid
    }

    // MARK: - Wake / Lock / Unlock Handling

    private func cancelPendingRelocations() {
        pendingRelocationWork?.cancel()
        pendingRelocationWork = nil
        pendingRetryWork?.cancel()
        pendingRetryWork = nil
    }

    /// Schedules a dock relocation, cancelling any already-pending sweep or retry.
    func scheduleRelocation(after delay: TimeInterval) {
        cancelPendingRelocations()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingRelocationWork = nil
            guard !self.isScreenLocked else {
                self.shouldRelocateAfterUnlock = true
                return
            }
            self.updateAvailableDisplays()
            self.relocateDockToAnchoredDisplay()
        }
        pendingRelocationWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func handleScreenLock() {
        isScreenLocked = true
        if pendingRelocationWork != nil || pendingRetryWork != nil {
            shouldRelocateAfterUnlock = true
            cancelPendingRelocations()
        }
    }

    private func handleSystemWake() {
        guard isMonitoring || AppSettings.shared.autoRelocateDock else { return }

        // Avoid warping the cursor while the Mac is locked (prevents interrupting lock-screen apps).
        if isScreenLocked {
            shouldRelocateAfterUnlock = true
            statusMessage = "System woke while locked — waiting for unlock to re-anchor dock"
            return
        }

        statusMessage = "System woke from sleep — re-anchoring dock..."
        scheduleRelocation(after: 3.0)

        let retryWork = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingRetryWork = nil
            guard !self.isScreenLocked else {
                self.shouldRelocateAfterUnlock = true
                return
            }
            if let currentDock = self.getCurrentDockDisplayID(), currentDock != self.anchorDisplayID {
                self.updateAvailableDisplays()
                self.relocateDockToAnchoredDisplay()
            }
        }
        pendingRetryWork = retryWork
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.0, execute: retryWork)
    }

    private func handleScreenUnlock() {
        isScreenLocked = false
        let shouldTrigger = shouldRelocateAfterUnlock || isMonitoring || AppSettings.shared.autoRelocateDock
        shouldRelocateAfterUnlock = false

        guard shouldTrigger else { return }
        statusMessage = "Screen unlocked — re-anchoring dock..."
        scheduleRelocation(after: 1.0)
    }

    // MARK: - Default Anchor & Display Updates

    func getBuiltInDisplayUUID() -> String? {
        availableDisplays.first { $0.name.contains("Built-in") }?.uuid
    }

    func getMainDisplayUUID() -> String {
        Self.getDisplayUUID(for: CGMainDisplayID())
    }

    func getDefaultAnchorDisplayUUID() -> String {
        switch AppSettings.shared.defaultAnchorDisplay {
        case .builtIn:
            return getBuiltInDisplayUUID() ?? getMainDisplayUUID()
        case .main:
            return getMainDisplayUUID()
        }
    }

    private func applyDefaultAnchorIfNeeded() {
        let defaultUUID = getDefaultAnchorDisplayUUID()
        if anchorDisplayUUID != defaultUUID {
            anchorDisplayUUID = defaultUUID
            updateAnchoredDisplayName()
            syncTapConfiguration()
            AppSettings.shared.selectedDisplayUUID = defaultUUID
        }
    }

    func updateAvailableDisplays() {
        availableDisplays = getAllDisplays()
        detectCurrentDockPosition()
        validateCurrentAnchorDisplay()
        updateAnchoredDisplayName()
        syncTapConfiguration()
        NotificationCenter.default.post(name: .displaysDidChange, object: nil)
    }

    private func validateCurrentAnchorDisplay() {
        // On wake from sleep, displays come back online one at a time; never overwrite AppSettings.
        if availableDisplays.count == 1, let onlyDisplay = availableDisplays.first {
            if anchorDisplayUUID != onlyDisplay.uuid {
                anchorDisplayUUID = onlyDisplay.uuid
            }
            return
        }

        guard !availableDisplays.isEmpty else { return }

        if !isDisplayAvailable(uuid: anchorDisplayUUID) {
            let defaultUUID = getDefaultAnchorDisplayUUID()
            anchorDisplayUUID = defaultUUID
            let defaultName = AppSettings.shared.defaultAnchorDisplay == .builtIn ? "Built-in" : "Primary"
            setTransientStatus("Anchor display unavailable - temporarily using \(defaultName)")
        } else if let currentUUID = getCurrentUUID(matching: anchorDisplayUUID),
                  currentUUID != anchorDisplayUUID {
            anchorDisplayUUID = currentUUID
        }
    }

    private func updateAnchoredDisplayName() {
        if let display = availableDisplays.first(where: { DisplayFingerprint.matches($0.uuid, anchorDisplayUUID) }) {
            anchoredDisplay = display.name
        }
    }

    /// Change anchor display by UUID (flexible matching; never re-posts `.anchorDisplayChanged` to avoid feedback loops).
    func changeAnchorDisplay(toUUID uuid: String) {
        if let resolvedUUID = getCurrentUUID(matching: uuid) {
            anchorDisplayUUID = resolvedUUID
            updateAnchoredDisplayName()
            syncTapConfiguration()
            setTransientStatus("Anchor changed to \(anchoredDisplay)")
        } else {
            let defaultUUID = getDefaultAnchorDisplayUUID()
            anchorDisplayUUID = defaultUUID
            updateAnchoredDisplayName()
            syncTapConfiguration()
            let defaultName = AppSettings.shared.defaultAnchorDisplay == .builtIn ? "Built-in" : "Primary"
            setTransientStatus("Requested display not available - temporarily using \(defaultName)")
        }
    }

    func changeAnchorDisplay(to displayID: CGDirectDisplayID) {
        changeAnchorDisplay(toUUID: Self.getDisplayUUID(for: displayID))
    }

    private func detectCurrentDockPosition() {
        guard let orientation = CFPreferencesCopyAppValue(
            "orientation" as CFString,
            "com.apple.dock" as CFString
        ) as? String else {
            dockPosition = .bottom
            return
        }

        switch orientation {
        case "left":
            dockPosition = .left
        case "right":
            dockPosition = .right
        default:
            dockPosition = .bottom
        }
    }

    // MARK: - Accessibility Permissions

    func requestAccessibilityPermissions() -> Bool {
        let trusted = AXIsProcessTrusted()

        if !trusted {
            statusMessage = "\(Self.accessibilityPaneName) permission required"
        } else {
            needsPermissionReset = false
        }

        return trusted
    }

    /// Prompts for permission using the string key directly to avoid referencing the global mutable C var.
    func promptForAccessibilityPermissions() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        AXIsProcessTrustedWithOptions(options)
    }

    func openAccessibilityPreferences() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    private func startPermissionMonitoring() {
        stopPermissionMonitoring()
        permissionCheckTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.verifyPermissionsAndTapValidity()
            }
        }
    }

    private func stopPermissionMonitoring() {
        permissionCheckTimer?.invalidate()
        permissionCheckTimer = nil
    }

    private func verifyPermissionsAndTapValidity() {
        guard isMonitoring else { return }

        if !AXIsProcessTrusted() {
            handleTapPermissionRevoked()
            return
        }

        if !tapState.isTapValid {
            statusMessage = "Event tap invalidated - stopping monitoring"
            stopMonitoring(forceRemoveTap: true)
        }
    }

    // MARK: - Event Tap Lifecycle (Always Main RunLoop)

    private func installEventTap() -> Bool {
        guard !tapState.hasEventTap else { return true }

        let mouseMovedMask = 1 << CGEventType.mouseMoved.rawValue
        let disabledByTimeoutMask = 1 << CGEventType.tapDisabledByTimeout.rawValue
        let disabledByUserInputMask = 1 << CGEventType.tapDisabledByUserInput.rawValue
        let eventMask = CGEventMask(mouseMovedMask | disabledByTimeoutMask | disabledByUserInputMask)

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: dockEventTapCallback,
            userInfo: Unmanaged.passUnretained(tapState).toOpaque()
        ) else {
            return false
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            return false
        }

        tapState.setInstalledTap(tap, source: source)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    private func removeEventTap() {
        guard let (tap, source) = tapState.takeInstalledTap() else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        CFMachPortInvalidate(tap)
    }

    func startMonitoring() {
        guard requestAccessibilityPermissions() else {
            statusMessage = "Please grant permission in \(Self.systemSettingsAppName) → \(Self.accessibilityPaneName)"
            return
        }

        guard !isMonitoring else { return }

        updateAvailableDisplays()
        shouldRemoveTapAfterRelocation = false

        guard installEventTap() else {
            needsPermissionReset = true
            statusMessage = "Permission needs reset - remove and re-add app in \(Self.accessibilityPaneName)"
            return
        }

        isMonitoring = true
        tapState.setMonitoringActive(true)
        startPermissionMonitoring()
        isActive = true
        statusResetWork?.cancel()
        statusMessage = "Dock Anchor Active - Monitoring mouse movement"
    }

    func stopMonitoring(forceRemoveTap: Bool = false) {
        stopPermissionMonitoring()
        tapState.setMonitoringActive(false)

        if forceRemoveTap || !tapState.isCurrentlyRelocating {
            removeEventTap()
            shouldRemoveTapAfterRelocation = false
        } else {
            shouldRemoveTapAfterRelocation = true
        }

        guard isMonitoring else { return }

        isMonitoring = false
        isActive = false
        statusResetWork?.cancel()
        statusMessage = "Dock Anchor Stopped"
    }

    // MARK: - Dock Relocation

    func relocateDockToAnchoredDisplay() {
        guard !isScreenLocked else {
            shouldRelocateAfterUnlock = true
            return
        }

        guard let anchorDisplay = availableDisplays.first(where: { $0.id == anchorDisplayID }) else {
            statusMessage = "Cannot relocate dock - anchor display not found"
            return
        }

        guard availableDisplays.count > 1 else {
            return
        }

        if let currentDockDisplay = getCurrentDockDisplayID(), currentDockDisplay == anchorDisplayID {
            setTransientStatus("Dock is already on \(anchorDisplay.name)", resetAfter: 2.0)
            return
        }

        guard isMonitoring || requestAccessibilityPermissions() else {
            statusMessage = "Please grant permission in \(Self.systemSettingsAppName) → \(Self.accessibilityPaneName)"
            return
        }

        let originalPosition = CGEvent(source: nil)?.location ?? .zero
        let cursorPosition = AppSettings.shared.cursorPosition
        let cursorOffset = CGFloat(AppSettings.shared.cursorOffset)
        let otherFrames = availableDisplays
            .filter { $0.id != anchorDisplay.id }
            .map(\.frame)

        guard let targets = DockGeometry.relocationTargets(
            for: anchorDisplay.frame,
            otherFrames: otherFrames,
            dockPosition: dockPosition,
            cursorPosition: cursorPosition,
            cursorOffset: cursorOffset
        ) else {
            setTransientStatus("Cannot relocate dock - no exposed \(dockPosition.rawValue) edge on \(anchorDisplay.name)")
            return
        }

        guard tapState.tryBeginRelocation() else {
            return
        }

        var temporaryTapCreated = false
        if !tapState.hasEventTap {
            guard installEventTap() else {
                tapState.endRelocation()
                needsPermissionReset = true
                statusMessage = "Permission needs reset - remove and re-add app in \(Self.accessibilityPaneName)"
                return
            }
            temporaryTapCreated = true
        }

        let approachPoint = targets.approachPoint
        let edgePoint = targets.triggerPoint
        let targetDisplayID = anchorDisplay.id
        let displayName = anchorDisplay.name
        let marker = EventTapState.syntheticEventMarker

        statusMessage = "Relocating dock to \(displayName)..."
        NSCursor.hide()

        Task.detached(priority: .userInitiated) { [weak self] in
            let eventSource = CGEventSource(stateID: .hidSystemState)

            CGWarpMouseCursorPosition(approachPoint)
            try? await Task.sleep(for: .milliseconds(30))

            for i in 0..<8 {
                let progress = CGFloat(i) / 7.0
                let currentPoint = CGPoint(
                    x: approachPoint.x + (edgePoint.x - approachPoint.x) * progress,
                    y: approachPoint.y + (edgePoint.y - approachPoint.y) * progress
                )
                CGWarpMouseCursorPosition(currentPoint)
                if let moveEvent = CGEvent(
                    mouseEventSource: eventSource,
                    mouseType: .mouseMoved,
                    mouseCursorPosition: currentPoint,
                    mouseButton: .left
                ) {
                    moveEvent.setIntegerValueField(.eventSourceUserData, value: marker)
                    moveEvent.post(tap: .cghidEventTap)
                }
                try? await Task.sleep(for: .milliseconds(15))
            }

            for _ in 0..<10 {
                CGWarpMouseCursorPosition(edgePoint)
                if let moveEvent = CGEvent(
                    mouseEventSource: eventSource,
                    mouseType: .mouseMoved,
                    mouseCursorPosition: edgePoint,
                    mouseButton: .left
                ) {
                    moveEvent.setIntegerValueField(.eventSourceUserData, value: marker)
                    moveEvent.post(tap: .cghidEventTap)
                }
                try? await Task.sleep(for: .milliseconds(30))
            }

            CGWarpMouseCursorPosition(originalPosition)

            let target = self
            await MainActor.run {
                if let target {
                    target.finishRelocation(
                        targetDisplayID: targetDisplayID,
                        displayName: displayName,
                        temporaryTapCreated: temporaryTapCreated
                    )
                } else {
                    NSCursor.unhide()
                }
            }
        }
    }

    private func finishRelocation(targetDisplayID: CGDirectDisplayID, displayName: String, temporaryTapCreated: Bool) {
        tapState.endRelocation()

        if (temporaryTapCreated || shouldRemoveTapAfterRelocation) && !isMonitoring {
            removeEventTap()
            shouldRemoveTapAfterRelocation = false
        }

        NSCursor.unhide()

        Task { @MainActor [weak self] in
            // Give the Dock a moment to finish moving to the target display before reporting outcome.
            try? await Task.sleep(for: .milliseconds(350))
            guard let self else { return }
            if let currentDockDisplay = self.getCurrentDockDisplayID() {
                if currentDockDisplay == targetDisplayID {
                    self.setTransientStatus("Dock relocated to \(displayName)", resetAfter: 2.0)
                } else {
                    self.setTransientStatus("Could not move dock to \(displayName)", resetAfter: 3.0)
                }
            } else {
                self.setTransientStatus("Dock relocation attempted for \(displayName)", resetAfter: 2.0)
            }
        }
    }

    /// Gets the display ID where the Dock is currently located.
    /// Fallback order handles macOS 27+, where `com.apple.dock` returns 0 entries for `kAXWindowsAttribute`.
    private func getCurrentDockDisplayID() -> CGDirectDisplayID? {
        guard let dockApp = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else {
            return nil
        }

        let dockPID = dockApp.processIdentifier
        let dockElement = AXUIElementCreateApplication(dockPID)

        if let point = copyAXElementCenter(from: dockElement, attribute: kAXWindowsAttribute as CFString) {
            return availableDisplays.first { $0.frame.contains(point) }?.id
        }

        if let point = copyAXElementCenter(from: dockElement, attribute: kAXChildrenAttribute as CFString) {
            return availableDisplays.first { $0.frame.contains(point) }?.id
        }

        if let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] {
            for info in windowList {
                guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t,
                      ownerPID == dockPID,
                      let layer = info[kCGWindowLayer as String] as? Int,
                      layer == 20,
                      let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                      let bounds = CGRect(dictionaryRepresentation: boundsDict),
                      bounds.width > 0, bounds.height > 0 else {
                    continue
                }
                let center = CGPoint(x: bounds.midX, y: bounds.midY)
                if let display = availableDisplays.first(where: { $0.frame.contains(center) }) {
                    return display.id
                }
            }
        }

        return nil
    }

    private func copyAXElementCenter(from appElement: AXUIElement, attribute: CFString) -> CGPoint? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(appElement, attribute, &value)
        guard result == .success, let elements = value as? [AXUIElement] else {
            return nil
        }

        for element in elements {
            var positionValue: CFTypeRef?
            let posResult = AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionValue)
            guard posResult == .success,
                  let positionRef = positionValue,
                  CFGetTypeID(positionRef) == AXValueGetTypeID() else {
                continue
            }

            var position = CGPoint.zero
            let axPosition = positionRef as! AXValue
            guard AXValueGetValue(axPosition, .cgPoint, &position) else {
                continue
            }

            var sizeValue: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue) == .success,
               let sizeRef = sizeValue,
               CFGetTypeID(sizeRef) == AXValueGetTypeID() {
                var size = CGSize.zero
                let axSize = sizeRef as! AXValue
                if AXValueGetValue(axSize, .cgSize, &size), size.width > 0, size.height > 0 {
                    return CGPoint(x: position.x + size.width / 2, y: position.y + size.height / 2)
                }
            }

            return position
        }

        return nil
    }

    // MARK: - Display Enumeration

    private func getAllDisplays() -> [DisplayInfo] {
        var displays: [DisplayInfo] = []
        let maxDisplays: UInt32 = 16
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: Int(maxDisplays))
        var displayCount: UInt32 = 0

        guard CGGetActiveDisplayList(maxDisplays, &displayIDs, &displayCount) == .success else {
            return displays
        }

        let mainDisplayID = CGMainDisplayID()

        for i in 0..<Int(displayCount) {
            let displayID = displayIDs[i]
            let frame = CGDisplayBounds(displayID)
            guard frame.width > 0 && frame.height > 0 else { continue }

            let uuid = Self.getDisplayUUID(for: displayID)
            let serialNumber = Self.getSerialNumber(for: displayID)
            let name = getDisplayName(for: displayID)
            let isPrimary = displayID == mainDisplayID

            displays.append(DisplayInfo(
                id: displayID,
                uuid: uuid,
                serialNumber: serialNumber,
                frame: frame,
                name: name,
                isPrimary: isPrimary
            ))
        }

        displays.sort { lhs, rhs in
            if lhs.isPrimary != rhs.isPrimary { return lhs.isPrimary }
            return lhs.frame.minX < rhs.frame.minX
        }

        return displays
    }

    private func getDisplayName(for displayID: CGDirectDisplayID) -> String {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        if let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[key] as? CGDirectDisplayID) == displayID
        }) {
            let isPrimary = displayID == CGMainDisplayID()
            return isPrimary ? "\(screen.localizedName) (Primary)" : screen.localizedName
        }

        if displayID == CGMainDisplayID() { return "Primary Display" }
        let frame = CGDisplayBounds(displayID)
        let mainFrame = CGDisplayBounds(CGMainDisplayID())
        if frame.minX > mainFrame.maxX { return "Right Display" }
        if frame.maxX < mainFrame.minX { return "Left Display" }
        if frame.minY > mainFrame.maxY { return "Bottom Display" }
        if frame.maxY < mainFrame.minY { return "Top Display" }
        return "Secondary Display"
    }

    // MARK: - Display Reconfiguration

    private func setupDisplayConfigurationMonitoring() {
        guard !isDisplayCallbackRegistered else { return }
        if CGDisplayRegisterReconfigurationCallback(displayReconfigurationCallback, nil) == .success {
            isDisplayCallbackRegistered = true
        }
    }

    func handleDisplayConfigurationChange(displayID: CGDirectDisplayID, flags: CGDisplayChangeSummaryFlags) {
        if flags.contains(.addFlag) {
            setTransientStatus("New display detected - updating available displays")
            updateAvailableDisplays()

            let connectedDisplayUUID = Self.getDisplayUUID(for: displayID)

            var profileActivated = false
            if let profile = AppSettings.shared.findAutoActivateProfile(forDisplayUUID: connectedDisplayUUID) {
                let currentAnchorMatchesProfile = DisplayFingerprint.matches(
                    AppSettings.shared.selectedDisplayUUID,
                    profile.anchorDisplayUUID
                )
                if AppSettings.shared.activeProfileID != profile.id || !currentAnchorMatchesProfile {
                    AppSettings.shared.switchToProfile(profile)
                    setTransientStatus("Auto-activated profile: \(profile.name)")
                    profileActivated = true
                }
            }

            if !profileActivated {
                if AppSettings.shared.activeProfileID == nil &&
                    AppSettings.shared.defaultAnchorDisplay == .main {
                    let mainDisplayUUID = getMainDisplayUUID()
                    if anchorDisplayUUID != mainDisplayUUID {
                        anchorDisplayUUID = mainDisplayUUID
                        AppSettings.shared.selectedDisplayUUID = mainDisplayUUID
                        updateAnchoredDisplayName()
                        syncTapConfiguration()
                        setTransientStatus("Main display changed - anchoring to \(anchoredDisplay)")
                    }
                } else {
                    let userPreferredUUID = AppSettings.shared.selectedDisplayUUID
                    if isDisplayAvailable(uuid: userPreferredUUID),
                       let currentUUID = getCurrentUUID(matching: userPreferredUUID),
                       anchorDisplayUUID != currentUUID {
                        anchorDisplayUUID = currentUUID
                        updateAnchoredDisplayName()
                        syncTapConfiguration()
                        setTransientStatus("Preferred display reconnected - restoring anchor to \(anchoredDisplay)")

                        if currentUUID != userPreferredUUID {
                            AppSettings.shared.selectedDisplayUUID = currentUUID
                        }
                    }
                }

                if AppSettings.shared.autoRelocateDock {
                    scheduleRelocation(after: 1.0)
                }
            }
        } else if flags.contains(.removeFlag) {
            updateAvailableDisplays()

            let anchorStillAvailable = availableDisplays.contains { DisplayFingerprint.matches($0.uuid, anchorDisplayUUID) }
            if !anchorStillAvailable {
                let defaultUUID = getDefaultAnchorDisplayUUID()
                anchorDisplayUUID = defaultUUID
                updateAnchoredDisplayName()
                syncTapConfiguration()
                let defaultName = AppSettings.shared.defaultAnchorDisplay == .builtIn ? "Built-in" : "Primary"
                setTransientStatus("Anchor display disconnected - temporarily using \(defaultName)")
            } else {
                setTransientStatus("Display removed - updating available displays")
            }
        } else if flags.contains(.enabledFlag) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                self?.updateAvailableDisplays()
            }
        } else if flags.contains(.disabledFlag) {
            updateAvailableDisplays()
        } else if flags.contains(.movedFlag) || flags.contains(.desktopShapeChangedFlag) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self else { return }
                self.updateAvailableDisplays()
                self.setTransientStatus("Display arrangement updated", resetAfter: 2.0)
            }
        } else if flags.contains(.setMainFlag) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self else { return }
                self.updateAvailableDisplays()

                if AppSettings.shared.activeProfileID == nil &&
                    AppSettings.shared.defaultAnchorDisplay == .main {
                    let mainDisplayUUID = self.getMainDisplayUUID()
                    if self.anchorDisplayUUID != mainDisplayUUID {
                        self.anchorDisplayUUID = mainDisplayUUID
                        AppSettings.shared.selectedDisplayUUID = mainDisplayUUID
                        self.updateAnchoredDisplayName()
                        self.syncTapConfiguration()
                        self.setTransientStatus("Main display changed - anchoring to \(self.anchoredDisplay)")

                        if AppSettings.shared.autoRelocateDock {
                            self.scheduleRelocation(after: 0.5)
                        }
                    }
                }
            }
        } else if flags.contains(.setModeFlag) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.updateAvailableDisplays()
            }
        }
    }
}
