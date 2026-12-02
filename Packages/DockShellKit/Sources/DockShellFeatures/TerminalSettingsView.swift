import Combine
import DockShellApplication
import DockShellDomain
import DockShellTerminalUI
import SwiftUI

/// Preferences remain value types; AppKit validates availability before they reach a renderer.
@MainActor
public final class TerminalSettingsViewModel: ObservableObject {
    @Published public private(set) var settings = TerminalSettings.defaults
    @Published public private(set) var problem: TerminalSettingsError?
    @Published public private(set) var isLoading = false
    @Published public private(set) var isLoaded = false
    private let service: SettingsService

    let historyManager: (any TerminalLogHistoryManaging)?
    public init(service: SettingsService, historyManager: (any TerminalLogHistoryManaging)? = nil) {
        self.service = service
        self.historyManager = historyManager
    }

    public func load() async {
        guard !isLoaded, !isLoading else { return }
        isLoading = true
        defer { isLoading = false; isLoaded = true }
        do {
            let settings = try await service.load()
            try TerminalFonts.validate(settings)
            self.settings = settings
            problem = nil
        } catch {
            // Visible warning accompanies temporary defaults; the original record is not overwritten.
            problem = (error as? TerminalSettingsError) ?? .storageUnavailable
        }
    }

    public func save(_ settings: TerminalSettings) async throws {
        let validated = try settings.validated()
        try TerminalFonts.validate(validated)
        try await service.save(validated)
        self.settings = validated
        problem = nil
    }
}

/// Native preferences window shared by local and SSH terminals through its view model.
public struct TerminalSettingsView: View {
    @ObservedObject private var model: TerminalSettingsViewModel
    private let l10n: L10n
    @ViewState<TerminalSettings> private var draft = TerminalSettings.defaults
    @ViewState<String> private var history = "10000"
    @ViewState<L10nKey?> private var errorKey: L10nKey?
    @ViewState<Bool> private var isSaving = false
    @ViewState<Bool> private var saved = false
    @ViewState<Bool> private var managesHistory = false

