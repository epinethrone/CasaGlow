import SwiftUI
import Combine

struct CasaGlowAutomation: Identifiable, Equatable {
    enum Status: String, Equatable {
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
    let lastTriggered: String?
    /// Home Assistant's original Material Design icon identifier (for
    /// example, `mdi:motion-sensor`), rendered directly via the bundled MDI
    /// font so the icon matches what's assigned in Home Assistant.
    let homeAssistantIcon: String?

    var isEnabled: Bool {
        status == .enabled
    }

    var canToggle: Bool {
        status == .enabled || status == .disabled
    }

    /// Home Assistant defaults automation entities to `mdi:robot` when no
    /// custom icon is assigned, so that's the fallback here too.
    var resolvedIconSlug: String {
        MDIIconRegistry.slug(from: homeAssistantIcon) ?? "robot"
    }
}

@MainActor
final class CasaGlowAutomationsModel: ObservableObject {
    @Published private(set) var automations: [CasaGlowAutomation] = []
    @Published private(set) var isLoading = false
    @Published private(set) var loadErrorMessage: String?
    @Published private(set) var pendingAutomationIDs: Set<String> = []
    @Published private(set) var actionErrors: [String: String] = [:]

    private let api: HomeAssistantAPI
    private var hasLoaded = false
    private var isFetching = false

    init(api: HomeAssistantAPI? = nil) {
        self.api = api ?? HomeAssistantAPI(
            baseURLString: CasaSecrets.haBaseURLString,
            token: CasaSecrets.haToken
        )
    }

    var enabledCount: Int {
        automations.reduce(into: 0) { count, automation in
            if automation.isEnabled { count += 1 }
        }
    }

    var unavailableCount: Int {
        automations.reduce(into: 0) { count, automation in
            if !automation.canToggle { count += 1 }
        }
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
                    domain: "homeassistant",
                    service: enabled ? "turn_on" : "turn_off"
                )
                finishToggle(for: automationID)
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

    private func fetchAutomations(showInitialProgress: Bool) async {
        // `.task`, pull-to-refresh, and Retry can briefly overlap during view
        // transitions. The active request remains authoritative; an overlapping
        // gesture ends quietly without disturbing the last successful list.
        guard !isFetching else { return }

        isFetching = true
        if showInitialProgress { isLoading = true }
        if automations.isEmpty { loadErrorMessage = nil }

        defer {
            isFetching = false
            isLoading = false
        }

        do {
            let allStates = try await api.fetchAllStates()
            try Task.checkCancellation()

            let currentByID = Dictionary(
                uniqueKeysWithValues: automations.map { ($0.id, $0) }
            )

            var fetched = allStates.compactMap(Self.parseAutomation)

            // A refresh may race Home Assistant's state propagation after an
            // optimistic toggle. Preserve the local status until that request ends.
            for index in fetched.indices where pendingAutomationIDs.contains(fetched[index].id) {
                if let current = currentByID[fetched[index].id] {
                    fetched[index].status = current.status
                }
            }

            automations = fetched.sorted {
                let nameOrder = $0.name.localizedStandardCompare($1.name)
                return nameOrder == .orderedSame ? $0.id < $1.id : nameOrder == .orderedAscending
            }
            hasLoaded = true
            loadErrorMessage = nil
        } catch is CancellationError {
            return
        } catch let urlError as URLError where urlError.code == .cancelled {
            // URLSession surfaces task cancellation as NSURLErrorCancelled
            // rather than Swift.CancellationError on some refresh paths.
            return
        } catch {
            // A failed background refresh must never replace or blemish a list
            // that already loaded successfully. The next pull is a natural retry.
            if automations.isEmpty {
                loadErrorMessage = Self.readableMessage(for: error)
            }
        }
    }

