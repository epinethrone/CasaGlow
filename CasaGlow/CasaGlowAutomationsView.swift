import SwiftUI
import Combine

struct CasaGlowAutomation: Identifiable, Equatable, Codable {
    enum Status: String, Equatable, Codable {
        case enabled = "on"
        case disabled = "off"
        case unavailable
        case unknown

        init(homeAssistantState: String) {
            switch homeAssistantState.lowercased() {
            case "on": self = .enabled
            case "off": self = .disabled
            case "unavailable": self = .unavailable
            default: self = .unknown
            }
        }
    }

    let id: String
    let name: String
    var status: Status
    let lastTriggered: Date?
    let homeAssistantIcon: String?
    let configurationID: String?
    let mode: String?
    let currentRuns: Int
    var categoryID: String?
    var labelIDs: [String]

    var isEnabled: Bool {
        status == .enabled
    }

    var canToggle: Bool {
        status == .enabled || status == .disabled
    }

    var needsAttention: Bool {
        !canToggle
    }

    var isRunning: Bool {
        currentRuns > 0
    }

    /// Home Assistant defaults automation entities to `mdi:robot` when no
    /// custom icon is assigned, so CasaGlow keeps that same fallback.
    var resolvedIconSlug: String {
        MDIIconRegistry.slug(from: homeAssistantIcon) ?? "robot"
    }
}

struct CasaGlowAutomationCategory: Identifiable, Equatable, Codable {
    let id: String
    let name: String
    let icon: String?
}

struct CasaGlowAutomationLabel: Identifiable, Equatable, Codable {
    let id: String
    let name: String
    let color: String?
    let icon: String?
}

private struct AutomationOrganizationMetadata {
    let categories: [CasaGlowAutomationCategory]
    let labels: [CasaGlowAutomationLabel]
    let categoryByEntityID: [String: String]
    let labelIDsByEntityID: [String: [String]]
}

private struct AutomationListSnapshot: Codable {
    let automations: [CasaGlowAutomation]
    let categories: [CasaGlowAutomationCategory]
    let labels: [CasaGlowAutomationLabel]
}

@MainActor
final class CasaGlowAutomationsModel: ObservableObject {
    @Published private(set) var automations: [CasaGlowAutomation] = []
    @Published private(set) var categories: [CasaGlowAutomationCategory] = []
    @Published private(set) var labels: [CasaGlowAutomationLabel] = []
    @Published private(set) var isLoading = false
    @Published private(set) var loadErrorMessage: String?
    @Published private(set) var pendingAutomationIDs: Set<String> = []
    @Published private(set) var pendingRunIDs: Set<String> = []
    @Published private(set) var pendingDeletionIDs: Set<String> = []
    @Published private(set) var actionErrors: [String: String] = [:]

    private let api: HomeAssistantAPI
    private var hasLoaded = false
    private var isFetching = false
    private var hasLoadedOrganization = false
    private var organizationMetadata: AutomationOrganizationMetadata?
    private var configurationCache: [
        String: (configuration: [String: Any], fetchedAt: Date)
    ] = [:]
    private var prefetchedConfigurationIDs: Set<String> = []
    private let configurationCacheLifetime: TimeInterval = 60
    private static let snapshotKey = "CasaGlow.automations.snapshot.v1"

    init(api: HomeAssistantAPI? = nil) {
        self.api = api ?? HomeAssistantAPI(
            baseURLString: CasaSecrets.haBaseURLString,
            token: CasaSecrets.haToken
        )

        if let snapshot = Self.loadSnapshot() {
            automations = snapshot.automations
            categories = snapshot.categories
            labels = snapshot.labels
        }
    }

    func automation(withID id: String) -> CasaGlowAutomation? {
        automations.first { $0.id == id }
    }

    func loadIfNeeded() async {
        guard !hasLoaded else { return }
        await fetchAutomations(showInitialProgress: true)
    }

    func refresh() async {
        await fetchAutomations(showInitialProgress: automations.isEmpty)
    }

    func retry() async {
        await fetchAutomations(showInitialProgress: automations.isEmpty)
    }

    func isUpdating(_ automationID: String) -> Bool {
        pendingAutomationIDs.contains(automationID)
    }

    func isRunningRequest(_ automationID: String) -> Bool {
        pendingRunIDs.contains(automationID)
    }

    func isDeleting(_ automationID: String) -> Bool {
        pendingDeletionIDs.contains(automationID)
    }

    func clearActionError(for automationID: String) {
        actionErrors[automationID] = nil
    }

    func cachedConfiguration(for automation: CasaGlowAutomation?) -> [String: Any]? {
        guard
            let configurationID = automation?.configurationID,
            let cached = configurationCache[configurationID],
            Date().timeIntervalSince(cached.fetchedAt) < configurationCacheLifetime
        else { return nil }
        return cached.configuration
    }

