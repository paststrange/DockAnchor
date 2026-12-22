//
//  DockAnchorApp.swift
//  DockAnchor
//
//  Created by Bradley Wyatt on 7/2/25.
//

import SwiftUI
import Cocoa
import Combine

@MainActor
final class WindowHiderDelegate: NSObject, NSWindowDelegate {
    private var appSettings: AppSettings?

    func setup(appSettings: AppSettings) {
        self.appSettings = appSettings
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)

        if appSettings?.hideFromDock == true {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                NSApp.setActivationPolicy(.accessory)
            }
        }

        return false
    }
}

@main
struct DockAnchorApp: App {
    @ObservedObject private var appSettings = AppSettings.shared
    @ObservedObject private var dockMonitor = DockMonitor.shared
    @ObservedObject private var menuBarManager = MenuBarManager.shared
    @ObservedObject private var updateChecker = UpdateChecker.shared

    @NSApplicationDelegateAdaptor(ApplicationDelegate.self) var appDelegate
    private let windowHiderDelegate = WindowHiderDelegate()

    var body: some Scene {
        Window("DockAnchor", id: "main") {
            RootWindowView(
                windowHiderDelegate: windowHiderDelegate,
                appSettings: appSettings,
                dockMonitor: dockMonitor,
                menuBarManager: menuBarManager,
                updateChecker: updateChecker
            )
            .preferredColorScheme(appSettings.appTheme.colorScheme)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Show DockAnchor") {
                    menuBarManager.showMainWindow()
                }
                .keyboardShortcut("d", modifiers: [.command, .option])

                Divider()

                Button(dockMonitor.isActive ? "Stop Protection" : "Start Protection") {
                    if dockMonitor.isActive {
                        dockMonitor.stopMonitoring()
                    } else {
                        dockMonitor.startMonitoring()
                    }
                }
                .keyboardShortcut("p", modifiers: [.command, .option])
            }
        }
    }
}

/// Bridges SwiftUI's `openWindow` environment action into `MenuBarManager` so closed/released windows can be reopened.
private struct RootWindowView: View {
    @Environment(\.openWindow) private var openWindow
    let windowHiderDelegate: WindowHiderDelegate
    @ObservedObject var appSettings: AppSettings
    @ObservedObject var dockMonitor: DockMonitor
    @ObservedObject var menuBarManager: MenuBarManager
    @ObservedObject var updateChecker: UpdateChecker

    var body: some View {
        ContentView()
            .environmentObject(appSettings)
            .environmentObject(dockMonitor)
            .environmentObject(updateChecker)
            .onAppear {
                windowHiderDelegate.setup(appSettings: appSettings)
                menuBarManager.openMainWindowHandler = {
                    openWindow(id: "main")
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .showMainWindowRequested)) { _ in
                openWindow(id: "main")
            }
            .background(WindowAccessor { window in
                window?.delegate = windowHiderDelegate
            })
    }
}

@MainActor
final class ApplicationDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    private var appSettings: AppSettings { AppSettings.shared }
    private var dockMonitor: DockMonitor { DockMonitor.shared }
    private var menuBarManager: MenuBarManager { MenuBarManager.shared }
    private var updateChecker: UpdateChecker { UpdateChecker.shared }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(updateDockVisibility),
            name: .dockVisibilityChanged,
            object: nil
        )

        menuBarManager.setup(appSettings: appSettings, dockMonitor: dockMonitor, updateChecker: updateChecker)
        updateActivationPolicy()

        let hasPermissions = dockMonitor.requestAccessibilityPermissions()
        if hasPermissions {
            dockMonitor.changeAnchorDisplay(toUUID: appSettings.selectedDisplayUUID)

            if appSettings.runInBackground {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                    self?.dockMonitor.startMonitoring()
                }
            }

            if appSettings.autoRelocateDock {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                    self?.dockMonitor.relocateDockToAnchoredDisplay()
                }
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            self?.updateChecker.checkForUpdates()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ app: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        updateChecker.checkForUpdates()

        if flag {
            menuBarManager.showMainWindow()
            return false
        }

        for window in NSApp.windows {
            guard window.level == .normal,
                  window.frame.width > 100 && window.frame.height > 100 else {
                continue
            }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return false
        }

        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        dockMonitor.cleanup()
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func updateDockVisibility() {
        updateActivationPolicy()
    }

    private func updateActivationPolicy() {
        let newPolicy: NSApplication.ActivationPolicy = appSettings.hideFromDock ? .accessory : .regular
        NSApp.setActivationPolicy(newPolicy)

        DispatchQueue.main.async { [weak self] in
            if !(self?.appSettings.hideFromDock ?? false) {
                NSApp.activate()
            }
            self?.menuBarManager.ensureStatusBarVisible()
        }
    }
}

