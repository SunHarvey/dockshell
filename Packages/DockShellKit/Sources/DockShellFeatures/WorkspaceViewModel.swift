import Combine
import DockShellApplication
import DockShellDomain
import Foundation

public enum ServerScope: Hashable {
    case all, ungrouped, group(UUID)
}

enum WorkspaceCommand { case newServer, connectSelected, importServers, importCSV }

/// Main-actor presentation state; persistence and credentials stay behind the service actor.
@MainActor
public final class WorkspaceViewModel: ObservableObject {
    @Published public var searchText = "" {
        didSet { if searchText != oldValue { cachedFilteredProfiles = nil } }
    }
    @Published public var scope: ServerScope = .all {
        didSet {
            if scope != oldValue {
                cachedFilteredProfiles = nil
                selectedProfileID = nil
            }
        }
    }
    @Published public var selectedProfileID: UUID?
    @Published public private(set) var profiles: [ServerProfile] = [] {
        didSet { cachedFilteredProfiles = nil; catalogRevision &+= 1 }
    }
    @Published public private(set) var groups: [ServerGroup] = [] {
        didSet { cachedFilteredProfiles = nil; catalogRevision &+= 1 }
    }
    @Published public private(set) var isLoading = false
    @Published public private(set) var isMutating = false
    @Published public private(set) var loadError: DockShellError?
    @Published public var operationError: DockShellError?
    @Published public private(set) var cleanupPending = false
    /// Window-owned UI requests keep menu-bar shortcuts independent of popup lifetimes.
    let commandRequests = PassthroughSubject<WorkspaceCommand, Never>()
    private let service: WorkspaceService
    private(set) var catalogRevision: UInt64 = 0
    private var cachedFilteredProfiles: [ServerProfile]?
    let configurationReader: (any SSHConfigurationReading)?
    let csvReader: (any ServerCSVReading)?

    public init(service: WorkspaceService, configurationReader: (any SSHConfigurationReading)? = nil,
                csvReader: (any ServerCSVReading)? = nil) {
        self.service = service; self.configurationReader = configurationReader; self.csvReader = csvReader
    }

    public var canImportServers: Bool { configurationReader != nil }
    public var canImportCSV: Bool { csvReader != nil }

    public func prepareImportRows(_ rows: [ServerImportRow]) async throws -> [ServerImportRow] {
        try await service.prepareImportRows(rows)
    }

    public func importServers(_ rows: [ServerImportRow], into group: ServerImportGroup) async throws -> ServerImportReceipt {
        guard !isMutating else { throw DockShellError.storageUnavailable }
        isMutating = true
        defer { isMutating = false }
        let (state, receipt) = try await service.importServers(rows, into: group)
        apply(state)
        searchText = ""
        if let id = receipt.groupID { scope = .group(id) }
        selectedProfileID = receipt.insertedIDs.first
        return receipt
    }

    public var selectedProfile: ServerProfile? {
        guard let selectedProfileID else { return nil }
        return profiles.first { $0.id == selectedProfileID }
    }
    public var hasLoadError: Bool { loadError != nil }
    public var isSearching: Bool { !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    public var isFiltering: Bool { isSearching || scope != .all }

    func request(_ command: WorkspaceCommand) {
        guard !isLoading, !isMutating, !hasLoadError else { return }
        commandRequests.send(command)
    }

    public var filteredProfiles: [ServerProfile] {
        if let cachedFilteredProfiles { return cachedFilteredProfiles }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if scope == .all && query.isEmpty { return profiles }
        let matchingGroups: Set<UUID> = query.isEmpty ? [] : Set(
            groups.lazy.filter { $0.name.localizedStandardContains(query) }.map(\.id)
        )
        let filtered = profiles.filter { profile in
            switch scope {
            case .ungrouped where profile.groupID != nil: return false
            case .group(let id) where profile.groupID != id: return false
            default: break
            }
            return query.isEmpty || profile.groupID.map(matchingGroups.contains) == true
                || profile.name.localizedStandardContains(query) || profile.host.localizedStandardContains(query)
                || profile.username.localizedStandardContains(query)
        }
        cachedFilteredProfiles = filtered
        return filtered
    }

    public func load() async {
        guard !isLoading else { return }
        isLoading = true
        loadError = nil
        defer { isLoading = false }
        do { apply(try await service.load()) }
        catch is CancellationError { }
        catch { loadError = (error as? DockShellError) ?? .storageUnavailable }
    }

    public func save(_ draft: ServerDraft) async throws {
        isMutating = true
        defer { isMutating = false }
        do { apply(try await service.save(draft)) }
        catch {
            // A failed cross-store save can still leave durable cleanup work to display.
            if let state = try? await service.load() { apply(state) }
            throw error
        }
        scope = .all
        searchText = ""
        selectedProfileID = draft.id
    }

    public func saveGroup(id: UUID, name: String) async throws {
        isMutating = true
        defer { isMutating = false }
        apply(try await service.saveGroup(id: id, name: name))
    }

    public func deleteServer(id: UUID) async {
        isMutating = true
        defer { isMutating = false }
        do { apply(try await service.deleteServer(id: id)) }
        catch { operationError = (error as? DockShellError) ?? .storageUnavailable }
    }

    public func deleteGroup(id: UUID) async {
        isMutating = true
        defer { isMutating = false }
        do { apply(try await service.deleteGroup(id: id)) }
        catch { operationError = (error as? DockShellError) ?? .storageUnavailable }
    }

    public func keyBookmark(for url: URL) async throws -> Data { try await service.keyBookmark(for: url) }
    public func keyDisplayName(for bookmark: Data) async throws -> String { try await service.keyDisplayName(for: bookmark) }

    private func apply(_ state: WorkspaceState) {
        profiles = state.snapshot.profiles
        groups = state.snapshot.groups
        cleanupPending = state.hasPendingCredentialCleanup
        if let id = selectedProfileID, !profiles.contains(where: { $0.id == id }) { selectedProfileID = nil }
        if case .group(let id) = scope, !groups.contains(where: { $0.id == id }) { scope = .all }
    }
}