    func prefetchConfiguration(for automation: CasaGlowAutomation) {
        guard
            let configurationID = automation.configurationID,
            cachedConfiguration(for: automation) == nil,
            prefetchedConfigurationIDs.insert(configurationID).inserted
        else { return }

        Task { [weak self] in
            guard let self else { return }
            defer { prefetchedConfigurationIDs.remove(configurationID) }

            do {
                let configuration = try await api.fetchAutomationConfiguration(
                    id: configurationID
                )
                configurationCache[configurationID] = (
                    configuration: configuration,
                    fetchedAt: Date()
                )
            } catch {
                // Prefetching is opportunistic. The editor performs the same
                // request on demand and owns any user-facing failure state.
            }
        }
    }

    func invalidateCachedConfiguration(for automation: CasaGlowAutomation?) {
        guard let configurationID = automation?.configurationID else { return }
        configurationCache[configurationID] = nil
    }

    func setEnabled(_ enabled: Bool, for automationID: String) {
        guard
            !pendingAutomationIDs.contains(automationID),
            let index = automations.firstIndex(where: { $0.id == automationID }),
            automations[index].canToggle,
            automations[index].isEnabled != enabled
        else { return }

        let previousStatus = automations[index].status
        automations[index].status = enabled ? .enabled : .disabled
        pendingAutomationIDs.insert(automationID)
        actionErrors[automationID] = nil

        Task { [weak self] in
            guard let self else { return }

            do {
                try await api.callLightService(
                    entityId: automationID,
                    domain: "automation",
                    service: enabled ? "turn_on" : "turn_off"
                )
                pendingAutomationIDs.remove(automationID)
            } catch is CancellationError {
                revertToggle(for: automationID, to: previousStatus, message: nil)
            } catch {
                revertToggle(
                    for: automationID,
                    to: previousStatus,
                    message: "Couldn’t update this automation. Try again."
                )
            }
        }
    }

    func run(_ automationID: String) {
        guard
            !pendingRunIDs.contains(automationID),
            let automation = automation(withID: automationID),
            automation.canToggle
        else { return }

        pendingRunIDs.insert(automationID)
        actionErrors[automationID] = nil

        Task { [weak self] in
            guard let self else { return }

            do {
                try await api.callLightService(
                    entityId: automationID,
                    domain: "automation",
                    service: "trigger",
                    data: ["skip_condition": false]
                )
                pendingRunIDs.remove(automationID)
                await refresh()
            } catch is CancellationError {
                pendingRunIDs.remove(automationID)
            } catch {
                pendingRunIDs.remove(automationID)
                actionErrors[automationID] = "Couldn’t run this automation. Try again."
            }
        }
    }

    func delete(_ automation: CasaGlowAutomation) {
        guard
            !pendingDeletionIDs.contains(automation.id),
            let configurationID = automation.configurationID
        else {
            if automation.configurationID == nil {
                actionErrors[automation.id] =
                    "Home Assistant does not expose a deletable configuration for this automation."
            }
            return
        }

        pendingDeletionIDs.insert(automation.id)
        actionErrors[automation.id] = nil

        Task { [weak self] in
            guard let self else { return }

            do {
                try await api.deleteAutomationConfiguration(id: configurationID)
                pendingDeletionIDs.remove(automation.id)
                configurationCache[configurationID] = nil
                automations.removeAll { $0.id == automation.id }
            } catch is CancellationError {
                pendingDeletionIDs.remove(automation.id)
            } catch {
                pendingDeletionIDs.remove(automation.id)
                actionErrors[automation.id] = "Couldn’t delete this automation. Try again."
            }
        }
    }

