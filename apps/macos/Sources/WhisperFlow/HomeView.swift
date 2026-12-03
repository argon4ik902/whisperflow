import AppKit
import SwiftUI

@MainActor
private final class HomeViewModel: ObservableObject {
    @Published var apiKeyInput = ""
    @Published var hasStoredAPIKey = false
    @Published var apiKeyMessage: String?
    @Published var copiedLast = false

    func loadKeychainState() {
        if let existing = KeychainStore.loadAPIKey(), !existing.isEmpty {
            hasStoredAPIKey = true
            apiKeyInput = existing
        } else {
            hasStoredAPIKey = false
            apiKeyInput = ""
        }
    }

    func saveAPIKey() {
        let trimmed = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try KeychainStore.saveAPIKey(trimmed)
            hasStoredAPIKey = true
            apiKeyMessage = "API-ключ сохранён."
        } catch {
            apiKeyMessage = "Не удалось сохранить API-ключ: \(error)"
        }
    }

    func clearAPIKey() {
        KeychainStore.deleteAPIKey()
        apiKeyInput = ""
        hasStoredAPIKey = false
        apiKeyMessage = "API-ключ удалён."
    }

    func copyLast(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedLast = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            self?.copiedLast = false
        }
    }
}

struct HomeView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var updateState: UpdateState
    @StateObject private var viewModel = HomeViewModel()

    let statusDescription: String
    let statusColor: Color
    let permissionsMissing: Bool
    let onOpenPermissions: () -> Void
    let onOpenAISettings: () -> Void
    let onOpenHistory: () -> Void
    let onPasteLast: () -> Void
    let onDownloadLocalLLM: () -> Void
    let onCheckForUpdates: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header

                if permissionsMissing {
                    permissionsBanner
                }

                if let available = updateState.availableVersion {
                    updateBanner(version: available)
                }

                lastTranscriptionCard
                llmProcessingCard
            }
            .padding(24)
            .frame(maxWidth: 760, alignment: .leading)
        }
        .onAppear {
            viewModel.loadKeychainState()
        }
    }

    private var header: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Главная")
                    .font(.title2.bold())
                Text("Локальная голосовая диктовка на вашем Mac")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            HStack(spacing: 6) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                Text(statusDescription)
                    .font(.caption.weight(.semibold))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(statusColor.opacity(0.14))
            .foregroundStyle(statusColor)
            .clipShape(Capsule())
        }
    }

    private var permissionsBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.shield.fill")
                .font(.title3)
                .foregroundStyle(.orange)

            VStack(alignment: .leading, spacing: 2) {
                Text("Требуются разрешения macOS")
                    .font(.headline)
                Text("Для диктовки и вставки текста выдайте доступ к Микрофону и Универсальному доступу.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button("Настроить") {
                onOpenPermissions()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(14)
        .background(Color.orange.opacity(0.10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.orange.opacity(0.28), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func updateBanner(version: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.title3)
                .foregroundStyle(Color.accentColor)

            VStack(alignment: .leading, spacing: 2) {
                Text("Доступно обновление v\(version)")
                    .font(.headline)
                Text("Настройки, словарь, API-ключ и разрешения сохранятся после обновления.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button("Обновить") {
                onCheckForUpdates()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(14)
        .background(Color.accentColor.opacity(0.10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.accentColor.opacity(0.28), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private var lastTranscriptionCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Последний перевод", systemImage: "text.bubble")
                    .font(.headline)
                Spacer()
                if !appState.history.isEmpty {
                    Button("Вся история") {
                        onOpenHistory()
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }
            }

            if let latest = appState.history.first {
                Text(latest.finalText)
                    .font(.body)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(Color(nsColor: .textBackgroundColor).opacity(0.6))
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                HStack(spacing: 10) {
                    Button {
                        onPasteLast()
                    } label: {
                        Label(
                            "Вставить последний (\(appState.pasteLastHotkey.displayString))",
                            systemImage: "doc.on.clipboard"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Button(viewModel.copiedLast ? "Скопировано" : "Копировать") {
                        viewModel.copyLast(latest.finalText)
                    }
                    .controlSize(.small)

                    Spacer()

                    Text(latest.timestamp, style: .time)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Диктовок пока нет. Удерживайте или нажмите горячую клавишу, чтобы начать говорить:")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    HStack(spacing: 12) {
                        hotkeyChip(title: "Удерживать", combo: appState.holdHotkey.displayString)
                        hotkeyChip(title: "Переключатель", combo: appState.toggleHotkey.displayString)
                        hotkeyChip(title: "Вставить последний", combo: appState.pasteLastHotkey.displayString)
                    }
                }
            }
        }
        .padding(16)
        .background(Color(nsColor: .controlBackgroundColor))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private var llmProcessingCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Label("ИИ-обработка текста", systemImage: "sparkles")
                        .font(.headline)
                    Text("Автоматическая пунктуация, исправление оговорок и терминов из словаря")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("Включить ИИ-обработку", isOn: $appState.llmEnabled)
                    .toggleStyle(.switch)
                    .labelsHidden()
            }

            Divider()

            Picker("Источник ИИ", selection: $appState.llmProvider) {
                ForEach(LLMProvider.allCases) { provider in
                    Text(provider.displayName).tag(provider)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if appState.llmProvider == .local {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(AppState.localLLMDisplayName) (4-bit GGUF, без thinking)")
                                .font(.subheadline.weight(.medium))
                            Text(
                                appState.isLocalLLMInstalled
                                    ? "Установлена • Работает полностью оффлайн на Metal GPU"
                                    : "Размер \(AppState.localLLMSizeLabel) • Работает оффлайн без API-ключей"
                            )
                            .font(.caption)
                            .foregroundStyle(appState.isLocalLLMInstalled ? .green : .secondary)
                        }

                        Spacer()

                        if !appState.isLocalLLMInstalled && appState.localLLMDownloadProgress == nil {
                            Button("Установить (\(AppState.localLLMSizeLabel))") {
                                onDownloadLocalLLM()
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(!appState.workerReady)
                        }
                    }

                    if let progress = appState.localLLMDownloadProgress {
                        VStack(alignment: .leading, spacing: 4) {
                            ProgressView(value: progress, total: 1.0)
                            Text("Скачивание \(AppState.localLLMDisplayName): \(Int((progress * 100).rounded()))%")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("API-ключ")
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Text(viewModel.hasStoredAPIKey ? "Сохранён в Связке ключей" : "Не задан")
                            .font(.caption)
                            .foregroundStyle(viewModel.hasStoredAPIKey ? .green : .secondary)
                    }

                    HStack(spacing: 8) {
                        SecureField("sk-...", text: $viewModel.apiKeyInput)
                            .textFieldStyle(.roundedBorder)

                        Button("Сохранить") {
                            viewModel.saveAPIKey()
                        }
                        .disabled(viewModel.apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                        Button("Очистить") {
                            viewModel.clearAPIKey()
                        }
                        .disabled(!viewModel.hasStoredAPIKey && viewModel.apiKeyInput.isEmpty)
                    }

                    if let apiKeyMessage = viewModel.apiKeyMessage {
                        Text(apiKeyMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            HStack {
                Text(
                    appState.llmProvider == .local
                        ? "Режим: Локальный ИИ (\(AppState.localLLMDisplayName))"
                        : "Модель: \(appState.llmModel)"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                Spacer()
                Button("Промпт и настройки ИИ →") {
                    onOpenAISettings()
                }
                .buttonStyle(.link)
                .font(.caption)
            }
        }
        .padding(16)
        .background(Color(nsColor: .controlBackgroundColor))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private func hotkeyChip(title: String, combo: String) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(combo)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.secondary.opacity(0.16))
                .clipShape(RoundedRectangle(cornerRadius: 4))
        }
    }
}
