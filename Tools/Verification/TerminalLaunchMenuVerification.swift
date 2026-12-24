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
        var connectedID: UUID?

        func menu(profiles: [ServerProfile], groups: [ServerGroup], canCreate: Bool) -> NSMenu {
            NSHostingMenu(rootView: TerminalLaunchMenuItems(profiles: profiles, groups: groups,
                canOpenLocal: true, canCreateServer: canCreate, canConnect: true, l10n: l10n,
                openLocal: { otherActions += 1 }, createServer: { creations += 1 },
                connect: { id in connectedID = id; otherActions += 1 }))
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
        let ungrouped = ServerProfile(name: "服务器 A", host: "192.0.2.1", username: "fixture", authentication: .agent)
        let empty = ServerGroup(name: "csv-import")
        let mixed = menu(profiles: [server, ungrouped], groups: [empty, group], canCreate: true)
        let home = NSHostingMenu(rootView: SavedServerMenuItems(profiles: [server, ungrouped], groups: [empty, group],
            canConnect: true, connect: { connectedID = $0 }))
        for choices in [mixed, home] {
            guard choices.item(withTitle: empty.name) == nil else {
                throw Failure("Empty groups must be hidden in server menus")
            }
            guard let direct = choices.item(withTitle: ungrouped.name), direct.submenu == nil,
                  let submenu = choices.item(withTitle: group.name)?.submenu,
                  let member = submenu.item(withTitle: server.name) else {
                throw Failure("Grouped and ungrouped servers must display only their names")
            }
            guard direct.toolTip == "fixture@192.0.2.1", member.toolTip == "fixture@menu.invalid" else {
                throw Failure("Missing endpoint tooltip: root=\(String(describing: direct.toolTip)), group=\(String(describing: member.toolTip))")
            }
            choices.performActionForItem(at: choices.index(of: direct))
            guard connectedID == ungrouped.id else { throw Failure("Root action connected to the wrong server") }
            submenu.performActionForItem(at: submenu.index(of: member))
            guard connectedID == server.id else { throw Failure("Group action connected to the wrong server") }
        }
        let busy = menu(profiles: [server], groups: [group], canCreate: false)
        guard busy.item(withTitle: l10n.string(.serverNew))?.isEnabled == false else {
            throw Failure("An unavailable catalog still enabled New server")
        }
        print("PASS shared terminal launch menu (\(l10n.language)): home and launch menus show names, endpoint tooltips and route by ID")
    }

    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }
}
#endif