@MainActor
final class MenuBarManager: NSObject, ObservableObject {
    static let shared = MenuBarManager()

    var openMainWindowHandler: (() -> Void)?

    private var statusItem: NSStatusItem?
    private var appSettings: AppSettings?
    private var dockMonitor: DockMonitor?
    private var updateChecker: UpdateChecker?
    private var settingsCancellables = Set<AnyCancellable>()
    private var menuCancellables = Set<AnyCancellable>()
    private var isSetup = false

    func setup(appSettings: AppSettings, dockMonitor: DockMonitor, updateChecker: UpdateChecker) {
        self.appSettings = appSettings
        self.dockMonitor = dockMonitor
        self.updateChecker = updateChecker

        if appSettings.showStatusIcon {
            setupStatusBar()
        }

        guard !isSetup else { return }
        isSetup = true

        appSettings.$showStatusIcon
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] showIcon in
                if showIcon {
                    self?.setupStatusBar()
                } else {
                    self?.removeStatusBar()
                }
            }
            .store(in: &settingsCancellables)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDisplaysChanged),
            name: .displaysDidChange,
            object: nil
        )
    }

    @objc private func handleDisplaysChanged() {
        updateDisplaySubmenu()
    }

    private func setupStatusBar() {
        removeStatusBar()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem?.button {
            button.image = NSImage(systemSymbolName: "dock.rectangle", accessibilityDescription: "DockAnchor")
            button.toolTip = "DockAnchor"
        }

        setupStatusMenu()
    }

    private func removeStatusBar() {
        menuCancellables.removeAll()
        if let statusItem {
            NSStatusBar.system.removeStatusItem(statusItem)
            self.statusItem = nil
        }
    }

    private func setupStatusMenu() {
        guard let dockMonitor, let appSettings else { return }

        menuCancellables.removeAll()
        let menu = NSMenu()

        // Status indicator
        let statusMenuItem = NSMenuItem()
        updateStatusMenuItem(statusMenuItem, isActive: dockMonitor.isActive)
        statusMenuItem.isEnabled = false
        menu.addItem(statusMenuItem)

        // Current anchor display
        let anchorMenuItem = NSMenuItem()
        anchorMenuItem.title = "📍 \(dockMonitor.anchoredDisplay)"
        anchorMenuItem.isEnabled = false
        menu.addItem(anchorMenuItem)

        menu.addItem(NSMenuItem.separator())

        // Toggle protection
        let toggleMenuItem = NSMenuItem(
            title: dockMonitor.isActive ? "Stop Protection" : "Start Protection",
            action: #selector(toggleProtection),
            keyEquivalent: ""
        )
        toggleMenuItem.target = self
        menu.addItem(toggleMenuItem)

        menu.addItem(NSMenuItem.separator())

        // Quick display selection submenu
        let displayMenuItem = NSMenuItem(title: "Anchor to Display", action: nil, keyEquivalent: "")
        displayMenuItem.submenu = buildDisplaySubmenu(dockMonitor: dockMonitor, appSettings: appSettings)
        menu.addItem(displayMenuItem)

        // Theme submenu
        let themeSubmenu = NSMenu()
        for theme in AppTheme.allCases {
            let themeItem = NSMenuItem(
                title: theme.rawValue,
                action: #selector(selectTheme(_:)),
                keyEquivalent: ""
            )
            themeItem.target = self
            themeItem.representedObject = theme
            themeItem.state = theme == appSettings.appTheme ? .on : .off
            themeSubmenu.addItem(themeItem)
        }

        let themeMenuItem = NSMenuItem(title: "Theme", action: nil, keyEquivalent: "")
        themeMenuItem.submenu = themeSubmenu
        menu.addItem(themeMenuItem)

        // Profiles submenu
        let profilesMenuItem = NSMenuItem(title: "Profiles", action: nil, keyEquivalent: "")
        profilesMenuItem.submenu = buildProfilesSubmenu(appSettings: appSettings)
        menu.addItem(profilesMenuItem)

        menu.addItem(NSMenuItem.separator())

        // Check for updates
        let updateMenuItem = NSMenuItem(
            title: "Check for Updates",
            action: #selector(checkForUpdates),
            keyEquivalent: ""
        )
        updateMenuItem.target = self
        menu.addItem(updateMenuItem)

        // Repository & Issues
        let feedbackMenuItem = NSMenuItem(
            title: "GitHub & Issues",
            action: #selector(openFeedback),
            keyEquivalent: ""
        )
        feedbackMenuItem.target = self
        menu.addItem(feedbackMenuItem)

        // Show main window
        let showMenuItem = NSMenuItem(
            title: "Show DockAnchor",
            action: #selector(showMainWindow),
            keyEquivalent: ""
        )
        showMenuItem.target = self
        menu.addItem(showMenuItem)

        menu.addItem(NSMenuItem.separator())

        // Quit
        let quitMenuItem = NSMenuItem(
            title: "Quit DockAnchor",
            action: #selector(quitApp),
            keyEquivalent: "q"
        )
        quitMenuItem.target = self
        menu.addItem(quitMenuItem)

        statusItem?.menu = menu

        dockMonitor.$isActive
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isActive in
                self?.updateStatusMenuItem(statusMenuItem, isActive: isActive)
                toggleMenuItem.title = isActive ? "Stop Protection" : "Start Protection"
            }
            .store(in: &menuCancellables)

        dockMonitor.$anchoredDisplay
            .receive(on: DispatchQueue.main)
            .sink { [weak self] displayName in
                anchorMenuItem.title = "📍 \(displayName)"
                self?.refreshDisplaySubmenu()
            }
            .store(in: &menuCancellables)

        dockMonitor.$statusMessage
            .receive(on: DispatchQueue.main)
            .sink { [weak self] message in
                self?.statusItem?.button?.toolTip = "DockAnchor - \(message)"
            }
            .store(in: &menuCancellables)

        dockMonitor.$availableDisplays
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateDisplaySubmenu()
            }
            .store(in: &menuCancellables)

        appSettings.$profiles
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshProfilesSubmenu()
            }
            .store(in: &menuCancellables)

        appSettings.$activeProfileID
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshProfilesSubmenu()
            }
            .store(in: &menuCancellables)

        appSettings.$appTheme
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshThemeSubmenu()
            }
            .store(in: &menuCancellables)
    }

    private func updateStatusMenuItem(_ item: NSMenuItem, isActive: Bool) {
        item.title = isActive ? "🟢 Protection Active" : "🔴 Protection Inactive"
    }

    private func buildDisplaySubmenu(dockMonitor: DockMonitor, appSettings: AppSettings) -> NSMenu {
        let submenu = NSMenu()
        for display in dockMonitor.availableDisplays {
            let displayItem = NSMenuItem(
                title: display.name,
                action: #selector(selectDisplay(_:)),
                keyEquivalent: ""
            )
            displayItem.target = self
            displayItem.representedObject = display.uuid
            displayItem.state = DisplayFingerprint.matches(display.uuid, appSettings.selectedDisplayUUID) ? .on : .off
            submenu.addItem(displayItem)
        }
        return submenu
    }

    private func buildProfilesSubmenu(appSettings: AppSettings) -> NSMenu {
        let submenu = NSMenu()
        if appSettings.profiles.isEmpty {
            let noProfilesItem = NSMenuItem(title: "No Profiles", action: nil, keyEquivalent: "")
            noProfilesItem.isEnabled = false
            submenu.addItem(noProfilesItem)
        } else {
            for profile in appSettings.profiles {
                let title = profile.autoActivate ? "⚡ \(profile.name)" : profile.name
                let profileItem = NSMenuItem(
                    title: title,
                    action: #selector(selectProfile(_:)),
                    keyEquivalent: ""
                )
                profileItem.target = self
                profileItem.representedObject = profile.id
                profileItem.state = profile.id == appSettings.activeProfileID ? .on : .off
                submenu.addItem(profileItem)
            }
        }
        return submenu
    }

    private func refreshDisplaySubmenu() {
        guard let menu = statusItem?.menu,
              let displayMenuItem = menu.item(withTitle: "Anchor to Display"),
              let submenu = displayMenuItem.submenu,
              let selectedUUID = appSettings?.selectedDisplayUUID else { return }

        for item in submenu.items {
            if let displayUUID = item.representedObject as? String {
                item.state = DisplayFingerprint.matches(displayUUID, selectedUUID) ? .on : .off
            }
        }
    }

    private func updateDisplaySubmenu() {
        guard let menu = statusItem?.menu,
              let displayMenuItem = menu.item(withTitle: "Anchor to Display"),
              let dockMonitor,
              let appSettings else { return }

        displayMenuItem.submenu = buildDisplaySubmenu(dockMonitor: dockMonitor, appSettings: appSettings)
    }

    private func refreshProfilesSubmenu() {
        guard let menu = statusItem?.menu,
              let profilesMenuItem = menu.item(withTitle: "Profiles"),
              let appSettings else { return }

        profilesMenuItem.submenu = buildProfilesSubmenu(appSettings: appSettings)
    }

    private func refreshThemeSubmenu() {
        guard let menu = statusItem?.menu,
              let themeMenuItem = menu.item(withTitle: "Theme"),
              let submenu = themeMenuItem.submenu else { return }

        for item in submenu.items {
            if let theme = item.representedObject as? AppTheme {
                item.state = theme == appSettings?.appTheme ? .on : .off
            }
        }
    }

    @objc private func toggleProtection() {
        guard let dockMonitor else { return }
        if dockMonitor.isActive {
            dockMonitor.stopMonitoring()
        } else {
            dockMonitor.startMonitoring()
        }
    }

    @objc private func selectDisplay(_ sender: NSMenuItem) {
        guard let displayUUID = sender.representedObject as? String else { return }
        appSettings?.selectedDisplayUUID = displayUUID
    }

    @objc private func selectTheme(_ sender: NSMenuItem) {
        guard let theme = sender.representedObject as? AppTheme else { return }
        appSettings?.appTheme = theme
        refreshThemeSubmenu()
    }

    @objc private func selectProfile(_ sender: NSMenuItem) {
        guard let profileID = sender.representedObject as? UUID,
              let profile = appSettings?.profiles.first(where: { $0.id == profileID }) else { return }
        appSettings?.switchToProfile(profile)
        refreshProfilesSubmenu()
    }

    @objc private func checkForUpdates() {
        updateChecker?.checkForUpdates(isManual: true)
    }

    @objc private func openFeedback() {
        if let url = URL(string: UpdateChecker.repositoryURLString) {
            NSWorkspace.shared.open(url)
        }
    }

    @objc func showMainWindow() {
        if !(appSettings?.hideFromDock ?? false) {
            NSApp.setActivationPolicy(.regular)
        }

        NSApp.activate()

        for window in NSApp.windows {
            guard window.level == .normal,
                  window.className.contains("NSWindow") || window.className.contains("SwiftUI"),
                  window.frame.width > 100 && window.frame.height > 100 else {
                continue
            }

            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }

        if let openMainWindowHandler {
            openMainWindowHandler()
        } else {
            NotificationCenter.default.post(name: .showMainWindowRequested, object: nil)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            NSApp.activate()
            for window in NSApp.windows where window.level == .normal && window.frame.width > 100 {
                window.makeKeyAndOrderFront(nil)
                break
            }
        }
    }

    @objc private func quitApp() {
        dockMonitor?.stopMonitoring(forceRemoveTap: true)
        NSApp.terminate(nil)
    }

    func ensureStatusBarVisible() {
        if statusItem == nil && (appSettings?.showStatusIcon ?? true) {
            setupStatusBar()
        }
    }
}

struct WindowAccessor: NSViewRepresentable {
    var callback: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            self.callback(view.window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
