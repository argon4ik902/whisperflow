import AppKit
import SwiftUI

@MainActor
private final class HistoryViewModel: ObservableObject {
    @Published var searchText = ""
    @Published var copiedRecordID: UUID?

    func copyToPasteboard(_ text: String, recordID: UUID) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedRecordID = recordID
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if self?.copiedRecordID == recordID {
                self?.copiedRecordID = nil
            }
        }
    }
}

struct HistoryView: View {
    @ObservedObject var appState: AppState
    @StateObject private var viewModel = HistoryViewModel()

    let onPasteLast: () -> Void
    let onPasteText: (String) -> Void

    private var filteredHistory: [DictationRecord] {
        let query = viewModel.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return appState.history }
        return appState.history.filter {
            $0.finalText.localizedCaseInsensitiveContains(query)
            || $0.rawText.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            if appState.history.isEmpty {
                ContentUnavailableView(
                    "История переводов пуста",
                    systemImage: "clock.arrow.circlepath",
                    description: Text("Здесь будут появляться ваши диктовки. Нажмите \(appState.holdHotkey.displayString) или \(appState.toggleHotkey.displayString), чтобы начать.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filteredHistory.isEmpty {
                ContentUnavailableView.search(text: viewModel.searchText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(filteredHistory) { record in
                            historyCard(record)
                        }
                    }
                    .padding(24)
                }
            }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("История")
                    .font(.title2.bold())
                Text("Записей: \(appState.history.count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            TextField("Поиск по истории…", text: $viewModel.searchText)
                .textFieldStyle(.roundedBorder)
                .frame(width: 210)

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
            .disabled(appState.history.isEmpty)

            if !appState.history.isEmpty {
                Button("Очистить") {
                    appState.clearHistory()
                }
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
    }

    private func historyCard(_ record: DictationRecord) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(record.timestamp, format: .dateTime.day().month().hour().minute())
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Text("ASR: \(record.asrMs) мс")
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.12))
                    .clipShape(Capsule())

                if let llmMs = record.llmMs {
                    Text("ИИ: \(llmMs) мс")
                        .font(.caption2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.12))
                        .foregroundStyle(Color.accentColor)
                        .clipShape(Capsule())
                }

                if let reason = record.llmFallbackReason, !reason.isEmpty {
                    Text("Fallback: \(reason)")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                }

                Spacer()

                Button("Вставить") {
                    onPasteText(record.finalText)
                }
                .controlSize(.mini)

                Button(viewModel.copiedRecordID == record.id ? "Скопировано" : "Копировать") {
                    viewModel.copyToPasteboard(record.finalText, recordID: record.id)
                }
                .controlSize(.mini)
            }

            Text(record.finalText)
                .font(.body)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)

            if record.rawText != record.finalText {
                Text("Исходный: \(record.rawText)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}
