import Foundation
import SwiftUI
import Combine

@MainActor
final class HomeAssistantViewModel: ObservableObject {
    // MARK: - Core Published State
    @Published var configs: [LightConfig]
    @Published var statusMessage: String = "Not tested yet"
    @Published var lights: [String: LightUIState] = [:]
    @Published var activeEntityId: String

    // MARK: - UI State
    @Published var isWorking = false
    @Published var isShowingDetail = false
    @Published var isShowingColorBrowser = false
    @Published var isColorButtonVisible = false
    @Published var colorSheetOffset: CGFloat = 0.0

    @Published var showOverviewTileText: Bool = true
    @Published var hasAnimatedEntrance: Bool = false
    @Published var isOverviewVisible: Bool = false
    @Published var isEditingOverview: Bool = false

    // MARK: - Drag & Drop / Layout
    @Published var draggingLightId: String? = nil
    @Published var lightOrder: [String] = []
    @Published var tileFrames: [String: CGRect] = [:]
    @Published var largeTiles = Set<String>()
    @Published var tileShowingResize: String? = nil

    // MARK: - Animation State
    @Published var tileCircleScale: [String: CGFloat] = [:]
    @Published var tileGlowOpacity: [String: Double] = [:]
    @Published var tileGlowScale: [String: CGFloat] = [:]

    // MARK: - Brightness Logic
    @Published var isDraggingBrightness = false
    @Published var dragStartBrightness: Int = 100
    @Published var visualBrightnessFraction: Double = 1.0
    @Published var brightnessOvershoot: CGFloat = 0.0

    // MARK: - Adaptive Lighting
    @Published var adaptiveLightingEnabled: [String: Bool] = [:]
    @Published var adaptiveLightingGroupMembers: [String: [String]] = [:]

    // MARK: - Throttling & Tracking
    var lastSentBrightnessPct: Int? = nil
    var lastBrightnessSendTime: Date = .distantPast
    var lastLocalBrightnessChangeTime: Date = .distantPast
    var ignoreRemoteBrightnessUntil: Date = .distantPast

    var lastSentColor: Color? = nil
    var lastColorSendTime: Date = .distantPast

    var ignoreRemoteStateUntil: [String: Date] = [:]

    var lastSentColorTemp: Int? = nil
    var lastColorTempSendTime: Date = .distantPast

    // MARK: - Dependencies
    let api: HomeAssistantAPI
    private let wsClient = HAWebSocketClient()

    // MARK: - Init
    init(
        initialActiveEntityId: String,
        configs: [LightConfig],
        api: HomeAssistantAPI
    ) {
        self.activeEntityId = initialActiveEntityId
        self.configs = configs
        self.api = api
        self.lightOrder = configs.map { $0.id }
        
        // Initialize placeholders to avoid nil crashes
        for cfg in configs {
            lights[cfg.id] = LightUIState()
        }
    }
    
    // MARK: - Connection
    func connect() async {
        // 1. Fetch initial HTTP data
        await fetchAdaptiveLightingStates()
        for cfg in configs {
            await fetchLightState(entityId: cfg.id)
        }
        
        // 2. Connect WebSocket
        await wsClient.connect(
            baseURLString: CasaSecrets.haBaseURLString,
            token: CasaSecrets.haToken,
            onStateChange: { [weak self] entityId, newState, newName, newBrightness, rgbTriple, attrs in
                Task { @MainActor [weak self] in
                    self?.handleSocketUpdate(
                        entityId: entityId,
                        newState: newState,
                        newName: newName,
                        newBrightness: newBrightness,
                        attrs: attrs
                    )
                }
            },
            onDisconnect: {}
        )
    }
    
