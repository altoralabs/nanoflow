import AppKit
import NanoFlowCore
import Observation
import SwiftUI

// MARK: - Observable Managers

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

@Observable
@MainActor
final class TranscriptHistoryManager {
    var records: [TranscriptRecord] = []
    var saveError: String?

    var onRecordsChanged: (([TranscriptRecord]) -> Void)?

    init() {
        records = TranscriptHistoryStore.load()
    }

    var latestTranscript: String? {
        records.first?.text
    }

    func append(text: String, durationSeconds: Double, language: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let record = TranscriptRecord(
            text: trimmed,
            createdAt: Date(),
            durationSeconds: durationSeconds,
            language: language
        )
        records.insert(record, at: 0)
        persist()
    }

    func delete(id: UUID) {
        records.removeAll { $0.id == id }
        persist()
    }

    func clearAll() {
        records.removeAll()
        persist()
    }

    func copy(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    func revealJSONInFinder() {
        let url = TranscriptHistoryStore.defaultURL
        if !FileManager.default.fileExists(atPath: url.path) {
            try? TranscriptHistoryStore.save(records, to: url)
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func persist() {
        do {
            try TranscriptHistoryStore.save(records)
            saveError = nil
            onRecordsChanged?(records)
        } catch {
            saveError = error.localizedDescription
        }
    }
}

@Observable
@MainActor
final class SettingsBridge {
    var settings: AppSettings
    var onUpdate: ((AppSettings) -> Void)?

    init(settings: AppSettings) {
        self.settings = settings
    }

    func apply(_ mutate: (inout AppSettings) -> Void) {
        var next = settings
        mutate(&next)
        guard next != settings else { return }
        settings = next
        onUpdate?(next)
    }
}

// MARK: - Window Navigation & Controller

enum NanoFlowTab: String, CaseIterable, Identifiable, Hashable {
    case history
    case vocabulary
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .history: return "History"
        case .vocabulary: return "Vocabulary"
        case .settings: return "Settings"
        }
    }

    var systemImage: String {
        switch self {
        case .history: return "clock.arrow.circlepath"
        case .vocabulary: return "character.book.closed"
        case .settings: return "gearshape"
        }
    }
}

@Observable
@MainActor
final class WindowRouter {
    var selectedTab: NanoFlowTab = .history
}

@MainActor
final class NanoFlowWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let router = WindowRouter()
    private let vocabularyManager: VocabularyManager
    private let historyManager: TranscriptHistoryManager
    private let settingsBridge: SettingsBridge

    init(
        vocabularyManager: VocabularyManager,
        historyManager: TranscriptHistoryManager,
        settingsBridge: SettingsBridge
    ) {
        self.vocabularyManager = vocabularyManager
        self.historyManager = historyManager
        self.settingsBridge = settingsBridge
        super.init()
    }

    func show(tab: NanoFlowTab? = nil) {
        if let tab {
            router.selectedTab = tab
        }

        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let rootView = NanoFlowRootView(
            router: router,
            vocabularyManager: vocabularyManager,
            historyManager: historyManager,
            settingsBridge: settingsBridge
        )
        let hostingController = NSHostingController(rootView: rootView)
        let window = NSWindow(contentViewController: hostingController)
        window.title = "NanoFlow"
        window.styleMask = [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView]
        window.toolbarStyle = .unified
        window.setContentSize(NSSize(width: 780, height: 560))
        window.minSize = NSSize(width: 640, height: 440)
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = self

        self.window = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

// MARK: - Root Multi-Tab View (Native macOS 26 Liquid Glass Sidebar)

private struct NanoFlowRootView: View {
    @Bindable var router: WindowRouter
    let vocabularyManager: VocabularyManager
    let historyManager: TranscriptHistoryManager
    let settingsBridge: SettingsBridge

    var body: some View {
        NavigationSplitView {
            List(NanoFlowTab.allCases, selection: Binding<NanoFlowTab?>(
                get: { router.selectedTab },
                set: { if let next = $0 { router.selectedTab = next } }
            )) { tab in
                Label {
                    Text(tab.title)
                } icon: {
                    Image(systemName: tab.systemImage)
                }
                .badge(badgeCount(for: tab))
                .tag(tab)
            }
            .navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 230)
        } detail: {
            switch router.selectedTab {
            case .history:
                HistoryTabView(manager: historyManager)
            case .vocabulary:
                VocabularyTabView(manager: vocabularyManager)
            case .settings:
                SettingsTabView(bridge: settingsBridge)
            }
        }
    }

    private func badgeCount(for tab: NanoFlowTab) -> Int {
        switch tab {
        case .history:
            return historyManager.records.count
        case .vocabulary:
            return vocabularyManager.entries.filter(\.isEnabled).count
        case .settings:
            return 0
        }
    }
}

// MARK: - History Tab

private struct HistoryTabView: View {
    let manager: TranscriptHistoryManager

