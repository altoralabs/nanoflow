import AppKit
import NanoFlowCore
import Observation
import SwiftUI

@Observable
@MainActor
final class VocabularyManager {
    var entries: [VocabularyEntry] = []
    var saveError: String?

    var onEntriesChanged: (([VocabularyEntry]) -> Void)?

    init() {
        entries = VocabularyStore.load()
    }

    func reload() {
        entries = VocabularyStore.load()
    }

    func addEntry(term: String, aliasesText: String, autoMatchSimilar: Bool) {
        let cleanedTerm = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedTerm.isEmpty else { return }

        let aliases = VocabularyEntry.parseAliasList(aliasesText)

        if let existingIndex = entries.firstIndex(where: { $0.term.caseInsensitiveCompare(cleanedTerm) == .orderedSame }) {
            var updated = entries[existingIndex]
            updated.term = cleanedTerm
            updated.aliases = VocabularyEntry.normalizeAliases(updated.aliases + aliases)
            updated.autoMatchSimilar = autoMatchSimilar
            updated.isEnabled = true
            entries[existingIndex] = updated
        } else {
            let entry = VocabularyEntry(
                term: cleanedTerm,
                aliases: aliases,
                autoMatchSimilar: autoMatchSimilar,
                isEnabled: true
            )
            entries.insert(entry, at: 0)
        }

        persist()
    }

    func updateEntry(_ entry: VocabularyEntry) {
        guard let index = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        entries[index] = entry
        persist()
    }

    func deleteEntry(id: UUID) {
        entries.removeAll { $0.id == id }
        persist()
    }

