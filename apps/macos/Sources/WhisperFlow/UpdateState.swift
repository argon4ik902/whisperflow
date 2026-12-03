import Combine
import Foundation

@MainActor
public final class UpdateState: ObservableObject {
    @Published public var currentVersion: String
    @Published public var availableVersion: String?
    @Published public var canCheckForUpdates: Bool
    @Published public var automaticallyChecksForUpdates: Bool

    public init(
        currentVersion: String = "0.1.0",
        availableVersion: String? = nil,
        canCheckForUpdates: Bool = false,
        automaticallyChecksForUpdates: Bool = true
    ) {
        self.currentVersion = currentVersion
        self.availableVersion = availableVersion
        self.canCheckForUpdates = canCheckForUpdates
        self.automaticallyChecksForUpdates = automaticallyChecksForUpdates
    }

    public var hasAvailableUpdate: Bool {
        availableVersion != nil
    }

    public var statusLabel: String {
        if let availableVersion {
            return "Update v\(availableVersion) available"
        }
        return "Up to date"
    }

    public func markUpdateAvailable(version: String) {
        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        availableVersion = trimmed
    }

    public func clearAvailableUpdate() {
        availableVersion = nil
    }
}