    private func fetchAutomations(showInitialProgress: Bool) async {
        // `.task`, pull-to-refresh, and Retry can briefly overlap during view
        // transitions. The active request remains authoritative.
        guard !isFetching else { return }

        isFetching = true
        if showInitialProgress { isLoading = true }
        if automations.isEmpty { loadErrorMessage = nil }

        defer {
            isFetching = false
            isLoading = false
        }

        do {
            let organizationTask = hasLoadedOrganization
                ? nil
                : Task { await Self.fetchOrganizationMetadata() }
            let allStates = try await api.fetchAllStates()
            try Task.checkCancellation()

            let currentByID = Dictionary(
                uniqueKeysWithValues: automations.map { ($0.id, $0) }
            )
            var fetched = allStates.compactMap(Self.parseAutomation)

            if let organization = organizationMetadata {
                for index in fetched.indices {
                    fetched[index].categoryID = organization.categoryByEntityID[fetched[index].id]
                    fetched[index].labelIDs = organization.labelIDsByEntityID[fetched[index].id] ?? []
                }
            }

            // A refresh may race Home Assistant's state propagation after an
            // optimistic toggle. Preserve the local status until it completes.
            for index in fetched.indices where pendingAutomationIDs.contains(fetched[index].id) {
                if let current = currentByID[fetched[index].id] {
                    fetched[index].status = current.status
                }
            }

            automations = fetched.sorted(by: Self.sortByName)
            for automation in automations.prefix(12) {
                prefetchConfiguration(for: automation)
            }
            hasLoaded = true
            loadErrorMessage = nil
            persistSnapshot()

            // Organization metadata is useful for grouping, but it must never
            // delay the primary list. Apply it after the rows are already
            // visible, preserving their order and interaction state.
            if let organizationTask,
               let organization = await organizationTask.value {
                categories = organization.categories
                labels = organization.labels
                organizationMetadata = organization
                hasLoadedOrganization = true

                for index in automations.indices {
                    automations[index].categoryID =
                        organization.categoryByEntityID[automations[index].id]
                    automations[index].labelIDs =
                        organization.labelIDsByEntityID[automations[index].id] ?? []
                }
                persistSnapshot()
            }
        } catch is CancellationError {
            return
        } catch let urlError as URLError where urlError.code == .cancelled {
            return
        } catch {
            // Preserve the last good list during refresh failures. Pulling
            // again is the natural retry and the rows remain controllable.
            if automations.isEmpty {
                loadErrorMessage = Self.readableMessage(for: error)
            }
        }
    }

    private static func loadSnapshot() -> AutomationListSnapshot? {
        guard let data = UserDefaults.standard.data(forKey: snapshotKey) else {
            return nil
        }
        return try? JSONDecoder().decode(AutomationListSnapshot.self, from: data)
    }

    private func persistSnapshot() {
        let snapshot = AutomationListSnapshot(
            automations: automations,
            categories: categories,
            labels: labels
        )
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        UserDefaults.standard.set(data, forKey: Self.snapshotKey)
    }

    private func revertToggle(
        for automationID: String,
        to previousStatus: CasaGlowAutomation.Status,
        message: String?
    ) {
        if let index = automations.firstIndex(where: { $0.id == automationID }) {
            automations[index].status = previousStatus
        }
        pendingAutomationIDs.remove(automationID)
        actionErrors[automationID] = message
    }

    private static func sortByName(
        _ lhs: CasaGlowAutomation,
        _ rhs: CasaGlowAutomation
    ) -> Bool {
        let nameOrder = lhs.name.localizedStandardCompare(rhs.name)
        return nameOrder == .orderedSame
            ? lhs.id < rhs.id
            : nameOrder == .orderedAscending
    }