    private func finishToggle(for automationID: String) {
        pendingAutomationIDs.remove(automationID)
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

        return CasaGlowAutomation(
            id: entityID,
            name: name,
            status: .init(homeAssistantState: state["state"] as? String ?? "unknown"),
            lastTriggered: attributes["last_triggered"] as? String,
            homeAssistantIcon: homeAssistantIcon
        )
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

struct CasaGlowAutomationsView: View {
    @StateObject private var model = CasaGlowAutomationsModel()
    @State private var searchText: String
    @State private var isSearchActive: Bool
    @FocusState private var isSearchFocused: Bool

    /// `initialSearchText` lets `accessorySettingsSheet`'s Automations
    /// card "link" a related automation into this list pre-filtered to
    /// its name, rather than this app having its own automation editor
    /// to deep-link into.
    init(initialSearchText: String = "") {
        _searchText = State(initialValue: initialSearchText)
        _isSearchActive = State(initialValue: !initialSearchText.isEmpty)
    }

    var body: some View {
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
        .task {
            await model.loadIfNeeded()
        }
    }

    private var background: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.027, green: 0.055, blue: 0.10),
                    Color(red: 0.035, green: 0.095, blue: 0.17),
                    Color(red: 0.025, green: 0.12, blue: 0.19)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            RadialGradient(
                colors: [Color.cyan.opacity(0.13), .clear],
                center: .topTrailing,
                startRadius: 0,
                endRadius: 330
            )

            RadialGradient(
                colors: [Color.indigo.opacity(0.13), .clear],
                center: .bottomLeading,
                startRadius: 0,
                endRadius: 430
            )
        }
        .ignoresSafeArea()
    }

    private var automationsContent: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                header

                if filteredAutomations.isEmpty && !normalizedSearchText.isEmpty {
                    noSearchResultsState
                } else {
                    ForEach(filteredAutomations) { automation in
                        automationCard(automation)
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 14)
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
        .refreshable {
            await model.refresh()
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Automations")
                        .font(.system(size: 34, weight: .bold))
                        .foregroundStyle(.white)

                    Text("Home Assistant")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white.opacity(0.52))
                }

                Spacer()

