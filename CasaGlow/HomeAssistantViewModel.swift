import Foundation
import SwiftUI   // needed because you use Color, etc.
import Combine

@MainActor
final class HomeAssistantViewModel: ObservableObject {
    // Core data
    @Published var configs: [LightConfig]
    @Published var statusMessage: String = "Not tested yet"
    @Published var lights: [String: LightUIState] = [:]
    @Published var activeEntityId: String

    @Published var isWorking = false
    @Published var isShowingDetail = false
    @Published var isShowingColorBrowser = false
    @Published var isColorButtonVisible = false
    @Published var colorSheetOffset: CGFloat = 0.0

    @Published var isDraggingBrightness = false
    @Published var dragStartBrightness: Int = 100
    @Published var visualBrightnessFraction: Double = 1.0
    @Published var brightnessOvershoot: CGFloat = 0.0

    @Published var showOverviewTileText: Bool = true
    @Published var hasAnimatedEntrance: Bool = false
    @Published var isOverviewVisible: Bool = false
    @Published var isEditingOverview: Bool = false

    @Published var draggingLightId: String? = nil

    // Adaptive Lighting
    @Published var adaptiveLightingEnabled: [String: Bool] = [:]
    @Published var adaptiveLightingGroupMembers: [String: [String]] = [:]

    // Animations
    @Published var tileCircleScale: [String: CGFloat] = [:]
    @Published var tileGlowOpacity: [String: Double] = [:]
    @Published var tileGlowScale: [String: CGFloat] = [:]

    // Layout
    @Published var lightOrder: [String] = []
    @Published var tileFrames: [String: CGRect] = [:]
    @Published var largeTiles = Set<String>()
    @Published var tileShowingResize: String? = nil

    // Throttle and tracking
    var lastSentBrightnessPct: Int? = nil
    var lastBrightnessSendTime: Date = .distantPast
    var lastLocalBrightnessChangeTime: Date = .distantPast
    var ignoreRemoteBrightnessUntil: Date = .distantPast

    var lastSentColor: Color? = nil
    var lastColorSendTime: Date = .distantPast

    var ignoreRemoteStateUntil: [String: Date] = [:]

    var lastSentColorTemp: Int? = nil
    var lastColorTempSendTime: Date = .distantPast

    let api: HomeAssistantAPI

    let testEntityId = "light.signe_gradient_floor_1"
    let mushroomEntityId = "light.mushroom"
    let donutEntityId = "light.donut_socket_1"

    private let wsClient = HAWebSocketClient()

    init(
        initialActiveEntityId: String,
        configs: [LightConfig],
        api: HomeAssistantAPI
    ) {
        self.activeEntityId = initialActiveEntityId
        self.configs = configs
        self.api = api

        self.lightOrder = configs.map { $0.id }
    }

    // MARK: - Intent methods

    func light(for id: String) -> LightUIState {
        lights[id] ?? LightUIState()
    }

    func setLight(_ state: LightUIState, for id: String) {
        lights[id] = state
    }

    // Here you gradually move the logic from the view:
    // - openDetail(for:)
    // - syncSliderToActiveLight()
    // - uiBrightnessFraction(for:)
    // - liveUpdateBrightness(_:)
    // - setBrightness(_:)
    // - turnOffFromSlider()
    // - fetchAdaptiveLightingStates()
    // - updateAdaptiveLighting(from:state:attributes:)

    // MARK: - UI intent helpers

    /// Open the detail sheet for a specific light
    func openDetail(for id: String) {
        activeEntityId = id
        isShowingDetail = true
        // When a detail is open, the overview is typically hidden
        isOverviewVisible = false
    }

    /// Close the detail sheet and reset transient interaction state
    func closeDetail() {
        isShowingDetail = false
        isDraggingBrightness = false
        brightnessOvershoot = 0
    }

    /// Show the overview grid and hide the detail sheet
    func showOverview() {
        isOverviewVisible = true
        isShowingDetail = false
    }

    /// Begin editing the overview layout (jiggle mode, resize affordances, etc.)
    func beginOverviewEditing() {
        isEditingOverview = true
        tileShowingResize = nil
    }

    /// End editing the overview layout and clear transient drag / resize state
    func endOverviewEditing() {
        isEditingOverview = false
        tileShowingResize = nil
        draggingLightId = nil
    }

    /// Mark which tile is currently showing its resize handle
    func setTileShowingResize(id: String?) {
        tileShowingResize = id
    }

    /// Toggle whether a given light uses the large tile layout
    func toggleLargeTile(id: String) {
        if largeTiles.contains(id) {
            largeTiles.remove(id)
        } else {
            largeTiles.insert(id)
        }
    }

    /// Update the cached frame for a tile; used by custom layouts / drag logic
    func updateTileFrame(id: String, frame: CGRect) {
        tileFrames[id] = frame
    }

    /// Set or clear the currently dragged light id
    func setDraggingLight(id: String?) {
        draggingLightId = id
    }
}
