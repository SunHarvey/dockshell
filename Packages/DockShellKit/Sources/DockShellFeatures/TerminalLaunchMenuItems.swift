import DockShellDomain
import SwiftUI

/// Shared launch choices for the title-bar menu and the menu following the last tab.
struct TerminalLaunchMenuItems: View {
    let profiles: [ServerProfile]
    let groups: [ServerGroup]
    let canOpenLocal: Bool
    let canCreateServer: Bool
    let canConnect: Bool
    let l10n: L10n
    let openLocal: () -> Void
    let createServer: () -> Void
    let connect: (UUID) -> Void

    var body: some View {
        Button(action: openLocal) {
            Label(l10n.string(.terminalOpen), systemImage: "terminal")
        }
        .disabled(!canOpenLocal)
        .accessibilityIdentifier("dockshell.terminal.open-local")
        Button(action: createServer) {
            Label(l10n.string(.serverNew), systemImage: "plus")
        }
        .disabled(!canCreateServer)
        .accessibilityIdentifier("dockshell.terminal.new-server")
        if !profiles.isEmpty {
            Divider()
            SavedServerMenuItems(profiles: profiles, groups: groups, canConnect: canConnect, connect: connect)
        }
    }
}

/// Groups are direct submenus. Ungrouped servers stay beside the groups at the root.
struct SavedServerMenuItems: View {
    let profiles: [ServerProfile]
    let groups: [ServerGroup]
    let canConnect: Bool
    let connect: (UUID) -> Void

    var body: some View {
        let profilesByGroup = Dictionary(grouping: profiles, by: \.groupID)
        ForEach(groups) { group in
            if let members = profilesByGroup[group.id] {
                Menu {
                    serverButtons(members)
                } label: {
                    Label(group.name, systemImage: "folder")
                }
                .disabled(!canConnect)
                .accessibilityIdentifier("dockshell.terminal.open-group." + group.id.uuidString)
            }
        }
        serverButtons(profilesByGroup[nil] ?? [])
    }

    private func serverButtons(_ servers: [ServerProfile]) -> some View {
        ForEach(servers) { profile in
            Button { connect(profile.id) } label: {
                Text(verbatim: profile.name)
            }
            .help(Text(verbatim: profile.username + "@" + profile.host))
            .disabled(!canConnect)
            .accessibilityIdentifier("dockshell.terminal.open-server." + profile.id.uuidString)
        }
    }
}