    public init(model: TerminalSettingsViewModel, l10n: L10n) { self.model = model; self.l10n = l10n }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(verbatim: l10n.string(.settingsTitle)).font(.title2.weight(.semibold))
            Form {
                Picker(l10n.string(.settingsFont), selection: $draft.fontName) {
                    ForEach(fontNames, id: \.self) { Text(verbatim: $0).tag($0) }
                }
                Stepper(value: $draft.fontSize, in: TerminalSettings.fontSizeRange, step: 1) {
                    HStack {
                        Text(verbatim: l10n.string(.settingsFontSize))
                        Spacer()
                        Text(draft.fontSize, format: .number)
                    }
                }
                Picker(l10n.string(.settingsTheme), selection: $draft.theme) {
                    ForEach(TerminalTheme.allCases, id: \.self) {
                        Text(verbatim: l10n.theme($0)).tag($0)
                    }
                }.pickerStyle(.segmented)
                TextField(l10n.string(.settingsScrollback), text: $history)
                Text(verbatim: l10n.string(.settingsScrollbackHelp))
                    .font(.caption).foregroundStyle(.secondary)
                Text(verbatim: l10n.string(.settingsApplyHelp))
                    .font(.caption).foregroundStyle(.secondary)
                Toggle(l10n.string(.settingsCompactHistory), isOn: $draft.compactTabHistory)
                Toggle(l10n.string(.settingsLogEnabled), isOn: $draft.logEnabled)
                    .accessibilityIdentifier("dockshell.settings.log-enabled")
                Stepper(value: $draft.logLimitMB, in: TerminalSettings.logLimitRange) {
                    HStack {
                        Text(verbatim: l10n.string(.settingsLogLimit))
                        Spacer()
                        Text(verbatim: String(draft.logLimitMB) + " MB")
                    }
                }.accessibilityIdentifier("dockshell.settings.log-limit")
                if model.historyManager != nil {
                    Button(l10n.string(.logHistoryTitle)) { managesHistory = true }
                }
                Text(verbatim: l10n.string(.settingsLogHelp))
                    .font(.caption).foregroundStyle(.secondary)
            }
            .formStyle(.grouped).disabled(model.isLoading || isSaving)
            if let key = errorKey ?? model.problem.map({ l10n.settingsErrorKey($0) }) {
                Text(verbatim: l10n.string(key)).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            } else if saved {
                Text(verbatim: l10n.string(.settingsSaved)).foregroundStyle(.secondary)
            }
            HStack {
                Button(l10n.string(.settingsDefaults)) { draft = .defaults; history = "10000"; saved = false }
                    .disabled(isSaving)
                Spacer()
                if isSaving { ProgressView().controlSize(.small) }
                Button(l10n.string(.save)) {
                    Task {
                        isSaving = true
                        defer { isSaving = false }
                        do {
                            guard let count = Int(history) else { throw TerminalSettingsError.invalidScrollback }
                            draft.scrollbackLines = count
                            try await model.save(draft)
                            errorKey = nil
                            saved = true
                        } catch { errorKey = l10n.settingsErrorKey(error); saved = false }
                    }
                }.keyboardShortcut(.defaultAction).disabled(model.isLoading || isSaving)
            }
        }
        .padding(24).frame(width: 500)
        .task { await model.load(); draft = model.settings; history = String(model.settings.scrollbackLines) }
        .sheet(isPresented: $managesHistory) {
            if let manager = model.historyManager { TerminalLogHistoryView(manager: manager, l10n: l10n) }
        }
        .onChange(of: draft) { _, _ in saved = false }
        .onChange(of: history) { _, _ in saved = false }
        .onChange(of: model.settings) { _, value in draft = value; history = String(value.scrollbackLines) }
    }

    private var fontNames: [String] {
        // Retain a valid saved styled face even if a metadata query returns only regular faces.
        Array(Set(TerminalFonts.availableNames + [draft.fontName])).sorted()
    }
}

private struct TerminalLogHistoryView: View {
    let manager: any TerminalLogHistoryManaging
    let l10n: L10n
    @Environment(\.dismiss) private var dismiss
    @ViewState<TerminalLogUsage?> private var usage = nil
    @ViewState<Bool> private var busy = true
    @ViewState<Bool> private var failed = false
    @ViewState<Bool> private var confirming = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(verbatim: l10n.string(.logHistoryTitle)).font(.headline)
            if let usage {
                LabeledContent(l10n.string(.logHistoryTotal), value: ByteCountFormatter.string(fromByteCount: usage.totalBytes, countStyle: .file))
                LabeledContent(l10n.string(.logHistoryRetired), value: ByteCountFormatter.string(fromByteCount: usage.reclaimableBytes, countStyle: .file))
            }
            Text(verbatim: l10n.string(.logHistoryHelp)).font(.callout).foregroundStyle(.secondary)
            if failed { Text(verbatim: l10n.string(.errorStorageUnavailable)).foregroundStyle(.red) }
            HStack {
                Button(l10n.string(.logHistoryClear), role: .destructive) { confirming = true }
                    .disabled(busy || (usage?.reclaimableBytes ?? 0) == 0)
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button(l10n.string(.ok)) { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 440)
        .task { await refresh(clear: false) }
        .confirmationDialog(l10n.string(.logHistoryConfirm), isPresented: $confirming) {
            Button(l10n.string(.logHistoryClear), role: .destructive) {
                Task { await refresh(clear: true) }
            }
        }
    }

    private func refresh(clear: Bool) async {
        busy = true; failed = false
        defer { busy = false }
        do {
            if clear { try await manager.clearRetiredHistory() }
            usage = try await manager.usage()
        } catch { failed = true }
    }
}