    private static func parseAutomation(_ state: [String: Any]) -> CasaGlowAutomation? {
        guard
            let entityID = state["entity_id"] as? String,
            entityID.hasPrefix("automation.")
        else { return nil }

        let attributes = state["attributes"] as? [String: Any] ?? [:]
        let rawName = (attributes["friendly_name"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackName = entityID
            .dropFirst("automation.".count)
            .replacingOccurrences(of: "_", with: " ")
            .capitalized
        let name = rawName.flatMap { $0.isEmpty ? nil : $0 } ?? fallbackName
        let rawIcon = (attributes["icon"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let homeAssistantIcon = rawIcon.flatMap { $0.isEmpty ? nil : $0 }
        let configurationID = (attributes["id"] as? String).flatMap {
            $0.isEmpty ? nil : $0
        }
        let mode = (attributes["mode"] as? String).flatMap {
            $0.isEmpty ? nil : $0
        }

        return CasaGlowAutomation(
            id: entityID,
            name: name,
            status: .init(homeAssistantState: state["state"] as? String ?? "unknown"),
            lastTriggered: parseDate(attributes["last_triggered"]),
            homeAssistantIcon: homeAssistantIcon,
            configurationID: configurationID,
            mode: mode,
            currentRuns: integer(attributes["current"]) ?? 0,
            categoryID: nil,
            labelIDs: []
        )
    }

    private nonisolated static func fetchOrganizationMetadata() async -> AutomationOrganizationMetadata? {
        let webSocket = HAWebSocketClient()
        await webSocket.connect(
            baseURLString: CasaSecrets.haBaseURLString,
            token: CasaSecrets.haToken,
            onStateChange: { _, _, _, _, _, _ in },
            onDisconnect: {}
        )

        do {
            async let categoryResult = webSocket.sendCommand(
                type: "config/category_registry/list",
                payload: ["scope": "automation"]
            )
            async let labelResult = webSocket.sendCommand(
                type: "config/label_registry/list"
            )
            async let entityResult = webSocket.sendCommand(
                type: "config/entity_registry/list"
            )

            let categoryPayload = (try await categoryResult as? [[String: Any]]) ?? []
            let labelPayload = (try await labelResult as? [[String: Any]]) ?? []
            let entityPayload = (try await entityResult as? [[String: Any]]) ?? []
            await webSocket.disconnect()

            let categories = categoryPayload.compactMap { item -> CasaGlowAutomationCategory? in
                guard
                    let id = item["category_id"] as? String,
                    let name = item["name"] as? String
                else { return nil }
                return CasaGlowAutomationCategory(
                    id: id,
                    name: name,
                    icon: item["icon"] as? String
                )
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

            let labels = labelPayload.compactMap { item -> CasaGlowAutomationLabel? in
                guard
                    let id = item["label_id"] as? String,
                    let name = item["name"] as? String
                else { return nil }
                return CasaGlowAutomationLabel(
                    id: id,
                    name: name,
                    color: item["color"] as? String,
                    icon: item["icon"] as? String
                )
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

            var categoryByEntityID: [String: String] = [:]
            var labelIDsByEntityID: [String: [String]] = [:]
            for entity in entityPayload {
                guard
                    let entityID = entity["entity_id"] as? String,
                    entityID.hasPrefix("automation.")
                else { continue }

                if let categories = entity["categories"] as? [String: Any],
                   let categoryID = categories["automation"] as? String {
                    categoryByEntityID[entityID] = categoryID
                }

                if let labelIDs = entity["labels"] as? [String] {
                    labelIDsByEntityID[entityID] = labelIDs
                } else if let labelIDs = entity["labels"] as? Set<String> {
                    labelIDsByEntityID[entityID] = Array(labelIDs)
                }
            }

            return AutomationOrganizationMetadata(
                categories: categories,
                labels: labels,
                categoryByEntityID: categoryByEntityID,
                labelIDsByEntityID: labelIDsByEntityID
            )
        } catch {
            await webSocket.disconnect()
            return nil
        }
    }

    private static func parseDate(_ rawValue: Any?) -> Date? {
        guard let raw = rawValue as? String, !raw.isEmpty else { return nil }

        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let parsed = fractional.date(from: raw) { return parsed }

        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: raw)
    }

    private static func integer(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let string = value as? String { return Int(string) }
        return nil
    }

    private static func readableMessage(for error: Error) -> String {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost:
                return "CasaGlow can’t reach your network right now."
            case .timedOut:
                return "Home Assistant took too long to respond."
            default:
                break
            }
        }

        return "CasaGlow couldn’t load your automations."
    }
}

private enum AutomationFilter: String, CaseIterable, Identifiable {
    case all
    case enabled
    case disabled
    case attention

    var id: Self { self }

    var title: String {
        switch self {
        case .all: "All"
        case .enabled: "On"
        case .disabled: "Off"
        case .attention: "Issues"
        }
    }

    func includes(_ automation: CasaGlowAutomation) -> Bool {
        switch self {
        case .all: true
        case .enabled: automation.status == .enabled
        case .disabled: automation.status == .disabled
        case .attention: automation.needsAttention
        }
    }
}

private enum AutomationSortOrder: String, CaseIterable, Identifiable {
    case name
    case lastRun

    var id: Self { self }

    var title: String {
        switch self {
        case .name: "Name"
        case .lastRun: "Last Run"
        }
    }
}

private struct AutomationSection: Identifiable {
    let id: String
    let title: String
    let automations: [CasaGlowAutomation]
}

private struct AutomationDisclosureSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    @State private var isExpanded = true

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            content()
                .padding(.top, 10)
        } label: {
            Text(title)
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(.white)
        }
        .tint(.white.opacity(0.54))
    }
}

private enum AutomationEditorRoute: Identifiable {
    case create
    case edit(String)

    var id: String {
        switch self {
        case .create: "create"
        case .edit(let automationID): "edit-\(automationID)"
        }
    }
}

struct CasaGlowAutomationsView: View {
    @StateObject private var model = CasaGlowAutomationsModel()
    @State private var searchText: String
    @State private var isSearchPresented = false
    @FocusState private var isSearchFocused: Bool
    @State private var selectedFilter: AutomationFilter = .all
    @State private var selectedSortOrder: AutomationSortOrder = .name
    @State private var selectedCategoryID: String?
    @State private var selectedLabelID: String?
    @State private var statusFilterSnapshotIDs: Set<String>?
    @State private var editorRoute: AutomationEditorRoute?
    @State private var automationPendingDeletion: CasaGlowAutomation?