    @State private var searchText: String = ""
    @State private var copiedRecordID: UUID?
    @State private var confirmClearAll: Bool = false

    private var filteredRecords: [TranscriptRecord] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return manager.records }
        return manager.records.filter { $0.text.localizedCaseInsensitiveContains(query) }
    }

    private var groupedByDay: [(title: String, records: [TranscriptRecord])] {
        let calendar = Calendar.current
        var buckets: [(dayStart: Date, title: String, records: [TranscriptRecord])] = []
        var indexByDay: [Date: Int] = [:]

        for record in filteredRecords {
            let dayStart = calendar.startOfDay(for: record.createdAt)
            if let existingIndex = indexByDay[dayStart] {
                buckets[existingIndex].records.append(record)
            } else {
                let title = Self.sectionTitle(for: dayStart, calendar: calendar)
                indexByDay[dayStart] = buckets.count
                buckets.append((dayStart: dayStart, title: title, records: [record]))
            }
        }

        return buckets.map { ($0.title, $0.records) }
    }

    var body: some View {
        Group {
            if filteredRecords.isEmpty {
                ContentUnavailableView {
                    Label(
                        manager.records.isEmpty ? "No Transcripts Yet" : "No Matching Transcripts",
                        systemImage: manager.records.isEmpty ? "waveform" : "magnifyingglass"
                    )
                } description: {
                    Text(
                        manager.records.isEmpty
                            ? "Hold or double-tap your dictation hotkey to record. Every transcript will appear here."
                            : "Try a different search query."
                    )
                }
            } else {
                Form {
                    ForEach(groupedByDay, id: \.title) { group in
                        Section(group.title) {
                            ForEach(group.records) { record in
                                historyRow(record)
                            }
                        }
                    }
                }
                .formStyle(.grouped)
            }
        }
        .navigationTitle("History")
        .searchable(text: $searchText, placement: .toolbar, prompt: "Search transcripts")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    manager.revealJSONInFinder()
                } label: {
                    Label("Reveal JSON", systemImage: "doc.text")
                }
                .help("Reveal history.json in Finder")

                Button(role: .destructive) {
                    confirmClearAll = true
                } label: {
                    Label("Clear All", systemImage: "trash")
                }
                .disabled(manager.records.isEmpty)
                .help("Clear all transcript history")
            }
        }
        .alert("Clear All Transcript History?", isPresented: $confirmClearAll) {
            Button("Cancel", role: .cancel) {}
            Button("Clear All", role: .destructive) {
                manager.clearAll()
            }
        } message: {
            Text("This permanently removes all \(manager.records.count) saved transcripts from NanoFlow.")
        }
    }

    private func historyRow(_ record: TranscriptRecord) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text(record.text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 6) {
                    Text(record.createdAt, format: .dateTime.hour().minute())
                    Text("·")
                    Text("\(record.wordCount) \(record.wordCount == 1 ? "word" : "words")")
                    if record.durationSeconds > 0 {
                        Text("·")
                        Text(String(format: "%.1fs", record.durationSeconds))
                    }
                    Text("·")
                    Text(record.language.uppercased())
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            HStack(spacing: 6) {
                copyButton(for: record)

                Button(role: .destructive) {
                    manager.delete(id: record.id)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .help("Delete transcript")
            }
        }
        .padding(.vertical, 3)
    }

    @ViewBuilder
    private func copyButton(for record: TranscriptRecord) -> some View {
        let isCopied = copiedRecordID == record.id
        let action = {
            manager.copy(record.text)
            copiedRecordID = record.id
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.5))
                if copiedRecordID == record.id {
                    copiedRecordID = nil
                }
            }
        }

        if #available(macOS 26.0, *) {
            Button(action: action) {
                Label(isCopied ? "Copied" : "Copy", systemImage: isCopied ? "checkmark" : "doc.on.doc")
                    .foregroundStyle(isCopied ? Color.green : Color.primary)
            }
            .buttonStyle(.glass)
            .controlSize(.small)
        } else {
            Button(action: action) {
                Label(isCopied ? "Copied" : "Copy", systemImage: isCopied ? "checkmark" : "doc.on.doc")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    private static func sectionTitle(for dayStart: Date, calendar: Calendar) -> String {
        if calendar.isDateInToday(dayStart) {
            return "Today"
        }
        if calendar.isDateInYesterday(dayStart) {
            return "Yesterday"
        }
        return dayStart.formatted(.dateTime.weekday(.wide).month(.abbreviated).day().year())
    }
}

// MARK: - Vocabulary Tab

private struct VocabularyTabView: View {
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

// MARK: - Settings Tab

private struct SettingsTabView: View {
    let bridge: SettingsBridge

    var body: some View {
        Form {
            Section {
                Picker("Dictation Hotkey", selection: Binding(
                    get: { bridge.settings.hotkey },
                    set: { next in bridge.apply { $0.hotkey = next } }
                )) {
                    ForEach(HotkeyChoice.allCases) { choice in
                        Text(choice.displayName).tag(choice)
                    }
                }
            } header: {
                Text("Hotkey")
            } footer: {
                Text(hotkeyFooterNote(for: bridge.settings.hotkey))
            }

            Section("Transcription") {
                Picker("Language", selection: Binding(
                    get: { bridge.settings.language },
                    set: { next in bridge.apply { $0.language = next } }
                )) {
                    ForEach(AppSettings.supportedLanguages, id: \.code) { entry in
                        Text("\(entry.name) (\(entry.code))").tag(entry.code)
                    }
                }

                Toggle("Clean Transcripts (Remove Fillers)", isOn: Binding(
                    get: { bridge.settings.cleanTranscripts },
                    set: { next in bridge.apply { $0.cleanTranscripts = next } }
                ))

                let smartSupported = SmartFormatter.isSupportedOnThisMac
                Toggle(isOn: Binding(
                    get: { smartSupported && bridge.settings.smartFormatting },
                    set: { next in bridge.apply { $0.smartFormatting = next } }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Smart Formatting (Apple Intelligence)")
                        Text(smartSupported
                            ? "Formats punctuation, emails, bullet lists, spoken emojis, and custom vocabulary on-device."
                            : SmartFormatter.availabilitySummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(!smartSupported)
            }

            Section("Behavior & Efficiency") {
                Toggle(isOn: Binding(
                    get: { bridge.settings.idleUnloadMinutes > 0 },
                    set: { enabled in bridge.apply { $0.idleUnloadMinutes = enabled ? 10 : 0 } }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Auto-Unload Model When Idle (10 min)")
                        Text("Frees Core ML RAM while idle and pre-warms automatically when you press your hotkey.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Toggle("Restore Clipboard After Paste", isOn: Binding(
                    get: { bridge.settings.restoreClipboard },
                    set: { next in bridge.apply { $0.restoreClipboard = next } }
                ))

                Toggle("Feedback Sounds", isOn: Binding(
                    get: { bridge.settings.playFeedbackSounds },
                    set: { next in bridge.apply { $0.playFeedbackSounds = next } }
                ))
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Settings")
    }

    private func hotkeyFooterNote(for choice: HotkeyChoice) -> String {
        switch choice {
        case .fnGlobe:
            return "Hold fn to push-to-talk, or double-tap to lock. Tip: In System Settings → Keyboard, set “Press 🌐 key to” → Do Nothing so macOS doesn’t open the Emoji picker."
        case .f5, .f6:
            return "Hold \(choice.shortLabel) to push-to-talk, or double-tap to lock. Tip: If \(choice.shortLabel) triggers macOS media/Dictation instead, enable “Use F1, F2, etc. keys as standard function keys” in System Settings → Keyboard → Keyboard Shortcuts → Function Keys."
        case .f13, .f18, .f19:
            return "Hold \(choice.shortLabel) to push-to-talk, double-tap to lock, and press Esc to cancel."
        default:
            return "Hold \(choice.shortLabel) to push-to-talk, double-tap to lock, and press Esc to cancel. Modifier hotkeys cause zero wakeups during normal typing."
        }
    }
}

// MARK: - Edit Vocabulary Sheet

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
