#if DEBUG
import AppKit
import DockShellDomain
@testable import DockShellFeatures
import SwiftUI

@available(macOS 14.4, *)
@MainActor
enum TerminalLaunchMenuVerification {
    static func run(l10n: L10n) throws {
        let group = ServerGroup(name: "Menu fixture group")
        let server = ServerProfile(name: "Menu fixture", host: "menu.invalid",
                                   username: "fixture", authentication: .agent, groupID: group.id)
        var creations = 0
        var otherActions = 0

        func menu(profiles: [ServerProfile], groups: [ServerGroup], canCreate: Bool) -> NSMenu {
            NSHostingMenu(rootView: TerminalLaunchMenuItems(profiles: profiles, groups: groups,
                canOpenLocal: true, canCreateServer: canCreate, canConnect: true, l10n: l10n,
                openLocal: { otherActions += 1 }, createServer: { creations += 1 },
                connect: { _ in otherActions += 1 }))
        }

        for profiles in [[], [server]] {
            let launch = menu(profiles: profiles, groups: profiles.isEmpty ? [] : [group], canCreate: true)
            let title = l10n.string(.serverNew)
            guard launch.items.first?.title == l10n.string(.terminalOpen),
                  launch.items.filter({ $0.title == title }).count == 1,
                  launch.indexOfItem(withTitle: title) == 1,
                  let item = launch.item(withTitle: title), item.isEnabled, item.submenu == nil else {
                throw Failure("New server must be a single enabled command beside Open local terminal")
            }
            if !profiles.isEmpty, launch.item(withTitle: group.name)?.submenu == nil {
                throw Failure("Saved server groups must remain reachable alongside New server")
            }
            launch.performActionForItem(at: launch.index(of: item))
        }
        guard creations == 2, otherActions == 0 else {
            throw Failure("New server did not dispatch only its own action")
        }
        let busy = menu(profiles: [server], groups: [group], canCreate: false)
        guard busy.item(withTitle: l10n.string(.serverNew))?.isEnabled == false else {
            throw Failure("An unavailable catalog still enabled New server")
        }
        print("PASS shared terminal launch menu (\(l10n.language)): New server is a direct action in empty and grouped catalogs")
    }

    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }
}
#endif
