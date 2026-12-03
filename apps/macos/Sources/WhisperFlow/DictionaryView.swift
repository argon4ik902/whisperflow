import SwiftUI

@MainActor
private final class DictionaryViewModel: ObservableObject {
    @Published var newWord = ""
    @Published var searchText = ""
    @Published var feedbackMessage: String?
}

struct DictionaryView: View {
    @ObservedObject var appState: AppState
    @StateObject private var viewModel = DictionaryViewModel()

    private var filteredWords: [String] {
        let query = viewModel.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return appState.glossary }
        return appState.glossary.filter { $0.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            addWordBar
            Divider()

            if appState.glossary.isEmpty {
                ContentUnavailableView(
                    "Словарь пуст",
                    systemImage: "character.book.closed",
                    description: Text("Добавьте имена, термины и аббревиатуры — WhisperFlow будет учитывать их при ИИ-обработке текста.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filteredWords.isEmpty {
                ContentUnavailableView.search(text: viewModel.searchText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(filteredWords, id: \.self) { word in
                        HStack {
                            Text(word)
                                .font(.body)
                            Spacer()
                            Button(role: .destructive) {
                                appState.removeGlossaryTerm(word)
                            } label: {
                                Image(systemName: "trash")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .help("Удалить слово")
                        }
                        .padding(.vertical, 2)
                    }
                }
                .listStyle(.inset)
            }
        }
    }

    private var headerBar: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Словарь")
                    .font(.title2.bold())
                Text("Слов в словаре: \(appState.glossary.count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            TextField("Поиск по словарю…", text: $viewModel.searchText)
                .textFieldStyle(.roundedBorder)
                .frame(width: 220)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
    }

    private var addWordBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                TextField("Добавить слово или термин (например, ClickHouse, Airflow)…", text: $viewModel.newWord)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        submitNewWord()
                    }

                Button("Добавить") {
                    submitNewWord()
                }
                .buttonStyle(.borderedProminent)
                .disabled(viewModel.newWord.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if let feedbackMessage = viewModel.feedbackMessage {
                Text(feedbackMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
    }

    private func submitNewWord() {
        let trimmed = viewModel.newWord.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if appState.addGlossaryTerm(trimmed) {
            viewModel.newWord = ""
            viewModel.feedbackMessage = nil
        } else {
            viewModel.feedbackMessage = "Слово «\(trimmed)» уже есть в словаре."
        }
    }
}
