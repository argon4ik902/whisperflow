import AppKit
import AVFoundation
import ApplicationServices
import SwiftUI

public enum SidebarSection: String, CaseIterable, Identifiable, Hashable, Sendable {
    case home
    case history
    case dictionary
    case settings

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .home: return "Главная"
        case .history: return "История"
        case .dictionary: return "Словарь"
        case .settings: return "Настройки"
        }
    }

    public var systemImage: String {
        switch self {
        case .home: return "house"
        case .history: return "clock.arrow.circlepath"
        case .dictionary: return "character.book.closed"
        case .settings: return "gearshape"
        }
    }
}

public enum SettingsTab: String, CaseIterable, Identifiable, Hashable, Sendable {
    case indicator
    case hotkeys
    case permissions
    case ai
    case updates

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .indicator: return "Индикатор"
        case .hotkeys: return "Горячие клавиши"
        case .permissions: return "Разрешения"
        case .ai: return "ИИ-обработка"
        case .updates: return "Обновления"
        }
    }
}

@MainActor
private final class MainWindowPermissionState: ObservableObject {
    @Published var microphoneAuthorized = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    @Published var accessibilityGranted = AXIsProcessTrusted()

    var permissionsMissing: Bool {
        !microphoneAuthorized || !accessibilityGranted
    }

    func refresh() {
        microphoneAuthorized = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        accessibilityGranted = AXIsProcessTrusted()
    }
}

public struct MainWindowView: View {
    @ObservedObject private var appState: AppState
    @ObservedObject private var updateState: UpdateState
    @Binding private var selectedSection: SidebarSection
    @Binding private var selectedSettingsTab: SettingsTab
    @StateObject private var permissionState = MainWindowPermissionState()

    private let statusDescription: String
    private let hotkeyTapActive: Bool
    private let onPermissionsRefreshed: () -> Void
    private let onHotkeyCaptureActiveChanged: (Bool) -> Void
    private let onPasteLast: () -> Void
    private let onPasteText: (String) -> Void
    private let onDownloadLocalLLM: () -> Void
    private let onDeleteLocalLLM: () -> Void
    private let onCheckForUpdates: () -> Void
    private let onToggleAutomaticChecks: (Bool) -> Void

    public init(
        appState: AppState,
        updateState: UpdateState,
        selectedSection: Binding<SidebarSection>,
        selectedSettingsTab: Binding<SettingsTab>,
        statusDescription: String,
        hotkeyTapActive: Bool,
        onPermissionsRefreshed: @escaping () -> Void = {},
        onHotkeyCaptureActiveChanged: @escaping (Bool) -> Void = { _ in },
        onPasteLast: @escaping () -> Void = {},
        onPasteText: @escaping (String) -> Void = { _ in },
        onDownloadLocalLLM: @escaping () -> Void = {},
        onDeleteLocalLLM: @escaping () -> Void = {},
        onCheckForUpdates: @escaping () -> Void = {},
        onToggleAutomaticChecks: @escaping (Bool) -> Void = { _ in }
    ) {
        self.appState = appState
        self.updateState = updateState
        self._selectedSection = selectedSection
        self._selectedSettingsTab = selectedSettingsTab
        self.statusDescription = statusDescription
        self.hotkeyTapActive = hotkeyTapActive
        self.onPermissionsRefreshed = onPermissionsRefreshed
        self.onHotkeyCaptureActiveChanged = onHotkeyCaptureActiveChanged
        self.onPasteLast = onPasteLast
        self.onPasteText = onPasteText
        self.onDownloadLocalLLM = onDownloadLocalLLM
        self.onDeleteLocalLLM = onDeleteLocalLLM
        self.onCheckForUpdates = onCheckForUpdates
        self.onToggleAutomaticChecks = onToggleAutomaticChecks
    }

    private var permissionsMissing: Bool {
        permissionState.permissionsMissing
    }

    public var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            detailContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .windowBackgroundColor))
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 760, idealWidth: 880, minHeight: 540, idealHeight: 620)
        .onAppear {
            refreshPermissionBadges()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshPermissionBadges()
            onPermissionsRefreshed()
        }
    }

    private var sidebar: some View {
        List(selection: Binding<SidebarSection?>(
            get: { selectedSection },
            set: { if let value = $0 { selectedSection = value } }
        )) {
            Section {
                sidebarRow(.home)
                sidebarRow(.history, badge: appState.history.isEmpty ? nil : "\(appState.history.count)")
                sidebarRow(.dictionary, badge: appState.glossary.isEmpty ? nil : "\(appState.glossary.count)")
            }

            Section {
                sidebarRow(
                    .settings,
                    indicatorColor: permissionsMissing ? .orange : (updateState.hasAvailableUpdate ? .blue : nil)
                )
            }
        }
        .listStyle(.sidebar)
        .navigationSplitViewColumnWidth(min: 195, ideal: 215, max: 245)
        .safeAreaInset(edge: .bottom) {
            VStack(alignment: .leading, spacing: 6) {
                Divider()
                HStack(spacing: 8) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 8, height: 8)
                    Text(statusDescription)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
                .padding(.top, 4)
            }
        }
    }

    private func sidebarRow(
        _ section: SidebarSection,
        badge: String? = nil,
        indicatorColor: Color? = nil
    ) -> some View {
        HStack {
            Label(section.title, systemImage: section.systemImage)
            Spacer()
            if let badge {
                Text(badge)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Color.secondary.opacity(0.14))
                    .clipShape(Capsule())
            }
            if let indicatorColor {
                Circle()
                    .fill(indicatorColor)
                    .frame(width: 7, height: 7)
            }
        }
        .tag(section)
    }

    @ViewBuilder
    private var detailContent: some View {
        switch selectedSection {
        case .home:
            HomeView(
                appState: appState,
                updateState: updateState,
                statusDescription: statusDescription,
                statusColor: statusColor,
                permissionsMissing: permissionsMissing,
                onOpenPermissions: {
                    selectedSettingsTab = .permissions
                    selectedSection = .settings
                },
                onOpenAISettings: {
                    selectedSettingsTab = .ai
                    selectedSection = .settings
                },
                onOpenHistory: {
                    selectedSection = .history
                },
                onPasteLast: onPasteLast,
                onDownloadLocalLLM: onDownloadLocalLLM,
                onCheckForUpdates: onCheckForUpdates
            )

        case .history:
            HistoryView(
                appState: appState,
                onPasteLast: onPasteLast,
                onPasteText: onPasteText
            )

        case .dictionary:
            DictionaryView(appState: appState)

        case .settings:
            SettingsView(
                appState: appState,
                updateState: updateState,
                selectedTab: $selectedSettingsTab,
                onPermissionsRefreshed: {
                    refreshPermissionBadges()
                    onPermissionsRefreshed()
                },
                onHotkeyCaptureActiveChanged: onHotkeyCaptureActiveChanged,
                onDownloadLocalLLM: onDownloadLocalLLM,
                onDeleteLocalLLM: onDeleteLocalLLM,
                onCheckForUpdates: onCheckForUpdates,
                onToggleAutomaticChecks: onToggleAutomaticChecks
            )
        }
    }

    private var statusColor: Color {
        if permissionsMissing || !hotkeyTapActive {
            return .orange
        }
        switch appState.phase {
        case .recordingHold, .recordingToggle:
            return .red
        case .processing:
            return .blue
        case .idle:
            return appState.loadedModel != nil ? .green : .secondary
        }
    }

    private func refreshPermissionBadges() {
        permissionState.refresh()
    }
}