    func toggleEnabled(id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].isEnabled.toggle()
        persist()
    }

    func toggleAutoMatch(id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].autoMatchSimilar.toggle()
        persist()
    }

    func persist() {
        do {
            try VocabularyStore.save(entries)
            saveError = nil
            onEntriesChanged?(entries)
        } catch {
            saveError = error.localizedDescription
        }
    }

    func revealJSONInFinder() {
        let url = VocabularyStore.defaultURL
        if !FileManager.default.fileExists(atPath: url.path) {
            try? VocabularyStore.save(entries, to: url)
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}

@MainActor
final class VocabularyWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let manager: VocabularyManager

    init(manager: VocabularyManager) {
        self.manager = manager
        super.init()
    }

    func show() {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let hostingController = NSHostingController(rootView: VocabularyEditorView(manager: manager))
        let window = NSWindow(contentViewController: hostingController)
        window.title = "Vocabulary"
        window.styleMask = [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView]
        window.toolbarStyle = .unified
        window.setContentSize(NSSize(width: 560, height: 540))
        window.minSize = NSSize(width: 480, height: 420)
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = self

        self.window = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

// MARK: - Native macOS SwiftUI View (Liquid Glass on macOS 26+)

private struct VocabularyEditorView: View {
    let manager: VocabularyManager

    @State private var newTerm: String = ""
    @State private var newAliases: String = ""
    @State private var newAutoMatch: Bool = true
    @State private var searchText: String = ""
    @State private var testInput: String = ""
    @State private var editingEntry: VocabularyEntry?

    private var filteredEntries: [VocabularyEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return manager.entries }
        return manager.entries.filter { entry in
            entry.term.localizedCaseInsensitiveContains(query) ||
            entry.aliases.contains(where: { $0.localizedCaseInsensitiveContains(query) })
        }
    }

    private var testOutput: String {
        VocabularyProcessor.apply(to: testInput, entries: manager.entries)
    }

    private var canAdd: Bool {
        !newTerm.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Add Word") {
                    TextField("Word", text: $newTerm, prompt: Text("Altora, Caden Li, NanoFlow"))
                        .onSubmit(submitNewEntry)

                    TextField("Also Replace", text: $newAliases, prompt: Text("Optional: al tora, el tora"))
                        .onSubmit(submitNewEntry)

                    Toggle("Auto-match similar sounds", isOn: $newAutoMatch)

                    HStack {
                        if let saveError = manager.saveError {
                            Text(saveError)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                        Spacer()
                        addButton
                    }
                }

                Section("Dictionary (\(filteredEntries.count))") {
                    if filteredEntries.isEmpty {
                        ContentUnavailableView {
                            Label(
                                manager.entries.isEmpty ? "No Custom Words" : "No Matching Words",
                                systemImage: manager.entries.isEmpty ? "character.book.closed" : "magnifyingglass"
                            )
                        } description: {
                            Text(
                                manager.entries.isEmpty
                                    ? "Add names, company words, or hot-swap aliases above."
                                    : "Try a different filter."
                            )
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                    } else {
                        ForEach(filteredEntries) { entry in
                            entryRow(entry)
                        }
                    }
                }

                Section("Live Preview") {
                    TextField("Test Phrase", text: $testInput, prompt: Text("hey kaden, let's check altura"))

                    if !testInput.isEmpty {
                        LabeledContent("Output") {
                            HStack(spacing: 6) {
                                if testOutput != testInput {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(.green)
                                }
                                Text(testOutput)
                                    .foregroundStyle(testOutput == testInput ? .secondary : .primary)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Vocabulary")
            .searchable(text: $searchText, placement: .toolbar, prompt: "Filter")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        manager.revealJSONInFinder()
                    } label: {
                        Label("Reveal JSON", systemImage: "doc.text")
                    }
                    .help("Reveal vocabulary.json in Finder")
                }
            }
            .sheet(item: $editingEntry) { entry in
                EditVocabularySheet(entry: entry) { updated in
                    manager.updateEntry(updated)
                }
            }
        }
    }

    @ViewBuilder
    private var addButton: some View {
        if #available(macOS 26.0, *) {
            Button("Add Word", systemImage: "plus", action: submitNewEntry)
                .buttonStyle(.glassProminent)
                .disabled(!canAdd)
        } else {
            Button("Add Word", systemImage: "plus", action: submitNewEntry)
                .buttonStyle(.borderedProminent)
                .disabled(!canAdd)
        }
    }

    private func entryRow(_ entry: VocabularyEntry) -> some View {
        HStack(spacing: 12) {
            Toggle(isOn: Binding(
                get: { entry.isEnabled },
                set: { _ in manager.toggleEnabled(id: entry.id) }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.term)
                        .fontWeight(.medium)
                        .foregroundStyle(entry.isEnabled ? .primary : .secondary)

                    if !entry.aliases.isEmpty {
                        Text(entry.aliases.joined(separator: ", "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .toggleStyle(.switch)

            Spacer()

            autoMatchToggle(for: entry)

            Button {
                editingEntry = entry
            } label: {
                Image(systemName: "pencil")
            }
            .buttonStyle(.borderless)
            .help("Edit")

            Button(role: .destructive) {
                manager.deleteEntry(id: entry.id)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("Delete")
        }
    }

    @ViewBuilder
    private func autoMatchToggle(for entry: VocabularyEntry) -> some View {
        let isOn = entry.autoMatchSimilar && entry.isEnabled
        if #available(macOS 26.0, *) {
            Button {
                manager.toggleAutoMatch(id: entry.id)
            } label: {
                Label("Auto", systemImage: "sparkles")
                    .foregroundStyle(isOn ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.glass)
            .controlSize(.small)
            .disabled(!entry.isEnabled)
            .help(entry.autoMatchSimilar
                ? "Auto-matching similar sounds & spellings (click to turn off)"
                : "Only matching exact word & aliases (click to enable auto-match)")
        } else {
            Toggle(isOn: Binding(
                get: { entry.autoMatchSimilar },
                set: { _ in manager.toggleAutoMatch(id: entry.id) }
            )) {
                Label("Auto", systemImage: "sparkles")
            }
            .toggleStyle(.button)
            .controlSize(.small)
            .disabled(!entry.isEnabled)
            .help("Automatically match similar sounds & spellings")
        }
    }

    private func submitNewEntry() {
        guard canAdd else { return }
        manager.addEntry(
            term: newTerm,
            aliasesText: newAliases,
            autoMatchSimilar: newAutoMatch
        )
        newTerm = ""
        newAliases = ""
    }
}

private struct EditVocabularySheet: View {
    let entry: VocabularyEntry
    let onSave: (VocabularyEntry) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var term: String
    @State private var aliasesText: String
    @State private var autoMatch: Bool

    init(entry: VocabularyEntry, onSave: @escaping (VocabularyEntry) -> Void) {
        self.entry = entry
        self.onSave = onSave
        _term = State(initialValue: entry.term)
        _aliasesText = State(initialValue: entry.aliases.joined(separator: ", "))
        _autoMatch = State(initialValue: entry.autoMatchSimilar)
    }

    private var canSave: Bool {
        !term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Word", text: $term)
                TextField("Also Replace", text: $aliasesText, prompt: Text("Comma-separated aliases"))
                Toggle("Auto-match similar sounds", isOn: $autoMatch)
            }
            .formStyle(.grouped)
            .navigationTitle("Edit Word")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    saveButton
                }
            }
        }
        .frame(width: 400, height: 220)
    }

    @ViewBuilder
    private var saveButton: some View {
        if #available(macOS 26.0, *) {
            Button("Save", action: save)
                .buttonStyle(.glassProminent)
                .disabled(!canSave)
        } else {
            Button("Save", action: save)
                .buttonStyle(.borderedProminent)
                .disabled(!canSave)
        }
    }

    private func save() {
        let cleaned = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        var updated = entry
        updated.term = cleaned
        updated.aliases = VocabularyEntry.parseAliasList(aliasesText)
        updated.autoMatchSimilar = autoMatch
        onSave(updated)
        dismiss()
    }
}