    private func handleSocketUpdate(entityId: String, newState: String?, newName: String?, newBrightness: Int?, attrs: [String: Any]?) {
        // Handle Adaptive Lighting Switches
        if entityId.hasPrefix("switch.adaptive_lighting"), let state = newState {
            updateAdaptiveLighting(from: entityId, state: state, attributes: attrs)
            return
        }
        
        // Only process lights we care about
        guard configs.contains(where: { $0.id == entityId }) else { return }
        
        // Optimistic State Check
        let now = Date()
        let deadline = ignoreRemoteStateUntil[entityId] ?? .distantPast
        
        if now >= deadline {
            if let s = newState {
                lights[entityId]?.state = s
            }
        }
        
        if let n = newName {
            lights[entityId]?.name = n
        }
        
        // Brightness Sync
        if !isDraggingBrightness && Date() >= ignoreRemoteBrightnessUntil {
            if newState == "on", let pct = newBrightness {
                lights[entityId]?.brightnessPercent = pct
                
                // If this is the active light, sync the slider
                if activeEntityId == entityId {
                    syncSliderToActiveLight()
                }
            }
        }
    }

    // MARK: - Intents

    func light(for id: String) -> LightUIState {
        lights[id] ?? LightUIState()
    }

    func setLight(_ state: LightUIState, for id: String) {
        lights[id] = state
    }

    /// Toggle a light by id (optimistic UI with short ignore window)
    func toggleLight(_ id: String, usesWorkingFlag: Bool = false) async {
        let current = lights[id]?.state ?? "off"
        let newState = (current == "on") ? "off" : "on"
        let previous = lights[id]?.state

        if usesWorkingFlag { isWorking = true }
        
        // Optimistic update
        var s = lights[id] ?? LightUIState()
        s.state = newState
        // If turning on and brightness is 0/nil, assume 100% for UI snap
        if s.supportsBrightness, newState == "on", (s.brightnessPercent ?? 0) == 0 {
            s.brightnessPercent = 100
        }
        lights[id] = s
        ignoreRemoteStateUntil[id] = Date().addingTimeInterval(0.3)

        do {
            try await api.callLightService(
                entityId: id,
                domain: "light",
                service: newState == "on" ? "turn_on" : "turn_off"
            )
        } catch {
            // Revert on failure
            var s = lights[id] ?? LightUIState()
            s.state = previous
            lights[id] = s
            statusMessage = "Toggle failed: \(error.localizedDescription)"
        }
        if usesWorkingFlag { isWorking = false }
    }

    /// Set brightness for the active light (called on drag end)
    func setBrightness(_ pct: Int) async {
        let clamped = max(0, min(100, pct))
        if clamped == 0 {
            await turnOffFromSlider()
            return
        }
        var st = lights[activeEntityId] ?? LightUIState()
        st.brightnessPercent = clamped
        st.state = (clamped > 0) ? "on" : "off"
        lights[activeEntityId] = st
        
        visualBrightnessFraction = max(0.02, min(1.0, Double(clamped) / 100.0))
        
        let now = Date()
        lastLocalBrightnessChangeTime = now
        ignoreRemoteBrightnessUntil = now.addingTimeInterval(0.4)
        
        await sendBrightnessToHA(entityId: activeEntityId, percent: clamped)
    }
    
    /// Called when the slider is released (from the view task)
    func setBrightnessFromSlider() async {
        let finalPct = Int(visualBrightnessFraction * 100)
        await setBrightness(finalPct)
    }

    /// Turn off active light from slider reaching 0
    func turnOffFromSlider() async {
        var st = lights[activeEntityId] ?? LightUIState()
        st.state = "off"
        st.brightnessPercent = 0
        lights[activeEntityId] = st
        
        visualBrightnessFraction = 0.0
        
        let now = Date()
        lastLocalBrightnessChangeTime = now
        ignoreRemoteBrightnessUntil = now.addingTimeInterval(0.4)
        
        do {
            try await api.callLightService(
                entityId: activeEntityId,
                domain: "light",
                service: "turn_off"
            )
        } catch {
            statusMessage = "Turn off failed: \(error.localizedDescription)"
        }
    }
    
