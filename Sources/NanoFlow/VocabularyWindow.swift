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

        let contentView = VocabularyEditorView(manager: manager)
        let hostingController = NSHostingController(rootView: contentView)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 580, height: 540),
            styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Vocabulary"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.backgroundColor = .clear
        window.minSize = NSSize(width: 500, height: 420)
        window.contentViewController = hostingController
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = self

        self.window = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

// MARK: - Modern Window Surface

private struct WindowBackgroundMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .underWindowBackground
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

// MARK: - Main Editor View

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
    @State private var hoveredEntryID: UUID?
    @FocusState private var focusedField: FocusTarget?

    private enum FocusTarget {
        case term
        case aliases
        case search
        case test
    }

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

    private var canAddNewEntry: Bool {
        !newTerm.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        ZStack {
            WindowBackgroundMaterial()
                .ignoresSafeArea()

            VStack(spacing: 14) {
                headerBar
                    .padding(.top, 36)

                addCard

                entriesSection

                livePreviewBar
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 18)
        }
        .frame(minWidth: 500, minHeight: 420)
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Text("Vocabulary")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.primary)

                Text("\(manager.entries.count)")
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(
                        Capsule()
                            .fill(Color.primary.opacity(0.06))
                    )
            }

            Spacer()

            // Capsule search field
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.tertiary)

                TextField("Filter…", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .focused($focusedField, equals: .search)

                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .frame(width: 170, height: 28)
            .background(
                Capsule()
                    .fill(Color.primary.opacity(0.05))
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        focusedField == .search ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.08),
                        lineWidth: 1
                    )
            )

            // Reveal JSON button
            Button {
                manager.revealJSONInFinder()
            } label: {
                Image(systemName: "doc.text")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .background(
                        Circle()
                            .fill(Color.primary.opacity(0.05))
                    )
                    .overlay(
                        Circle()
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .help("Reveal vocabulary.json in Finder")
        }
    }

    // MARK: - Add Entry Card

    private var addCard: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(alignment: .bottom, spacing: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Word")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)

                    ModernInputField(
                        placeholder: "Altora, Caden Li, NanoFlow",
                        text: $newTerm,
                        isFocused: focusedField == .term,
                        onSubmit: submitNewEntry
                    )
                    .focused($focusedField, equals: .term)
                }
                .frame(maxWidth: .infinity)

                VStack(alignment: .leading, spacing: 5) {
                    Text("Also replace (optional)")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)

                    ModernInputField(
                        placeholder: "al tora, el tora, altorra",
                        text: $newAliases,
                        isFocused: focusedField == .aliases,
                        onSubmit: submitNewEntry
                    )
                    .focused($focusedField, equals: .aliases)
                }
                .frame(maxWidth: .infinity)

                Button(action: submitNewEntry) {
                    HStack(spacing: 4) {
                        Image(systemName: "plus")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text("Add")
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                    .foregroundStyle(canAddNewEntry ? Color.white : Color.secondary)
                    .padding(.horizontal, 14)
                    .frame(height: 32)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(canAddNewEntry ? Color.accentColor : Color.primary.opacity(0.08))
                    )
                }
                .buttonStyle(.plain)
                .disabled(!canAddNewEntry)
            }

            HStack(spacing: 8) {
                Toggle(isOn: $newAutoMatch) {
                    HStack(spacing: 5) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 11))
                            .foregroundStyle(newAutoMatch ? Color.accentColor : Color.secondary)
                        Text("Auto-match similar sounds & spellings")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.switch)
                .controlSize(.mini)

                Spacer()

                if let saveError = manager.saveError {
                    Text(saveError)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.red)
                        .lineLimit(1)
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.75))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    // MARK: - Entries List

    private var entriesSection: some View {
        Group {
            if filteredEntries.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(filteredEntries.enumerated()), id: \.element.id) { index, entry in
                            entryRow(entry)

                            if index < filteredEntries.count - 1 {
                                Divider()
                                    .padding(.leading, 44)
                                    .opacity(0.55)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.75))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: manager.entries.isEmpty ? "text.book.closed" : "magnifyingglass")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(.tertiary)
            Text(manager.entries.isEmpty ? "No custom words yet" : "No matches for “\(searchText)”")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(.secondary)
            Text("Add names, company terms, or shorthand swaps like “my email → name@domain.com”.")
                .font(.system(size: 12))
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func entryRow(_ entry: VocabularyEntry) -> some View {
        let isHovered = hoveredEntryID == entry.id

        if editingEntryID == entry.id {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    ModernInputField(
                        placeholder: "Word",
                        text: $editTerm,
                        isFocused: false,
                        onSubmit: { saveEdit(for: entry) }
                    )

                    ModernInputField(
                        placeholder: "Also replace (comma-separated)",
                        text: $editAliases,
                        isFocused: false,
                        onSubmit: { saveEdit(for: entry) }
                    )
                }

                HStack(spacing: 8) {
                    Spacer()

                    Button("Cancel") {
                        withAnimation(.easeOut(duration: 0.14)) {
                            editingEntryID = nil
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.primary.opacity(0.06))
                    )

                    Button("Save") {
                        saveEdit(for: entry)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.accentColor)
                    )
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color.accentColor.opacity(0.05))
        } else {
            HStack(spacing: 12) {
                Toggle("", isOn: Binding(
                    get: { entry.isEnabled },
                    set: { _ in manager.toggleEnabled(id: entry.id) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)

                VStack(alignment: .leading, spacing: 4) {
                    Text(entry.term)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(entry.isEnabled ? .primary : .secondary)

                    if !entry.aliases.isEmpty {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.left.arrow.right")
                                .font(.system(size: 9.5))
                                .foregroundStyle(.tertiary)
                            Text(entry.aliases.joined(separator: " · "))
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }

                Spacer(minLength: 8)

                // Modern Auto-match pill toggle
                Button {
                    withAnimation(.easeOut(duration: 0.14)) {
                        manager.toggleAutoMatch(id: entry.id)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 10.5, weight: .medium))
                        Text("Auto")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(entry.autoMatchSimilar && entry.isEnabled ? Color.accentColor : Color.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        Capsule()
                            .fill(
                                entry.autoMatchSimilar && entry.isEnabled
                                    ? Color.accentColor.opacity(0.12)
                                    : Color.primary.opacity(0.05)
                            )
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                entry.autoMatchSimilar && entry.isEnabled
                                    ? Color.accentColor.opacity(0.25)
                                    : Color.primary.opacity(0.06),
                                lineWidth: 1
                            )
                    )
                }
                .buttonStyle(.plain)
                .help(entry.autoMatchSimilar
                    ? "Auto-matching similar sounds & spellings (click to turn off)"
                    : "Only matching exact word & aliases (click to enable auto-match)")

                // Hover-accented Edit & Delete icon actions
                HStack(spacing: 4) {
                    Button {
                        withAnimation(.easeOut(duration: 0.14)) {
                            editingEntryID = entry.id
                            editTerm = entry.term
                            editAliases = entry.aliases.joined(separator: ", ")
                        }
                    } label: {
                        Image(systemName: "pencil")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 24)
                            .background(
                                Circle()
                                    .fill(isHovered ? Color.primary.opacity(0.06) : Color.clear)
                            )
                    }
                    .buttonStyle(.plain)
                    .help("Edit")

                    Button {
                        withAnimation(.easeOut(duration: 0.16)) {
                            manager.deleteEntry(id: entry.id)
                        }
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(isHovered ? Color.red.opacity(0.85) : Color.secondary)
                            .frame(width: 24, height: 24)
                            .background(
                                Circle()
                                    .fill(isHovered ? Color.red.opacity(0.08) : Color.clear)
                            )
                    }
                    .buttonStyle(.plain)
                    .help("Delete")
                }
                .opacity(isHovered ? 1.0 : 0.45)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(isHovered ? Color.primary.opacity(0.03) : Color.clear)
            .contentShape(Rectangle())
            .onHover { hovering in
                hoveredEntryID = hovering ? entry.id : (hoveredEntryID == entry.id ? nil : hoveredEntryID)
            }
        }
    }

    // MARK: - Live Preview Bar

    private var livePreviewBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "waveform")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.tertiary)

                TextField("Test a phrase… (e.g. hey kaden, let's check altura)", text: $testInput)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .focused($focusedField, equals: .test)

                if !testInput.isEmpty {
                    Button {
                        testInput = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor).opacity(0.75))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        focusedField == .test ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.08),
                        lineWidth: 1
                    )
            )

            if !testInput.isEmpty {
                let didChange = testOutput != testInput
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: didChange ? "checkmark.circle.fill" : "arrow.right.circle")
                        .font(.system(size: 12))
                        .foregroundStyle(didChange ? Color.green : Color.secondary)
                        .padding(.top, 1.5)

                    Text(testOutput)
                        .font(.system(size: 12.5, weight: didChange ? .medium : .regular))
                        .foregroundStyle(didChange ? .primary : .secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(didChange ? Color.green.opacity(0.08) : Color.primary.opacity(0.04))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(didChange ? Color.green.opacity(0.22) : Color.primary.opacity(0.06), lineWidth: 1)
                )
            }
        }
    }

    // MARK: - Actions

    private func submitNewEntry() {
        guard canAddNewEntry else { return }
        withAnimation(.easeOut(duration: 0.16)) {
            manager.addEntry(
                term: newTerm,
                aliasesText: newAliases,
                autoMatchSimilar: newAutoMatch
            )
        }
        newTerm = ""
        newAliases = ""
        focusedField = .term
    }

    private func saveEdit(for entry: VocabularyEntry) {
        let cleaned = editTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        var updated = entry
        updated.term = cleaned
        updated.aliases = VocabularyEntry.parseAliasList(editAliases)
        withAnimation(.easeOut(duration: 0.14)) {
            manager.updateEntry(updated)
            editingEntryID = nil
        }
    }
}

// MARK: - Reusable Modern Input Field

private struct ModernInputField: View {
    let placeholder: String
    @Binding var text: String
    let isFocused: Bool
    var onSubmit: () -> Void = {}

    var body: some View {
        TextField(placeholder, text: $text)
            .textFieldStyle(.plain)
            .font(.system(size: 12.5))
            .onSubmit(onSubmit)
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor).opacity(0.85))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        isFocused ? Color.accentColor.opacity(0.65) : Color.primary.opacity(0.10),
                        lineWidth: isFocused ? 1.5 : 1
                    )
            )
    }
}
