import AppKit
import DockShellFeatures
import DockShellInfrastructure
import SwiftUI

/// One modeless window leaves the terminal available while GitHub responds.
@MainActor
final class UpdateCheckWindow: NSObject, NSWindowDelegate {
    private var window: NSWindow?

    func show(l10n: L10n) {
        if let window {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 390, height: 152),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = l10n.string(.updateTitle)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.delegate = self
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        window.contentView = NSHostingView(rootView: UpdateCheckView(l10n: l10n, installedVersion: version) {
            [weak window] in window?.close()
        })
        window.center()
        self.window = window
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        window?.contentView = nil
        window = nil
    }
}

private struct UpdateCheckView: View {
    let l10n: L10n
    let installedVersion: String?
    let close: () -> Void

    private enum Phase {
        case checking, failed, finished(GitHubReleaseChecker.Result)
    }

    @ViewState<Phase> private var state = .checking
    @ViewState<Int> private var attempt = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                if case .checking = state { ProgressView().controlSize(.small) }
                Text(verbatim: headline).font(.headline)
            }
            if let installedVersion {
                Text(verbatim: l10n.string(.updateInstalled) + " " + installedVersion)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            HStack {
                if case .failed = state {
                    Link(l10n.string(.updateReleasePage), destination: GitHubReleaseChecker.releasesURL)
                }
                Spacer()
                Button(l10n.string(.updateClose), action: close)
                    .keyboardShortcut(.cancelAction)
                switch state {
                case .finished(.available(_, let download)):
                    Link(l10n.string(download == nil ? .updateReleasePage : .updateDownload),
                         destination: download ?? GitHubReleaseChecker.releasesURL)
                        .buttonStyle(.borderedProminent)
                case .failed:
                    Button(l10n.string(.retry)) {
                        state = .checking
                        attempt += 1
                    }
                    .keyboardShortcut(.defaultAction)
                default: EmptyView()
                }
            }
        }
        .padding(20)
        .task(id: attempt) {
            guard let installedVersion else { state = .failed; return }
            do {
                let result = try await GitHubReleaseChecker().check(currentVersion: installedVersion)
                if !Task.isCancelled { state = .finished(result) }
            } catch {
                if !Task.isCancelled { state = .failed }
            }
        }
    }

    private var headline: String {
        switch state {
        case .checking: l10n.string(.updateChecking)
        case .failed: l10n.string(.updateFailed)
        case .finished(.upToDate): l10n.string(.updateCurrent)
        case .finished(.available(let version, _)): l10n.string(.updateAvailable) + " " + version
        }
    }
}
