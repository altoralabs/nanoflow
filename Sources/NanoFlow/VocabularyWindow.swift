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

        // If an entry with the same term (case-insensitive) already exists, merge aliases into it.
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

        let contentView = VocabularyEditorView(manager: manager)
        let hostingController = NSHostingController(rootView: contentView)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 580, height: 520),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "NanoFlow Vocabulary & Dictionary"
        window.minSize = NSSize(width: 480, height: 400)
        window.contentViewController = hostingController
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = self

        self.window = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        // Keep app quiet in the menu bar when the editor is closed.
    }
}

private struct VocabularyEditorView: View {
    let manager: VocabularyManager

    @State private var newTerm: String = ""
    @State private var newAliases: String = ""
    @State private var newAutoMatch: Bool = true
    @State private var searchText: String = ""
    @State private var testInput: String = ""
    @State private var editingEntryID: UUID?
    @State private var editTerm: String = ""
    @State private var editAliases: String = ""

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

    var body: some View {
        VStack(spacing: 0) {
            addEntryBar
                .padding(16)

            Divider()

            listHeader
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

            if filteredEntries.isEmpty {
                emptyState
            } else {
                List {
                    ForEach(filteredEntries) { entry in
                        entryRow(entry)
                    }
                }
                .listStyle(.inset)
            }

            Divider()

            liveTestBar
                .padding(14)
        }
        .frame(minWidth: 480, minHeight: 400)
    }

    private var addEntryBar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Word or Replacement")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("e.g. Altora, Caden Li, NanoFlow", text: $newTerm)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(submitNewEntry)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Also Replace (optional, comma-separated)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("e.g. al tora, el tora, altorra", text: $newAliases)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(submitNewEntry)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(" ")
                        .font(.caption)
                    Button("Add") {
                        submitNewEntry()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(newTerm.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }

            HStack {
                Toggle("Auto-match similar spellings & sounds (e.g. Kaden → Caden)", isOn: $newAutoMatch)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Spacer()

                if let saveError = manager.saveError {
                    Text(saveError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        }
    }

    private var listHeader: some View {
        HStack(spacing: 8) {
            Text("\(manager.entries.count) \(manager.entries.count == 1 ? "word" : "words")")
                .font(.caption)
                .foregroundStyle(.secondary)

            Spacer()

            TextField("Filter dictionary…", text: $searchText)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .frame(width: 190)

            Button {
                manager.revealJSONInFinder()
            } label: {
                Image(systemName: "doc.text")
            }
            .buttonStyle(.borderless)
            .help("Reveal vocabulary.json in Finder")
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: "character.book.closed")
                .font(.system(size: 28))
                .foregroundStyle(.tertiary)
            Text(manager.entries.isEmpty ? "No custom vocabulary yet" : "No matching words")
                .font(.headline)
                .foregroundStyle(.secondary)
            Text("Add names, company words, or hot-swap aliases like “al tora → Altora” or “my email → name@domain.com”.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func entryRow(_ entry: VocabularyEntry) -> some View {
        if editingEntryID == entry.id {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    TextField("Word", text: $editTerm)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { saveEdit(for: entry) }
                    TextField("Aliases (comma-separated)", text: $editAliases)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { saveEdit(for: entry) }
                    Button("Save") { saveEdit(for: entry) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    Button("Cancel") { editingEntryID = nil }
                        .controlSize(.small)
                }
            }
            .padding(.vertical, 4)
        } else {
            HStack(spacing: 10) {
                Toggle("", isOn: Binding(
                    get: { entry.isEnabled },
                    set: { _ in manager.toggleEnabled(id: entry.id) }
                ))
                .labelsHidden()
                .toggleStyle(.checkbox)

                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.term)
                        .font(.system(.body, weight: .medium))
                        .foregroundStyle(entry.isEnabled ? .primary : .secondary)

                    if !entry.aliases.isEmpty {
                        Text("Replaces: \(entry.aliases.joined(separator: ", "))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }

                Spacer()

                Toggle("Smart match", isOn: Binding(
                    get: { entry.autoMatchSimilar },
                    set: { _ in manager.toggleAutoMatch(id: entry.id) }
                ))
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .font(.caption)
                .foregroundStyle(.secondary)
                .help("Automatically match close phonetic or spelling variants")

                Button {
                    editingEntryID = entry.id
                    editTerm = entry.term
                    editAliases = entry.aliases.joined(separator: ", ")
                } label: {
                    Image(systemName: "pencil")
                }
                .buttonStyle(.borderless)
                .help("Edit entry")

                Button(role: .destructive) {
                    manager.deleteEntry(id: entry.id)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .help("Delete entry")
            }
            .padding(.vertical, 2)
        }
    }

    private var liveTestBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Live Preview")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                TextField("Type a sample dictation (e.g. hey kaden let's ship nano flow at el tora)", text: $testInput)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
            }

            if !testInput.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "arrow.right")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 2)
                    Text(testOutput)
                        .font(.system(.callout))
                        .textSelection(.enabled)
                        .foregroundStyle(testOutput == testInput ? .secondary : .primary)
                }
            }
        }
    }

    private func submitNewEntry() {
        manager.addEntry(
            term: newTerm,
            aliasesText: newAliases,
            autoMatchSimilar: newAutoMatch
        )
        newTerm = ""
        newAliases = ""
    }

    private func saveEdit(for entry: VocabularyEntry) {
        let cleaned = editTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        var updated = entry
        updated.term = cleaned
        updated.aliases = VocabularyEntry.parseAliasList(editAliases)
        manager.updateEntry(updated)
        editingEntryID = nil
    }
}
