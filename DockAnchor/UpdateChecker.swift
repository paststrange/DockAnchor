import Foundation
import SwiftUI

struct GitHubRelease: Codable, Sendable {
    let tag_name: String
    let name: String
    let html_url: String
    let body: String
    let published_at: String
}

@MainActor
final class UpdateChecker: ObservableObject {
    static let shared = UpdateChecker()
    static let repositoryURLString = "https://github.com/paststrange/DockAnchor"

    @Published var isLoading = false
    @Published var lastChecked: Date?

    private let currentVersion: String
    private let githubURL = "https://api.github.com/repos/paststrange/DockAnchor/releases/latest"

    init() {
        if let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String {
            self.currentVersion = version
        } else {
            self.currentVersion = "2.1.0"
        }
    }

    func checkForUpdates(isManual: Bool = false) {
        guard let url = URL(string: githubURL) else {
            return
        }

        isLoading = true

        var request = URLRequest(url: url)
        request.setValue("application/vnd.github.v3+json", forHTTPHeaderField: "Accept")

        Task { [weak self] in
            defer { self?.isLoading = false }

            do {
                let (data, response) = try await URLSession.shared.data(for: request)

                if let httpResponse = response as? HTTPURLResponse,
                   !(200...299).contains(httpResponse.statusCode) {
                    print("Update check failed with HTTP status \(httpResponse.statusCode)")
                    if isManual {
                        self?.showErrorNotification(message: "Could not check for updates (HTTP \(httpResponse.statusCode)).")
                    }
                    return
                }

                let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
                self?.processRelease(release, isManual: isManual)
            } catch let error as DecodingError {
                print("Failed to decode GitHub release: \(error)")
                if isManual {
                    self?.showErrorNotification(message: "Could not check for updates. Invalid response from server.")
                }
            } catch {
                print("Update check failed: \(error)")
                if isManual {
                    self?.showErrorNotification(message: "Could not check for updates. Please check your internet connection.")
                }
            }
        }
    }

    private func processRelease(_ release: GitHubRelease, isManual: Bool) {
        let latestVersion = release.tag_name.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"^[vV]"#, with: "", options: .regularExpression)

        if Self.isNewerVersion(latestVersion, than: currentVersion) {
            showUpdateNotification(latestVersion: latestVersion, url: release.html_url)
        } else if isManual {
            showNoUpdateNotification()
        }

        lastChecked = Date()
    }

    /// Compares semantic versions numerically (pads missing patch segments with 0).
    /// Pre-release tags (containing `-`) are ignored as update targets for stable builds.
    nonisolated static func isNewerVersion(_ latestVersion: String, than currentVersion: String) -> Bool {
        let cleanLatest = stripLeadingV(latestVersion)
        let cleanCurrent = stripLeadingV(currentVersion)

        // Do not nag users with pre-release tags as newer updates
        if cleanLatest.contains("-") {
            return false
        }

        guard let latestComponents = parseNumericComponents(cleanLatest),
              let currentComponents = parseNumericComponents(cleanCurrent) else {
            return false
        }

        let maxCount = max(latestComponents.count, currentComponents.count)
        for index in 0..<maxCount {
            let latestValue = index < latestComponents.count ? latestComponents[index] : 0
            let currentValue = index < currentComponents.count ? currentComponents[index] : 0
            if latestValue != currentValue {
                return latestValue > currentValue
            }
        }

        return false
    }

    nonisolated private static func stripLeadingV(_ version: String) -> String {
        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            return String(trimmed.dropFirst())
        }
        return trimmed
    }

    nonisolated private static func parseNumericComponents(_ version: String) -> [Int]? {
        let core = version.split(separator: "+", maxSplits: 1)[0]
            .split(separator: "-", maxSplits: 1)[0]
        let parts = core.split(separator: ".")
        guard parts.count >= 2 else {
            return nil
        }

        var numbers: [Int] = []
        numbers.reserveCapacity(parts.count)
        for part in parts {
            guard let value = Int(part), value >= 0 else {
                return nil
            }
            numbers.append(value)
        }
        return numbers
    }

    private func showUpdateNotification(latestVersion: String, url: String) {
        let alert = NSAlert()
        alert.messageText = "Update Available"
        alert.informativeText = "Version \(latestVersion) is available. You are running \(currentVersion)."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Download Update")
        alert.addButton(withTitle: "Cancel")
        let response = alert.runModal()
        if response == .alertFirstButtonReturn, let updateURL = URL(string: url) {
            NSWorkspace.shared.open(updateURL)
        }
    }

    private func showNoUpdateNotification() {
        let alert = NSAlert()
        alert.messageText = "No Updates Available"
        alert.informativeText = "You are already running the latest version of DockAnchor (\(currentVersion))."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private func showErrorNotification(message: String) {
        let alert = NSAlert()
        alert.messageText = "Update Check Failed"
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}
