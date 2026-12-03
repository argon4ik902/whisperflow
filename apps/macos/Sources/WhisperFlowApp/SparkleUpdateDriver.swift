import AppKit
import Combine
import Foundation
import Sparkle
import WhisperFlow

@MainActor
final class SparkleUpdateDriver: NSObject, SPUUpdaterDelegate {
    let state: UpdateState

    private var controller: SPUStandardUpdaterController?
    private var canCheckCancellable: AnyCancellable?

    init(bundle: Bundle = .main) {
        let currentVersion = (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.state = UpdateState(
            currentVersion: (currentVersion?.isEmpty == false ? currentVersion! : "0.0.0-dev"),
            canCheckForUpdates: false,
            automaticallyChecksForUpdates: true
        )
        super.init()

        guard Self.isBundledForUpdates(bundle: bundle) else {
            return
        }

        let updaterController = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: self,
            userDriverDelegate: nil
        )
        self.controller = updaterController
        self.state.automaticallyChecksForUpdates = updaterController.updater.automaticallyChecksForUpdates
        self.canCheckCancellable = updaterController.updater.publisher(for: \.canCheckForUpdates)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] canCheck in
                self?.state.canCheckForUpdates = canCheck
            }
    }

    static func isBundledForUpdates(bundle: Bundle) -> Bool {
        guard bundle.bundleURL.pathExtension == "app" else {
            return false
        }
        guard
            let feedURL = bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String,
            !feedURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            let publicKey = bundle.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
            !publicKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return false
        }
        return true
    }

    func checkForUpdates() {
        guard let controller else { return }
        NSApp.activate(ignoringOtherApps: true)
        controller.checkForUpdates(nil)
    }

    func setAutomaticallyChecksForUpdates(_ enabled: Bool) {
        state.automaticallyChecksForUpdates = enabled
        controller?.updater.automaticallyChecksForUpdates = enabled
    }

    nonisolated func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        let version = item.displayVersionString
        Task { @MainActor [weak self] in
            self?.state.markUpdateAvailable(version: version)
        }
    }

    nonisolated func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        Task { @MainActor [weak self] in
            self?.state.clearAvailableUpdate()
        }
    }
}
