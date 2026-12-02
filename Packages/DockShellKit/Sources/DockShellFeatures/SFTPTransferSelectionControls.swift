import AppKit
import DockShellDomain
import SwiftUI

/// File panels capture both endpoints before asynchronous user selection. A
/// disappearing or closed browser invalidates the picker before its callback.
@MainActor
struct SFTPTransferSelectionControls: View {
    @ObservedObject var browser: SFTPBrowserViewModel
    @ObservedObject var transfers: SFTPTransfersViewModel
    @Binding var selection: Set<Data>
    let canDownloadSelection: Bool
    let l10n: L10n
    @ViewState<NSOpenPanel?> private var picker: NSOpenPanel?
    @ViewState<UUID?> private var pickerID: UUID?
    @ViewState<SFTPTransferError?> private var selectionError: SFTPTransferError?

    var body: some View {
        HStack(spacing: 8) {
            Button(action: chooseUpload) {
                Label(l10n.string(.transferUpload), systemImage: "arrow.up")
            }
            .help(l10n.string(.transferUploadPrompt))
            .accessibilityIdentifier("dockshell.sftp.upload")
            .disabled(!browser.canNavigate || browser.currentPath == nil || !transfers.acceptsNewJobs || pickerID != nil)
            Button(action: chooseDownload) {
                Label(l10n.string(.transferDownload), systemImage: "arrow.down")
            }
            .help(l10n.string(.transferDownloadSelection))
            .accessibilityIdentifier("dockshell.sftp.download")
            .disabled(!browser.canNavigate || !transfers.acceptsNewJobs || !canDownloadSelection || pickerID != nil)
            Spacer(minLength: 0)
        }
        .font(.system(size: 11)).controlSize(.small).buttonStyle(.bordered)
        .padding(.horizontal, 12).padding(.bottom, 8)
        .alert(l10n.string(.operationErrorTitle), isPresented: Binding(
            get: { selectionError != nil }, set: { if !$0 { selectionError = nil } }
        )) {
            Button(l10n.string(.ok), role: .cancel) { selectionError = nil }
        } message: {
            if let selectionError { Text(verbatim: l10n.string(l10n.transferErrorKey(selectionError))) }
        }
        .onDisappear {
            pickerID = nil
            picker?.cancel(nil)
            picker = nil
        }
    }

    private var selectedItems: [SFTPBrowserEntry] {
        browser.visibleEntries.filter { selection.contains($0.id) && $0.canTransfer }
    }

    private func chooseUpload() {
        guard pickerID == nil, browser.canNavigate, transfers.acceptsNewJobs, let profile = browser.profile,
              let directory = browser.currentPath else { return }
        present(Self.uploadPanel(l10n: l10n), profile: profile) { urls in
            try await Self.uploadRequests(urls, to: directory)
        }
    }

    static func uploadPanel(l10n: L10n) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true; panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true; panel.resolvesAliases = false
        panel.treatsFilePackagesAsDirectories = true
        panel.message = l10n.string(.transferUploadPrompt)
        panel.prompt = l10n.string(.transferUpload)
        return panel
    }

    nonisolated static func uploadRequests(_ urls: [URL], to directory: RemotePath) async throws -> [SFTPTransferRequest] {
        guard urls.count <= 100 else { throw SFTPTransferError.queueLimit }
        return try urls.map { url in
            let name = url.lastPathComponent
            guard url.isFileURL, !name.isEmpty, name != ".", name != "..", !name.contains("/"), name.utf8.count <= 255 else {
                throw SFTPTransferError.invalidPath
            }
            let type = try url.resourceValues(forKeys: [.fileResourceTypeKey]).fileResourceType
            guard type == .regular || type == .directory else { throw SFTPTransferError.unsupportedFile }
            return SFTPTransferRequest(direction: .upload, localURL: url,
                                       remotePath: try directory.appending(name), isDirectory: type == .directory)
        }
    }

    private func chooseDownload() {
        let items = selectedItems
        guard pickerID == nil, browser.canNavigate, transfers.acceptsNewJobs, !items.isEmpty, items.count == selection.count,
              let profile = browser.profile, let directory = browser.currentPath else { return }
        guard items.count <= 100 else { selectionError = .queueLimit; return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false; panel.canCreateDirectories = true
        panel.message = l10n.string(.transferDownloadPrompt)
        panel.prompt = l10n.string(.transferDownload)
        present(panel, profile: profile) { urls in
            guard let localDirectory = urls.first else { return [] }
            return try Self.downloadRequests(items, from: directory, to: localDirectory)
        }
    }

    static func downloadRequests(_ items: [SFTPBrowserEntry], from directory: RemotePath,
                                 to localDirectory: URL) throws -> [SFTPTransferRequest] {
        try items.map { entry in
            guard entry.canTransfer else { throw SFTPTransferError.unsupportedFile }
            return SFTPTransferRequest(direction: .download,
                localURL: localDirectory.appendingPathComponent(SFTPBrowserText.downloadName(entry.nameBytes)),
                remotePath: try directory.appending(bytes: entry.nameBytes), isDirectory: entry.kind == .directory)
        }
    }

    private func present(_ panel: NSOpenPanel, profile: ServerProfile,
                         requests: @escaping @MainActor ([URL]) async throws -> [SFTPTransferRequest]) {
        let id = UUID()
        pickerID = id; picker = panel
        let reply: @MainActor (NSApplication.ModalResponse) -> Void = { response in
            guard pickerID == id else { return }
            picker = nil
            guard response == .OK else { pickerID = nil; return }
            let urls = panel.urls
            Task {
                defer { if pickerID == id { pickerID = nil } }
                do {
                    let batch = try await requests(urls)
                    guard pickerID == id, browser.profile == profile, browser.phase != .idle,
                          transfers.acceptsNewJobs else { return }
                    transfers.enqueue(batch, profile: profile)
                } catch {
                    if pickerID == id { selectionError = error as? SFTPTransferError ?? .localIO }
                }
            }
        }
        if let window = NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: reply) }
        else { panel.begin(completionHandler: reply) }
    }
}