                Button(action: toggleSearch) {
                    Image(systemName: isSearchActive ? "xmark" : "magnifyingglass")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.cyan.opacity(0.94))
                        .frame(width: 46, height: 46)
                        .contentShape(Circle())
                }
                .buttonStyle(.glass)
                .accessibilityLabel(isSearchActive ? "Close automation search" : "Search automations")
                .accessibilityHint(
                    isSearchActive
                        ? "Clears the current search and closes the search field"
                        : "Shows a search field for automation names and entity IDs"
                )
            }

            if isSearchActive {
                searchField
                    .transition(
                        .asymmetric(
                            insertion: .move(edge: .top).combined(with: .opacity),
                            removal: .opacity
                        )
                    )
            }

            HStack(spacing: 9) {
                Text("\(model.enabledCount) on")
                    .foregroundStyle(.white.opacity(0.88))

                Circle()
                    .fill(.white.opacity(0.28))
                    .frame(width: 3, height: 3)

                Text("\(model.automations.count) total")

                if model.unavailableCount > 0 {
                    Circle()
                        .fill(.white.opacity(0.28))
                        .frame(width: 3, height: 3)

                    Text("\(model.unavailableCount) unavailable")
                        .foregroundStyle(.orange.opacity(0.9))
                }

                Spacer()
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white.opacity(0.58))
            .padding(.horizontal, 14)
            .frame(height: 40)
            .glassEffect(
                .regular,
                in: RoundedRectangle(cornerRadius: 17, style: .continuous)
            )
            .accessibilityElement(children: .combine)
            .accessibilityLabel(
                "\(model.enabledCount) automations on, \(model.automations.count) total"
            )
        }
        .padding(.bottom, 6)
    }

    private var normalizedSearchText: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredAutomations: [CasaGlowAutomation] {
        let terms = normalizedSearchText
            .split(whereSeparator: { $0.isWhitespace })
            .map { $0.lowercased() }

        guard !terms.isEmpty else { return model.automations }

        return model.automations.filter { automation in
            let haystack = "\(automation.name) \(automation.id)".lowercased()
            return terms.allSatisfy { haystack.contains($0) }
        }
    }

    private var searchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white.opacity(0.48))
                .accessibilityHidden(true)

            TextField("Search names or entity IDs", text: $searchText)
                .font(.body.weight(.medium))
                .foregroundStyle(.white)
                .tint(.cyan)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($isSearchFocused)
                .accessibilityLabel("Search automations")

            if !searchText.isEmpty {
                Button {
                    searchText = ""
                    isSearchFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.48))
                        .frame(width: 30, height: 30)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear automation search")
            }
        }
        .padding(.horizontal, 15)
        .frame(height: 48)
        .background(Color.white.opacity(0.025), in: Capsule())
        .glassEffect(.regular.interactive(), in: Capsule())
        .accessibilityElement(children: .contain)
    }

    private var noSearchResultsState: some View {
        VStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 24, weight: .semibold))
                .foregroundStyle(.cyan.opacity(0.78))

            Text("No matching automations")
                .font(.headline.weight(.semibold))
                .foregroundStyle(.white)

            Text("Try a different name or Home Assistant entity ID.")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.56))
                .multilineTextAlignment(.center)

            Button("Clear Search") {
                searchText = ""
                isSearchFocused = true
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.cyan)
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24)
        .padding(.vertical, 30)
        .glassEffect(
            .regular,
            in: RoundedRectangle(cornerRadius: 24, style: .continuous)
        )
        .accessibilityElement(children: .contain)
    }

    private func toggleSearch() {
        if isSearchActive {
            isSearchFocused = false
            searchText = ""
            withAnimation(.easeOut(duration: 0.18)) {
                isSearchActive = false
            }
        } else {
            withAnimation(.snappy(duration: 0.26, extraBounce: 0.02)) {
                isSearchActive = true
            }

            Task { @MainActor in
                await Task.yield()
                isSearchFocused = true
            }
        }
    }

    private func automationCard(_ automation: CasaGlowAutomation) -> some View {
        let isUpdating = model.isUpdating(automation.id)
        let actionError = model.actionErrors[automation.id]
        let cardShape = RoundedRectangle(cornerRadius: 24, style: .continuous)

        return VStack(alignment: .leading, spacing: actionError == nil ? 0 : 10) {
            HStack(spacing: 14) {
                ZStack {
                    Circle()
                        .fill(
                            automation.isEnabled
                                ? Color.cyan.opacity(0.22)
                                : Color.white.opacity(0.08)
                        )

                    MDIIcon(iconSlug: automation.resolvedIconSlug, size: 18)
                        .foregroundStyle(
                            automation.isEnabled
                                ? Color.cyan.opacity(0.98)
                                : Color.white.opacity(0.52)
                        )
                }
                .frame(width: 48, height: 48)
                .accessibilityHidden(true)
                .accessibilityIdentifier(
                    automation.homeAssistantIcon ?? "casaglow:derived-automation-icon"
                )

                VStack(alignment: .leading, spacing: 4) {
                    Text(automation.name)
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)

                    Text(statusText(for: automation, isUpdating: isUpdating))
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(statusColor(for: automation))
                        .contentTransition(.opacity)
                }

                Spacer(minLength: 10)

                if isUpdating {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white.opacity(0.72))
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
                .tint(.cyan)
                .disabled(!automation.canToggle || isUpdating)
                .accessibilityLabel("\(automation.name) automation")
                .accessibilityValue(accessibilityValue(for: automation, isUpdating: isUpdating))
                .accessibilityHint(toggleHint(for: automation, isUpdating: isUpdating))
            }

            if let actionError {
                Label(actionError, systemImage: "exclamationmark.circle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange.opacity(0.94))
                    .accessibilityLabel("Error: \(actionError)")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 15)
        .background(Color.white.opacity(0.025), in: cardShape)
        .glassEffect(.regular, in: cardShape)
    }

    private var loadingState: some View {
        centeredState(
            symbol: "bolt.badge.clock.fill",
            title: "Loading automations",
            message: "Connecting to Home Assistant",
            isLoading: true
        )
    }

    private var emptyState: some View {
        centeredState(
            symbol: "bolt.slash.fill",
            title: "No automations yet",
            message: "Automations created in Home Assistant will appear here.",
            buttonTitle: "Check Again"
        ) {
            Task { await model.refresh() }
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
                    .fill(Color.cyan.opacity(0.12))

                if isLoading {
                    ProgressView()
                        .tint(.white)
                } else {
                    Image(systemName: symbol)
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(.cyan.opacity(0.92))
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
                    .foregroundStyle(.white)
                    .padding(.horizontal, 20)
                    .frame(height: 44)
                    .glassEffect(.regular, in: Capsule())
            }
        }
        .padding(24)
        .frame(maxWidth: 340)
        .glassEffect(
            .regular,
            in: RoundedRectangle(cornerRadius: 30, style: .continuous)
        )
        .padding(.horizontal, 24)
        .accessibilityElement(children: .contain)
    }

    private func statusText(
        for automation: CasaGlowAutomation,
        isUpdating: Bool
    ) -> String {
        if isUpdating { return "Updating…" }

        switch automation.status {
        case .enabled: return "On"
        case .disabled: return "Off"
        case .unavailable: return "Unavailable"
        case .unknown: return "Status unknown"
        }
    }

    private func statusColor(for automation: CasaGlowAutomation) -> Color {
        switch automation.status {
        case .enabled: return .cyan.opacity(0.86)
        case .disabled: return .white.opacity(0.5)
        case .unavailable, .unknown: return .orange.opacity(0.86)
        }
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
}