    /// Send brightness percent to HA for a specific entity
    func sendBrightnessToHA(entityId: String, percent: Int) async {
        let clamped = max(0, min(100, percent))
        if clamped == 0 { return }

        let now = Date()
        let minInterval: TimeInterval = 0.04
        
        // Throttling logic
        if now.timeIntervalSince(lastBrightnessSendTime) < minInterval { return }
        if let last = lastSentBrightnessPct, abs(last - clamped) < 1 { return }

        lastSentBrightnessPct = clamped
        lastBrightnessSendTime = now
        // Extend the ignore window so the slider doesn't jump back while HA processes
        ignoreRemoteBrightnessUntil = now.addingTimeInterval(0.4)

        do {
            try await api.callLightService(
                entityId: entityId,
                domain: "light",
                service: "turn_on",
                data: ["brightness_pct": clamped]
            )
        } catch {
            statusMessage = "Brightness failed: \(error.localizedDescription)"
        }
    }

    /// Fetch a single light state and map into LightUIState
    func fetchLightState(entityId: String) async {
        do {
            let json = try await api.fetchState(for: entityId)
            let state = json["state"] as? String ?? "unknown"
            let attrs = json["attributes"] as? [String: Any]
            let name = attrs?["friendly_name"] as? String

            var brightnessPct: Int? = nil
            if let b = attrs?["brightness"] as? Double {
                brightnessPct = Int((b / 255.0 * 100.0).rounded())
            } else if let bInt = attrs?["brightness"] as? Int {
                brightnessPct = Int((Double(bInt) / 255.0 * 100.0).rounded())
            }

            var supportsBrightness = false
            if attrs?["brightness"] != nil {
                supportsBrightness = true
            } else if let modesAny = attrs?["supported_color_modes"] as? [Any] {
                let modes = modesAny.compactMap { $0 as? String }
                let dimmable: Set<String> = ["brightness","hs","xy","color_temp","rgb","rgbw","rgbww"]
                supportsBrightness = modes.contains(where: { dimmable.contains($0) })
            }

            var newColor: Color? = nil
            if let rgb = attrs?["rgb_color"] as? [Any], rgb.count == 3 {
                func toDouble(_ any: Any) -> Double? {
                    if let d = any as? Double { return d }
                    if let i = any as? Int { return Double(i) }
                    return nil
                }
                if let r = toDouble(rgb[0]), let g = toDouble(rgb[1]), let b = toDouble(rgb[2]) {
                    newColor = Color(red: r/255.0, green: g/255.0, blue: b/255.0)
                }
            }

            var updated = lights[entityId] ?? LightUIState()
            updated.state = state
            updated.name = name ?? updated.name
            updated.brightnessPercent = brightnessPct
            updated.supportsBrightness = supportsBrightness
            if let c = newColor { updated.color = c }
            lights[entityId] = updated

            // If we just fetched the active light, sync the slider
            if entityId == activeEntityId, let pct = brightnessPct {
                visualBrightnessFraction = max(0.02, min(1.0, Double(pct)/100.0))
            }
        } catch {
            statusMessage = "Fetch failed: \(error.localizedDescription)"
        }
    }

    /// Fetch Adaptive Lighting groups and switch states, update maps
    func fetchAdaptiveLightingStates() async {
        do {
            let all = try await api.fetchAllStates()

            var groupMap: [String:[String]] = [:]
            for item in all {
                guard let entityId = item["entity_id"] as? String,
                      let attrs = item["attributes"] as? [String: Any] else { continue }
                
                // Check if this entity defines a group of lights
                if let membersAny = attrs["entity_id"] as? [Any] {
                    let members = membersAny.compactMap { $0 as? String }
                    if !members.isEmpty { groupMap[entityId] = members }
                }
            }
            adaptiveLightingGroupMembers = groupMap

            // Check AL switches
            for item in all {
                guard let entityId = item["entity_id"] as? String,
                      entityId.hasPrefix("switch.adaptive_lighting"),
                      let state = item["state"] as? String else { continue }
                let attrs = item["attributes"] as? [String: Any]
                updateAdaptiveLighting(from: entityId, state: state, attributes: attrs)
            }
        } catch {
            print("Failed to fetch Adaptive Lighting states:", error)
        }
    }