    init(initialSearchText: String = "") {
        _searchText = State(initialValue: initialSearchText)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                background

                Group {
                    if model.isLoading && model.automations.isEmpty {
                        loadingState
                    } else if let message = model.loadErrorMessage, model.automations.isEmpty {
                        errorState(message)
                    } else if model.automations.isEmpty {
                        emptyState
                    } else {
                        automationsContent
                    }
                }
            }
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if isSearchPresented {
                        HStack(spacing: 7) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 13, weight: .semibold))

                            TextField("Search", text: $searchText)
                                .textFieldStyle(.plain)
                                .focused($isSearchFocused)
                                .submitLabel(.done)
                                .onSubmit {
                                    isSearchFocused = false
                                    if searchText.isEmpty {
                                        isSearchPresented = false
                                    }
                                }

                            Button {
                                searchText = ""
                                isSearchFocused = false
                                isSearchPresented = false
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 13, weight: .semibold))
                            }
                            .buttonStyle(.plain)
                        }
                        .frame(width: 176)
                        .foregroundStyle(.white)
                    } else {
                        Button {
                            isSearchPresented = true
                            Task { @MainActor in
                                isSearchFocused = true
                            }
                        } label: {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 13, weight: .semibold))
                                .frame(width: 22, height: 22)
                        }
                        .controlSize(.mini)
                        .tint(.white)
                        .accessibilityLabel("Search automations")
                    }
                }

                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        editorRoute = .create
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 13, weight: .semibold))
                            .frame(width: 22, height: 22)
                    }
                    .controlSize(.mini)
                    .tint(.white)
                    .accessibilityLabel("Create automation")
                    .accessibilityHint("Creates an automation in CasaGlow")

                    filterMenu
                }
            }
        }
        .task {
            await model.loadIfNeeded()
        }
        .fullScreenCover(item: $editorRoute) { route in
            let selectedAutomation = automation(for: route)
            CasaGlowAutomationEditor(
                automation: selectedAutomation,
                initialConfiguration: model.cachedConfiguration(
                    for: selectedAutomation
                ),
                onSaved: {
                    model.invalidateCachedConfiguration(for: selectedAutomation)
                    await model.refresh()
                }
            )
        }
        .alert(
            "Delete Automation?",
            isPresented: Binding(
                get: { automationPendingDeletion != nil },
                set: { if !$0 { automationPendingDeletion = nil } }
            ),
            presenting: automationPendingDeletion
        ) { automation in
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                model.delete(automation)
            }
        } message: { automation in
            Text("This permanently removes \(automation.name) from Home Assistant for everyone.")
        }
    }

    private var background: some View {
        ZStack {
            LinearGradient(
                colors: CasaGlowDashboardView.Palette.backgroundGradientColors,
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            Rectangle()
                .fill(.ultraThinMaterial)
                .opacity(0.55)
        }
        .ignoresSafeArea()
    }

    private var automationsContent: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                if visibleAutomations.isEmpty {
                    noResultsState
                } else {
                    ForEach(sections) { section in
                        automationSection(section)
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 116)
        }
        .scrollIndicators(.hidden)
        .defaultScrollAnchor(.top)
        .refreshable {
            await model.refresh()
        }
    }

    private var filterMenu: some View {
        Menu {
            Section("Status") {
                ForEach(AutomationFilter.allCases) { filter in
                    Button {
                        selectStatusFilter(filter)
                    } label: {
                        Label(
                            filter.title,
                            systemImage: selectedFilter == filter ? "checkmark" : filterSymbol(filter)
                        )
                    }
                }
            }

            if !model.categories.isEmpty {
                Section("Category") {
                    Button {
                        selectedCategoryID = nil
                    } label: {
                        Label(
                            "All Categories",
                            systemImage: selectedCategoryID == nil ? "checkmark" : "square.grid.2x2"
                        )
                    }

                    ForEach(model.categories) { category in
                        Button {
                            selectedCategoryID = category.id
                        } label: {
                            Label(
                                category.name,
                                systemImage: selectedCategoryID == category.id ? "checkmark" : "folder"
                            )
                        }
                    }
                }
            }

            if !model.labels.isEmpty {
                Section("Label") {
                    Button {
                        selectedLabelID = nil
                    } label: {
                        Label(
                            "Any Label",
                            systemImage: selectedLabelID == nil ? "checkmark" : "tag"
                        )
                    }

                    ForEach(model.labels) { label in
                        Button {
                            selectedLabelID = label.id
                        } label: {
                            Label(
                                label.name,
                                systemImage: selectedLabelID == label.id ? "checkmark" : "tag"
                            )
                        }
                    }
                }
            }

            Section("Sort") {
                ForEach(AutomationSortOrder.allCases) { order in
                    Button {
                        selectedSortOrder = order
                    } label: {
                        Label(
                            order.title,
                            systemImage: selectedSortOrder == order ? "checkmark" : "arrow.up.arrow.down"
                        )
                    }
                }
            }
        } label: {
            Image(
                systemName: hasActiveFilters
                    ? "line.3.horizontal.decrease.circle.fill"
                    : "line.3.horizontal.decrease"
            )
            .font(.system(size: 13, weight: .semibold))
            .frame(width: 22, height: 22)
        }
        .controlSize(.mini)
        .tint(.white)
        .accessibilityLabel("Filter and sort automations")
    }

    private var hasActiveFilters: Bool {
        selectedFilter != .all
            || selectedCategoryID != nil
            || selectedLabelID != nil
            || selectedSortOrder != .name
    }

    private func filterSymbol(_ filter: AutomationFilter) -> String {
        switch filter {
        case .all: "rectangle.stack"
        case .enabled: "bolt.fill"
        case .disabled: "pause.fill"
        case .attention: "exclamationmark.triangle.fill"
        }
    }

    private func selectStatusFilter(_ filter: AutomationFilter) {
        selectedFilter = filter
        statusFilterSnapshotIDs = filter == .all
            ? nil
            : Set(model.automations.filter(filter.includes).map(\.id))
    }

    private var normalizedSearchText: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var visibleAutomations: [CasaGlowAutomation] {
        let terms = normalizedSearchText
            .split(whereSeparator: { $0.isWhitespace })
            .map { $0.lowercased() }

        return model.automations.filter { automation in
            if let statusFilterSnapshotIDs {
                guard statusFilterSnapshotIDs.contains(automation.id) else { return false }
            } else {
                guard selectedFilter.includes(automation) else { return false }
            }
            if let selectedCategoryID {
                guard automation.categoryID == selectedCategoryID else { return false }
            }
            if let selectedLabelID {
                guard automation.labelIDs.contains(selectedLabelID) else { return false }
            }
            guard !terms.isEmpty else { return true }

            let normalizedName = automation.name.lowercased()
            let entityTokens = automation.id
                .dropFirst("automation.".count)
                .lowercased()
                .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                .map(String.init)

            // Names use forgiving substring matching. Hidden entity IDs only
            // match at word boundaries, so a human search such as "cat"
            // finds "Cat meals" without also matching the "cat" buried in
            // an unrelated `notification` identifier.
            return terms.allSatisfy { term in
                normalizedName.contains(term)
                    || entityTokens.contains { $0.hasPrefix(term) }
            }
        }
    }

    private var sections: [AutomationSection] {
        var result = model.categories.compactMap { category -> AutomationSection? in
            let matches = sortedAutomations(
                visibleAutomations.filter { $0.categoryID == category.id }
            )
            guard !matches.isEmpty else { return nil }
            return AutomationSection(
                id: category.id,
                title: category.name,
                automations: matches
            )
        }

        let uncategorized = sortedAutomations(
            visibleAutomations.filter { automation in
                guard let categoryID = automation.categoryID else { return true }
                return !model.categories.contains { $0.id == categoryID }
            }
        )
        if !uncategorized.isEmpty {
            result.append(
                AutomationSection(
                    id: "uncategorized",
                    title: model.categories.isEmpty ? "Automations" : "Uncategorized",
                    automations: uncategorized
                )
            )
        }
        return result
    }

    private func sortedAutomations(_ automations: [CasaGlowAutomation]) -> [CasaGlowAutomation] {
        automations.sorted { lhs, rhs in
            switch selectedSortOrder {
            case .name:
                let result = lhs.name.localizedStandardCompare(rhs.name)
                return result == .orderedSame ? lhs.id < rhs.id : result == .orderedAscending
            case .lastRun:
                switch (lhs.lastTriggered, rhs.lastTriggered) {
                case let (lhsDate?, rhsDate?):
                    return lhsDate == rhsDate
                        ? lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
                        : lhsDate > rhsDate
                case (_?, nil):
                    return true
                case (nil, _?):
                    return false
                case (nil, nil):
                    return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
                }
            }
        }
    }

    private func automationSection(_ section: AutomationSection) -> some View {
        AutomationDisclosureSection(title: section.title) {
            LazyVStack(spacing: 10) {
                ForEach(section.automations) { automation in
                    automationRow(automation)
                }
            }
        }
        .id(section.id)
    }

    private func automationRow(_ automation: CasaGlowAutomation) -> some View {
        let isUpdating = model.isUpdating(automation.id)
        let actionError = model.actionErrors[automation.id]
        let isLight = automation.isEnabled
        let foreground = isLight ? Color.black : Color.white
        let secondary = isLight ? Color.black.opacity(0.52) : Color.white.opacity(0.56)
        let shape = RoundedRectangle(cornerRadius: 23, style: .continuous)

        return VStack(alignment: .leading, spacing: actionError == nil ? 0 : 10) {
            HStack(spacing: 12) {
                Button {
                    model.clearActionError(for: automation.id)
                    editorRoute = .edit(automation.id)
                } label: {
                    HStack(spacing: 12) {
                        ZStack {
                            Circle()
                                .fill(
                                    isLight
                                        ? CasaGlowDashboardView.Palette.activeIconAmber
                                        : Color.black.opacity(0.16)
                                )

                            MDIIcon(iconSlug: automation.resolvedIconSlug, size: 21)
                                .foregroundStyle(
                                    isLight
                                        ? Color.white
                                        : CasaGlowDashboardView.Palette.glyphAmber
                                )
                        }
                        .frame(width: 48, height: 48)
                        .overlay(alignment: .bottom) {
                            let labels = automationLabels(for: automation)
                            if !labels.isEmpty {
                                automationLabelBadge(
                                    labels,
                                    lightSurface: isLight
                                )
                                .offset(y: 6)
                            }
                        }
                        .accessibilityHidden(true)

                        VStack(alignment: .leading, spacing: 3) {
                            Text(automation.name)
                                .font(.headline.weight(.semibold))
                                .foregroundStyle(foreground)
                                .lineLimit(1)
                                .truncationMode(.tail)

                            Text(summaryText(for: automation, isUpdating: isUpdating))
                                .font(.subheadline)
                                .foregroundStyle(
                                    automation.needsAttention
                                        ? Color.orange.opacity(0.92)
                                        : secondary
                                )
                                .lineLimit(1)
                                .contentTransition(.opacity)
                        }

                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(automation.name)
                .accessibilityValue(summaryText(for: automation, isUpdating: isUpdating))
                .accessibilityHint("Edits this automation")

                if isUpdating {
                    ProgressView()
                        .controlSize(.small)
                        .tint(foreground.opacity(0.7))
                        .accessibilityHidden(true)
                }

                Toggle(
                    "",
                    isOn: Binding(
                        get: { automation.isEnabled },
                        set: { model.setEnabled($0, for: automation.id) }
                    )
                )
                .labelsHidden()
                .tint(.orange)
                .disabled(!automation.canToggle || isUpdating)
                .accessibilityLabel("\(automation.name) automation")
                .accessibilityValue(accessibilityValue(for: automation, isUpdating: isUpdating))
                .accessibilityHint(toggleHint(for: automation, isUpdating: isUpdating))
            }

            if let actionError {
                Label(actionError, systemImage: "exclamationmark.circle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isLight ? Color.orange : Color.orange.opacity(0.94))
                    .accessibilityLabel("Error: \(actionError)")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
        .background(
            isLight ? Color.white.opacity(0.94) : Color.black.opacity(0.19),
            in: shape
        )
        .contentShape(shape)
        .contextMenu {
            Button {
                model.run(automation.id)
            } label: {
                Label("Run Now", systemImage: "play.circle")
            }
            .tint(.primary)
            .disabled(
                !automation.canToggle
                    || model.isRunningRequest(automation.id)
                    || isUpdating
            )

            Button {
                model.clearActionError(for: automation.id)
                editorRoute = .edit(automation.id)
            } label: {
                Label("Edit", systemImage: "pencil")
            }
            .tint(.primary)

            Divider()

            Button(role: .destructive) {
                automationPendingDeletion = automation
            } label: {
                Label {
                    Text("Delete")
                        .foregroundStyle(.red)
                } icon: {
                    Image(systemName: "trash")
                        .foregroundStyle(.red)
                }
            }
            .tint(.red)
            .disabled(model.isDeleting(automation.id))
        }
        .onAppear {
            model.prefetchConfiguration(for: automation)
        }
    }

    private func automationLabelBadge(
        _ labels: [CasaGlowAutomationLabel],
        lightSurface: Bool
    ) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(labelColor(labels[0]))
                .frame(width: 6, height: 6)
                .overlay {
                    Circle()
                        .stroke(Color.white.opacity(0.44), lineWidth: 0.5)
                }

            Text(labels[0].name)
                .lineLimit(1)
                .truncationMode(.tail)

            if labels.count > 1 {
                Text("+\(labels.count - 1)")
                    .monospacedDigit()
            }
        }
        .font(.system(size: 9, weight: .semibold, design: .rounded))
        .foregroundStyle(lightSurface ? Color.black.opacity(0.68) : .white.opacity(0.80))
        .padding(.horizontal, 6)
        .frame(height: 17)
        .frame(maxWidth: 76)
        .background(
            lightSurface ? Color.white.opacity(0.92) : Color.black.opacity(0.54),
            in: Capsule()
        )
        .overlay {
            Capsule()
                .stroke(
                    lightSurface ? Color.black.opacity(0.10) : Color.white.opacity(0.16),
                    lineWidth: 0.5
                )
        }
        .shadow(color: Color.black.opacity(0.18), radius: 2, x: 0, y: 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Labels: \(labels.map(\.name).joined(separator: ", "))")
    }

    private func automationLabels(for automation: CasaGlowAutomation) -> [CasaGlowAutomationLabel] {
        let labelIDs = Set(automation.labelIDs)
        return model.labels.filter { labelIDs.contains($0.id) }
    }

    private func labelColor(_ label: CasaGlowAutomationLabel) -> Color {
        guard let raw = label.color?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty
        else {
            return CasaGlowDashboardView.Palette.glyphAmber
        }

        let hex = raw.hasPrefix("#") ? String(raw.dropFirst()) : raw
        guard hex.count == 6, let value = UInt64(hex, radix: 16) else {
            switch raw.lowercased() {
            case "red": return .red
            case "orange": return .orange
            case "yellow": return .yellow
            case "green": return .green
            case "blue": return .blue
            case "purple": return .purple
            case "pink": return .pink
            default: return CasaGlowDashboardView.Palette.glyphAmber
            }
        }

        return Color(
            red: Double((value >> 16) & 0xff) / 255,
            green: Double((value >> 8) & 0xff) / 255,
            blue: Double(value & 0xff) / 255
        )
    }

    private var noResultsState: some View {
        VStack(spacing: 12) {
            Image(systemName: normalizedSearchText.isEmpty ? "line.3.horizontal.decrease" : "magnifyingglass")
                .font(.system(size: 25, weight: .semibold))
                .foregroundStyle(CasaGlowDashboardView.Palette.glyphAmber)

            Text(normalizedSearchText.isEmpty ? "Nothing in this group" : "No matching automations")
                .font(.headline.weight(.semibold))
                .foregroundStyle(.white)

            Text(
                normalizedSearchText.isEmpty
                    ? "Choose another status to see your automations."
                    : "Try another name or Home Assistant entity ID."
            )
            .font(.subheadline)
            .foregroundStyle(.white.opacity(0.58))
            .multilineTextAlignment(.center)

            if !normalizedSearchText.isEmpty {
                Button("Clear Search") {
                    searchText = ""
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.orange)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 32)
        .accessibilityElement(children: .contain)
    }

    private var loadingState: some View {
        centeredState(
            symbol: "bolt.badge.clock.fill",
            title: "Loading automations",
            message: "Getting the latest rules from Home Assistant",
            isLoading: true
        )
    }

    private var emptyState: some View {
        centeredState(
            symbol: "bolt.slash.fill",
            title: "No automations yet",
            message: "Build your first automation with CasaGlow.",
            buttonTitle: "Create Automation"
        ) {
            editorRoute = .create
        }
    }

    private func errorState(_ message: String) -> some View {
        centeredState(
            symbol: "wifi.exclamationmark",
            title: "Can’t load automations",
            message: message,
            buttonTitle: "Try Again"
        ) {
            Task { await model.retry() }
        }
    }

    private func centeredState(
        symbol: String,
        title: String,
        message: String,
        isLoading: Bool = false,
        buttonTitle: String? = nil,
        action: (() -> Void)? = nil
    ) -> some View {
        VStack(spacing: 16) {
            ZStack {
                Circle()
                    .fill(Color.black.opacity(0.18))

                if isLoading {
                    ProgressView()
                        .tint(.white)
                } else {
                    Image(systemName: symbol)
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(CasaGlowDashboardView.Palette.glyphAmber)
                }
            }
            .frame(width: 64, height: 64)

            VStack(spacing: 6) {
                Text(title)
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)

                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.58))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let buttonTitle, let action {
                Button(buttonTitle, action: action)
                    .font(.subheadline.weight(.semibold))
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
            }
        }
        .padding(24)
        .frame(maxWidth: 340)
        .accessibilityElement(children: .contain)
    }

    private func summaryText(
        for automation: CasaGlowAutomation,
        isUpdating: Bool
    ) -> String {
        if isUpdating {
            return automation.isEnabled ? "Turning on…" : "Turning off…"
        }
        if automation.isRunning { return "Running now" }

        let status: String
        switch automation.status {
        case .enabled: status = "On"
        case .disabled: status = "Off"
        case .unavailable: return "Unavailable"
        case .unknown: return "Status unknown"
        }

        guard let lastTriggered = automation.lastTriggered else {
            return "\(status) · Never run"
        }
        return "\(status) · \(relativeDescription(for: lastTriggered))"
    }

    private func relativeDescription(for date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return "Ran \(formatter.localizedString(for: date, relativeTo: Date()))"
    }

    private func accessibilityValue(
        for automation: CasaGlowAutomation,
        isUpdating: Bool
    ) -> String {
        if isUpdating { return automation.isEnabled ? "On, updating" : "Off, updating" }

        switch automation.status {
        case .enabled: return "On"
        case .disabled: return "Off"
        case .unavailable: return "Unavailable"
        case .unknown: return "Status unknown"
        }
    }

    private func toggleHint(
        for automation: CasaGlowAutomation,
        isUpdating: Bool
    ) -> String {
        if isUpdating { return "Home Assistant is updating this automation" }
        if !automation.canToggle { return "This automation can’t be changed right now" }
        return automation.isEnabled ? "Turns this automation off" : "Turns this automation on"
    }

    private func automation(for route: AutomationEditorRoute) -> CasaGlowAutomation? {
        switch route {
        case .create:
            return nil
        case .edit(let automationID):
            return model.automation(withID: automationID)
        }
    }
}