    func updateAdaptiveLighting(from switchId: String, state: String, attributes: [String: Any]?) {
        guard let attrs = attributes else { return }
        var rawIds: [String] = []
        
        // AL can list targets in various ways
        if let arr = attrs["lights"] as? [Any] { rawIds = arr.compactMap { $0 as? String } }
        else if let arr = attrs["entity_id"] as? [Any] { rawIds = arr.compactMap { $0 as? String } }
        else if let single = attrs["light"] as? String { rawIds = [single] }
        else if let single = attrs["entity_id"] as? String { rawIds = [single] }
        
        guard !rawIds.isEmpty else { return }
        
        let expanded = expandAdaptiveLightingTargets(from: rawIds)
        let isOn = (state == "on")
        for lightId in expanded { adaptiveLightingEnabled[lightId] = isOn }
    }
    
    private func expandAdaptiveLightingTargets(from rawIds: [String]) -> [String] {
        guard !rawIds.isEmpty else { return [] }
        var result: [String] = []
        var visited = Set<String>()
        
        func expand(_ id: String) {
            if visited.contains(id) { return }
            visited.insert(id)
            if let members = adaptiveLightingGroupMembers[id], !members.isEmpty {
                for m in members { expand(m) }
            } else {
                result.append(id)
            }
        }
        for id in rawIds { expand(id) }
        var seen = Set<String>()
        return result.filter { seen.insert($0).inserted }
    }

    // MARK: - UI Interactions

    func openDetail(for id: String) {
        activeEntityId = id
        isShowingDetail = true
        // FIX: Do NOT hide the overview. This keeps the grid visible in the background.
        // isOverviewVisible = false
        syncSliderToActiveLight()
    }

    func closeDetail() {
        isShowingDetail = false
        isDraggingBrightness = false
        brightnessOvershoot = 0
        // Since we didn't hide overview, we don't need to explicitly show it,
        // but ensuring it's true handles any edge cases.
        isOverviewVisible = true
    }

    func showOverview() {
        isOverviewVisible = true
        isShowingDetail = false
    }

    func beginOverviewEditing() {
        isEditingOverview = true
        tileShowingResize = nil
    }

    func endOverviewEditing() {
        isEditingOverview = false
        tileShowingResize = nil
        draggingLightId = nil
    }

    func setTileShowingResize(id: String?) {
        tileShowingResize = id
    }

    func toggleLargeTile(id: String) {
        if largeTiles.contains(id) {
            largeTiles.remove(id)
        } else {
            largeTiles.insert(id)
        }
    }

    func updateTileFrame(id: String, frame: CGRect) {
        tileFrames[id] = frame
    }

    func setDraggingLight(id: String?) {
        draggingLightId = id
    }

    /// Returns current brightness (0...1) for UI slider sync
    func uiBrightnessFraction(for id: String) -> Double {
        let pct = lights[id]?.brightnessPercent ?? 0
        return Double(pct) / 100.0
    }

    /// Called when opening detail — syncs slider to actual light value
    func syncSliderToActiveLight() {
        visualBrightnessFraction = uiBrightnessFraction(for: activeEntityId)
    }

    /// Live brightness while dragging (no immediate HA call)
    func liveUpdateBrightness(_ dragValue: DragGesture.Value) {
        isDraggingBrightness = true

        let dragDelta = -dragValue.translation.height / 300  // slider sensitivity

        // manually clamp between 0 and 1
        let rawValue = visualBrightnessFraction + dragDelta
        let newValue = min(max(rawValue, 0.0), 1.0)

        visualBrightnessFraction = newValue
    }
}
