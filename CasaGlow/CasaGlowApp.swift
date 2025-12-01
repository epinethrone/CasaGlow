import SwiftUI
import Combine
import UIKit
import UniformTypeIdentifiers

@main
struct CasaGlowApp: App {
    var body: some Scene {
        WindowGroup {
            HomeAssistantTestView()   // root view of the app
        }
    }
}

struct HomeAssistantTestView: View {
    @StateObject private var vm: HomeAssistantViewModel
    @Namespace private var gridNamespace

    init() {
        let api = HomeAssistantAPI(
            baseURLString: CasaSecrets.haBaseURLString,
            token: CasaSecrets.haToken
        )

        let lightConfigs: [LightConfig] = [
            LightConfig(
                id: "light.signe_gradient_floor_1",
                fallbackName: "Corner Floor Lamp",
                usesWorkingFlag: true
            ),
            LightConfig(
                id: "light.mushroom",
                fallbackName: "Mushroom",
                usesWorkingFlag: false
            ),
            LightConfig(
                id: "light.donut_socket_1",
                fallbackName: "Donut Light",
                usesWorkingFlag: false
            )
        ]

        _vm = StateObject(
            wrappedValue: HomeAssistantViewModel(
                initialActiveEntityId: "light.signe_gradient_floor_1",
                configs: lightConfigs,
                api: api
            )
        )
    }

   
    private let wsClient = HAWebSocketClient()
    private let haBaseURLString = CasaSecrets.haBaseURLString
    private let haToken = CasaSecrets.haToken
    private let testEntityId = "light.signe_gradient_floor_1"
    private let mushroomEntityId = "light.mushroom"
    private let donutEntityId = "light.donut_socket_1"
    private func config(for id: String) -> LightConfig? {
        vm.configs.first(where: { $0.id == id })
    }

    private func impact(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        #if canImport(UIKit)
        let generator = UIImpactFeedbackGenerator(style: style)
        generator.prepare()
        generator.impactOccurred()
        #endif
    }

    private func notify(_ type: UINotificationFeedbackGenerator.FeedbackType) {
        #if canImport(UIKit)
        let generator = UINotificationFeedbackGenerator()
        generator.prepare()
        generator.notificationOccurred(type)
        #endif
    }

    private func lightBinding(for entityId: String) -> Binding<LightUIState> {
        Binding(
            get: {
                vm.lights[entityId] ?? LightUIState()
            },
            set: { newValue in
                vm.lights[entityId] = newValue
            }
        )
    }

    // Precomputed background gradient colors to help the type-checker
    private let backgroundGradientColors: [Color] = [
        Color(red: 0.04, green: 0.06, blue: 0.16),
        Color(red: 0.10, green: 0.32, blue: 0.62)
    ]

    var body: some View {
        ZStack {
            // Background
            let bgColors = backgroundGradientColors
            LinearGradient(colors: bgColors, startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()

            // --- THE GRID ---
            VStack(spacing: 16) {
                // Header
                VStack(spacing: 8) {
                    Text("CasaGlow")
                        .font(.largeTitle)
                        .bold()
                        .foregroundColor(.white)

                    Text("Home Assistant Test")
                        .font(.title2)
                        .foregroundColor(.white.opacity(0.7))

                    Text("Status: \(vm.statusMessage)")
                        .font(.body)
                        .foregroundColor(.white)
                        .padding(.top, 8)
                }

                ScrollView {
                    GeometryReader { geo in
                        HomeGridLayout(spacing: 16) {
                            ForEach(vm.lightOrder, id: \.self) { id in
                                if let cfg = config(for: id) {
                                    lightTile(for: cfg)
                                        .background(
                                            GeometryReader { tileGeo in
                                                Color.clear
                                                    .onAppear {
                                                        vm.tileFrames[id] = tileGeo.frame(in: .global)
                                                    }
                                                    .onChange(of: tileGeo.frame(in: .global)) { _, newFrame in
                                                        vm.tileFrames[id] = newFrame
                                                    }
                                            }
                                        )
                                        .id(id)
                                }
                            }
                        }
                        .frame(width: geo.size.width)
                    }
                    .frame(maxWidth: .infinity)
                    .coordinateSpace(name: "tileArea")
                    .animation(
                        .interactiveSpring(response: 0.32, dampingFraction: 0.82),
                        value: vm.lightOrder
                    )
                    .animation(
                        .spring(response: 0.4, dampingFraction: 0.8),
                        value: vm.largeTiles
                    )
                }
            }
            .padding()
            .opacity(vm.isOverviewVisible ? 1 : 0)
            .offset(y: vm.isOverviewVisible ? 0 : 12)

            // --- THE EXPANDED OVERLAY ---
            detailSheet
        }
        .contentShape(Rectangle())
        .onTapGesture {
            // Tapping the background exits edit mode if active
            guard vm.isEditingOverview else { return }
            impact(.light)
            withAnimation(.easeOut(duration: 0.18)) {
                vm.isEditingOverview = false
            }
        }
        // Global nav overlay, independent of tiles / detail morph
        .overlay(alignment: .topTrailing) {
            glassNavMenu
                .padding(.trailing, 20)
                .padding(.top, 14)
                .zIndex(3)
        }
        // Animation config for the morph between grid and expanded card
        .animation(
            .spring(response: 0.45, dampingFraction: 0.75, blendDuration: 0),
            value: vm.isShowingDetail
        )
        .animation(
            .spring(response: 0.5, dampingFraction: 0.8),
            value: vm.activeEntityId
        )
        .onAppear {
            if !vm.hasAnimatedEntrance {
                vm.hasAnimatedEntrance = true
                vm.isOverviewVisible = false
                withAnimation(.spring(response: 0.5, dampingFraction: 0.85)) {
                    vm.isOverviewVisible = true
                }
            } else {
                vm.isOverviewVisible = true
            }

            // Preseed light state and animation dictionaries
            for cfg in vm.configs {
                if vm.lights[cfg.id] == nil {
                    vm.lights[cfg.id] = LightUIState()
                }
                if vm.tileCircleScale[cfg.id] == nil {
                    vm.tileCircleScale[cfg.id] = 1.0
                }
                if vm.tileGlowOpacity[cfg.id] == nil {
                    vm.tileGlowOpacity[cfg.id] = 0.0
                }
                if vm.tileGlowScale[cfg.id] == nil {
                    vm.tileGlowScale[cfg.id] = 1.0
                }
            }
            if vm.lightOrder.isEmpty {
                vm.lightOrder = vm.configs.map { $0.id }
            }
        }
        .task {
            await testHAConnection()
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await fetchTestLightState() }
                group.addTask { await fetchMushroomState() }
                group.addTask { await fetchDonutState() }
                group.addTask { await fetchAdaptiveLightingStates() }
            }

            wsClient.connect(
                baseURLString: haBaseURLString,
                token: haToken
            ) { entityId, newState, newName, newBrightness, rgbTriple, attrs in

                Task { @MainActor in
                    // First handle Adaptive Lighting switches: update mapping and bail out.
                    if entityId.hasPrefix("switch.adaptive_lighting") {
                        await updateAdaptiveLighting(from: entityId, state: newState, attributes: attrs)
                        return
                    }

                    // Only handle entities we actually model as lights right now.
                    guard entityId == testEntityId
                            || entityId == mushroomEntityId
                            || entityId == donutEntityId else {
                        // Ignore media_players, sensors, etc. for now.
                        return
                    }

                    let light = lightBinding(for: entityId)

                    // Core state + friendly name from HA
                    let now = Date()
                    let deadline = vm.ignoreRemoteStateUntil[entityId] ?? .distantPast
                    if now >= deadline {
                        // Only let HA override our state if we are outside the optimistic window
                        light.wrappedValue.state = newState
                    }

                    if let n = newName {
                        light.wrappedValue.name = n
                    }

                    // When HA reports a change and we're not in the optimistic window,
                    // only adopt brightness values for "on" states. For "off", we keep
                    // the last brightness so a quick toggle back on feels instant.
                    if !vm.isDraggingBrightness && Date() >= vm.ignoreRemoteBrightnessUntil {
                        if newState == "on", let pct = newBrightness {
                            light.wrappedValue.brightnessPercent = pct
                        }

                        // If this is the light currently shown in the detail view,
                        // keep the vertical slider in sync with HA.
                        if vm.activeEntityId == entityId {
                            syncSliderToActiveLight()
                        }
                    }

                    // Later: rgbTriple can be used here to set light.wrappedValue.color
                    // for any number of lights without extra branches.
                }
            }
        }
    }

    // --- HELPER FUNCTIONS USED BY THE LIGHTCARD-BASED LAYOUT ---
    func handleTileTap(cfg: LightConfig) {
        // In edit mode, taps should not open detail or toggle.
        if vm.isEditingOverview { return }

        let lightState = vm.lights[cfg.id] ?? LightUIState()

        if lightState.supportsBrightness {
            // Dimmable entities: use the existing openDetail helper so
            // slider state, color button, and impact all stay consistent.
            openDetail(for: cfg.id)
        } else {
            // Non-dimmable entities: tap tile = toggle on/off.
            Task {
                await toggleLight(
                    entityId: cfg.id,
                    light: lightBinding(for: cfg.id),
                    usesWorkingFlag: cfg.usesWorkingFlag
                )
            }
        }
    }

    func closeDetail() {
        impact(.light)
        vm.isColorButtonVisible = false
        withAnimation(.easeInOut(duration: 0.26)) {
            vm.isShowingDetail = false
        }
    }

    func handleBrightnessDrag(_ value: DragGesture.Value) {
        // Mirror the logic that previously lived inside the detailSheet DragGesture
        let currentLight = vm.lights[vm.activeEntityId] ?? LightUIState()
        let isLightOnState: Bool = (currentLight.state == "on")

        // Brightness used only for initializing drags (based on HA/state)
        let effectiveBrightnessForDrag: Int = {
            if !isLightOnState {
                return 0
            }
            return currentLight.brightnessPercent ?? 100
        }()

        if !vm.isDraggingBrightness {
            vm.isDraggingBrightness = true
            vm.dragStartBrightness = effectiveBrightnessForDrag
        }

        // Drag up to increase, down to decrease
        let delta = -Double(value.translation.height) / 3.0
        let rawPct = Double(vm.dragStartBrightness) + delta

        // Compute a small, directional overshoot fraction for visual stretch
        var overshoot: CGFloat = 0.0
        let overshootLimit: CGFloat = 0.02
        let deadZone: Double = 3.0  // require a little extra push past the limit

        if rawPct < -deadZone {
            let amount = rawPct // negative
            // Map up to about -15% beyond 0% into a small negative stretch
            overshoot = max(-overshootLimit, CGFloat(amount / 250.0))
        } else if rawPct > 100 + deadZone {
            let amount = rawPct - 100
            // Map up to about +15% beyond 100% into a small positive stretch
            overshoot = min(overshootLimit, CGFloat(amount / 250.0))
        } else {
            overshoot = 0.0
        }
        vm.brightnessOvershoot = overshoot

        // Clamp brightness for logic / HA
        let clampedDouble = min(100, max(0, rawPct))
        let newPctInt = Int(clampedDouble.rounded())

        let previousPct: Int
        if let state = vm.lights[vm.activeEntityId] {
            previousPct = state.brightnessPercent ?? vm.dragStartBrightness
        } else {
            previousPct = vm.dragStartBrightness
        }

        if vm.lights[vm.activeEntityId] == nil {
            vm.lights[vm.activeEntityId] = LightUIState()
        }
        vm.lights[vm.activeEntityId]?.brightnessPercent = newPctInt

        // Fill goes empty when we are at 0
        vm.visualBrightnessFraction = newPctInt <= 0 ? 0.0 : clampedDouble / 100.0

        // Haptic when crossing down to 0%
        if newPctInt == 0 && previousPct > 0 {
            impact(.rigid)
        }

        vm.lastLocalBrightnessChangeTime = Date()

        // Only send live brightness updates when the light is actually on
        if newPctInt > 0 {
            liveUpdateBrightness(newPctInt)
        }
    }

    func handleBrightnessDragEnd(_ value: DragGesture.Value) {
        vm.isDraggingBrightness = false

        // Let the pill snap back from any overshoot
        withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) {
            vm.brightnessOvershoot = 0.0
        }

        let finalPct: Int
        if let state = vm.lights[vm.activeEntityId], let pct = state.brightnessPercent {
            finalPct = pct
        } else {
            // Fallback: whatever we started from
            let currentLight = vm.lights[vm.activeEntityId] ?? LightUIState()
            let isLightOnState: Bool = (currentLight.state == "on")
            if !isLightOnState {
                finalPct = 0
            } else {
                finalPct = currentLight.brightnessPercent ?? 100
            }
        }

        Task {
            if finalPct <= 0 {
                await turnOffFromSlider()
            } else {
                await setBrightness(finalPct)
            }
        }
    }

    private var activeLightColorBinding: Binding<Color> {
        Binding(
            get: {
                vm.lights[vm.activeEntityId]?.color ?? Color(red: 1.0, green: 0.78, blue: 0.0)
            },
            set: { newColor in
                var state = vm.lights[vm.activeEntityId] ?? LightUIState()
                state.color = newColor
                vm.lights[vm.activeEntityId] = state
            }
        )
    }
    
    private var activeTempFractionBinding: Binding<Double> {
        Binding(
            get: {
                vm.lights[vm.activeEntityId]?.tempFraction ?? 0.5
            },
            set: { newValue in
                var state = vm.lights[vm.activeEntityId] ?? LightUIState()
                state.tempFraction = newValue
                vm.lights[vm.activeEntityId] = state
            }
        )
    }

    private func isAdaptiveLightingOn(for entityId: String) -> Bool {
        vm.adaptiveLightingEnabled[entityId] ?? false
    }

    private func tileBackgroundId(for entityId: String) -> String {
        "tileBackground_\(entityId)"
    }

    private func iconId(for entityId: String) -> String {
        "lightIcon_\(entityId)"
    }

    private func cardGeometryId(for entityId: String) -> String {
        "lightCard_\(entityId)"
    }

    private var activeTileBackgroundId: String {
        tileBackgroundId(for: vm.activeEntityId)
    }

    private var activeIconId: String {
        iconId(for: vm.activeEntityId)
    }

    private func tileFillColor(for entityId: String, isOn: Bool) -> Color {
        // When this entity is active in the detail view, make its tile background
        // fully transparent so it does not show up as a blurred/ghost pill behind
        // the vertical brightness slider.
        if vm.isShowingDetail && vm.activeEntityId == entityId {
            return Color.clear
        } else {
            return isOn ? Color.white : Color.black.opacity(0.28)
        }
    }

    // Updated lightSubtitle function as per instructions
    private func lightSubtitle(for light: LightUIState) -> String {
        guard let state = light.state else { return "Loading…" }

        if state == "on" {
            // Only show % if this entity is dimmable
            if light.supportsBrightness, let pct = light.brightnessPercent {
                return "\(pct)%"
            }
            return "On"
        } else {
            return "Off"
        }
    }

    private func circleScale(for entityId: String) -> CGFloat {
        vm.tileCircleScale[entityId] ?? 1.0
    }

    private func glowOpacity(for entityId: String) -> Double {
        vm.tileGlowOpacity[entityId] ?? 0.0
    }

    private func glowScale(for entityId: String) -> CGFloat {
        vm.tileGlowScale[entityId] ?? 1.0
    }


    private func lightTile(for config: LightConfig, isGhost: Bool = false) -> some View {
        let light = lightBinding(for: config.id)
        let isOn = (light.wrappedValue.state == "on")

        let isLarge = vm.largeTiles.contains(config.id)
        let isShowingResize = (vm.tileShowingResize == config.id)
        let baseHeight: CGFloat = 70      // height of a normal tile
        let rowGap: CGFloat = 16          // vertical gap between rows
        let largeHeight: CGFloat = baseHeight * 2 + rowGap  // two tiles + gap

        // Use a constant-height placeholder so layout stays stable
        let effectiveHeight: CGFloat = isLarge ? largeHeight : baseHeight

        return Group {
            ZStack {
                HStack(spacing: 12) {
                    // Icon circle (tap here toggles the light)
                    ZStack {
                        // Animated glow layer
                        Circle()
                            .fill(Color(red: 1.0, green: 0.9, blue: 0.4))
                            .scaleEffect(glowScale(for: config.id))
                            .opacity(glowOpacity(for: config.id))
                            .blur(radius: 8)

                        // Base circle with pop animation
                        Circle()
                            .fill(
                                isOn
                                ? Color(red: 1.0, green: 0.78, blue: 0.0)
                                : Color.black.opacity(0.20)
                            )
                            .scaleEffect(circleScale(for: config.id))

                        Image(systemName: "lightbulb.fill")
                            .font(.system(size: 20, weight: .medium))
                            .foregroundColor(
                                isOn ? Color.white : Color(red: 1.0, green: 0.84, blue: 0.2)
                            )
                    }
                    .frame(width: 34, height: 34)
                    .matchedGeometryEffect(
                        id: iconId(for: config.id),
                        in: gridNamespace,
                        // Ghost must never be a source
                        isSource: !vm.isShowingDetail && !isGhost
                    )
                    .contentShape(Circle())
                    .onTapGesture {
                        guard !vm.isEditingOverview else { return }
                        Task {
                            await toggleLight(entityId: config.id, light: light, usesWorkingFlag: config.usesWorkingFlag)
                        }
                    }

                    // Text stack (tap anywhere else on the tile opens detail)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(light.wrappedValue.name ?? config.fallbackName)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(isOn ? .black : .white)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        Text(lightSubtitle(for: light.wrappedValue))
                            .font(.subheadline)
                            .foregroundColor(
                                isOn
                                ? Color.gray.opacity(0.8)
                                : Color.white.opacity(0.7)
                            )
                    }
                    .opacity(
                        vm.activeEntityId == config.id
                        ? (vm.showOverviewTileText ? 1 : 0)
                        : 1
                    )

                    Spacer()
                }
                .opacity(1.0)
                .animation(nil, value: vm.draggingLightId)
                .contentShape(Rectangle())
                .onTapGesture {
                    // In edit mode, taps on the tile toggle the resize button for this tile
                    if vm.isEditingOverview {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            if vm.tileShowingResize == config.id {
                                vm.tileShowingResize = nil
                            } else {
                                vm.tileShowingResize = config.id
                            }
                        }
                        return
                    }

                    let supports = vm.lights[config.id]?.supportsBrightness ?? true

                    if supports {
                        // Dimmable entities: tap tile = open detail
                        openDetail(for: config.id)
                    } else {
                        // Non-dimmable entities: tap tile = toggle on/off
                        Task {
                            await toggleLight(entityId: config.id,
                                              light: light,
                                              usesWorkingFlag: config.usesWorkingFlag)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 14)
                .frame(maxWidth: .infinity)
                .frame(height: effectiveHeight)
                .animation(nil, value: vm.draggingLightId)
                .allowsHitTesting(!vm.isShowingDetail)
                .background(
                    RoundedRectangle(cornerRadius: 26, style: .continuous)
                        .fill(tileFillColor(for: config.id, isOn: isOn))
                        .opacity(1.0)
                        .animation(nil, value: vm.draggingLightId)
                )
                .overlay(alignment: .topTrailing) {
                    if vm.isEditingOverview && isShowingResize && !isGhost {
                        Button {
                            impact(.light)
                            if vm.largeTiles.contains(config.id) {
                                vm.largeTiles.remove(config.id)
                            } else {
                                vm.largeTiles.insert(config.id)
                            }
                        } label: {
                            Image(systemName: vm.largeTiles.contains(config.id)
                                  ? "arrow.down.right.and.arrow.up.left"   // shrink
                                  : "arrow.up.left.and.arrow.down.right")  // grow
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(.white)
                                .padding(8)
                                .background(
                                    Color.black.opacity(0.55)
                                )
                                .clipShape(Circle())
                                .shadow(color: Color.black.opacity(0.35), radius: 4, x: 0, y: 1)
                        }
                        .buttonStyle(.plain)
                        .padding(8)
                    }
                }
                .compositingGroup()
                .clipShape(
                    RoundedRectangle(cornerRadius: 26, style: .continuous)
                )
                .contentShape(
                    .dragPreview,
                    RoundedRectangle(cornerRadius: 26, style: .continuous)
                )
            }
            .matchedGeometryEffect(
                id: cardGeometryId(for: config.id),
                in: gridNamespace,
                isSource: !vm.isShowingDetail && !isGhost
            )
            // Apply per-tile jiggle while in edit mode
            .modifier(JiggleModifier(isEnabled: vm.isEditingOverview))
            // Only scale the dragging item if it is NOT the ghost (so the hole stays regular size for layout)
            .scaleEffect(1.0)
            // Tell the layout how many "rows" this tile should span
            .gridRowSpan(isLarge ? 2 : 1)
            .onDrag {
                guard vm.isEditingOverview else {
                    return NSItemProvider()
                }
                vm.draggingLightId = config.id
                return NSItemProvider(object: config.id as NSString)
            }
            .onDrop(
                of: [UTType.text],
                delegate: LightDropDelegate(
                    itemId: config.id,
                    currentDraggingId: Binding(
                        get: { vm.draggingLightId },
                        set: { vm.draggingLightId = $0 }
                    ),
                    lightOrder: Binding(
                        get: { vm.lightOrder },
                        set: { vm.lightOrder = $0 }
                    ),
                    isEditingOverview: Binding(
                        get: { vm.isEditingOverview },
                        set: { vm.isEditingOverview = $0 }
                    )
                )
            )
        }
    }

    @ViewBuilder
    private var glassNavMenu: some View {
        let iconColor = Color.white.opacity(0.82)

        HStack(spacing: 14) {
            // Plus button (reserved for future add-light flow)
            Image(systemName: "plus")
                .contentShape(Rectangle())
                .onTapGesture {
                    impact(.light)
                    // TODO: add-light behavior later
                }

            // Three-dots button: toggles jiggle/edit mode
            HStack(spacing: 4) {
                Circle().frame(width: 4, height: 4)
                Circle().frame(width: 4, height: 4)
                Circle().frame(width: 4, height: 4)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                impact(.light)
                withAnimation(.easeInOut(duration: 0.16)) {
                    vm.isEditingOverview.toggle()
                }
            }
        }
        .foregroundStyle(iconColor)
        .font(.system(size: 15, weight: .semibold))
        .padding(.horizontal, 18)
        .padding(.vertical, 9)
        .glassEffect(.regular.interactive())
        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .opacity(vm.isShowingDetail ? 0 : 1)
        .allowsHitTesting(!vm.isShowingDetail)
        .animation(.easeOut(duration: 0.16), value: vm.isShowingDetail)
    }

    // Full-screen overlay that shows the active light's detail / brightness controls.
    @ViewBuilder
    private var detailSheet: some View {
        if vm.isShowingDetail {
            ZStack {
                // Backdrop – tap to close the detail panel or the color browser
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .ignoresSafeArea()
                    .onTapGesture {
                        if vm.isShowingColorBrowser {
                            impact(.light)
                            withAnimation(.spring(response: 0.60, dampingFraction: 0.9)) {
                                vm.isShowingColorBrowser = false
                                vm.colorSheetOffset = 0
                            }
                        } else {
                            impact(.light)
                            vm.isColorButtonVisible = false
                            withAnimation(.easeInOut(duration: 0.26)) {
                                vm.isShowingDetail = false
                            }
                        }
                    }

                let currentLight = vm.lights[vm.activeEntityId] ?? LightUIState()
                let isLightOnState: Bool = (currentLight.state == "on")

                // Brightness used only for initializing drags (based on HA/state)
                let effectiveBrightnessForDrag: Int = {
                    if !isLightOnState {
                        return 0
                    }
                    return currentLight.brightnessPercent ?? 100
                }()

                // Slider-driven brightness for UI (label + fill) – fully optimistic
                let sliderFraction = max(0.0, min(1.0, vm.visualBrightnessFraction))
                let uiBrightnessPercent = Int((sliderFraction * 100.0).rounded())
                let isOnNow: Bool = uiBrightnessPercent > 0

                let computedFillFraction: Double = {
                    // Drive the visual fill directly from the local slider fraction,
                    // so dragging up from 0% immediately shows the fill rising.
                    if sliderFraction <= 0.0 { return 0.0 }
                    return max(0.02, sliderFraction)
                }()

                let verticalGap: CGFloat = 32

                VStack(spacing: 0) {
                    // Brightness pill: hero surface (matches the grid tile)
                    ZStack(alignment: .bottom) {
                        RoundedRectangle(cornerRadius: 32, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [
                                        Color.black.opacity(0.65),
                                        Color.black.opacity(0.45)
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            .overlay(
                                GeometryReader { geo in
                                    ZStack(alignment: .bottom) {
                                        Color.clear
                                        currentLight.color
                                            .frame(height: geo.size.height * computedFillFraction)
                                    }
                                    .animation(.spring(response: 0.22, dampingFraction: 0.85), value: computedFillFraction)
                                    .clipShape(RoundedRectangle(cornerRadius: 32, style: .continuous))
                                }
                            )
                            .scaleEffect(
                                y: 1.0 + abs(vm.brightnessOvershoot),
                                anchor: vm.brightnessOvershoot >= 0 ? .bottom : .top
                            )

                        ZStack {
                            Circle()
                                .fill(Color(red: 1.0, green: 0.78, blue: 0.0))
                                .opacity(0)

                            Image(systemName: "lightbulb.fill")
                                .font(.system(size: 32, weight: .medium))
                                .foregroundColor(Color.white.opacity(isOnNow ? 1.0 : 0.35))
                                .animation(.easeOut(duration: 0.20), value: isOnNow)
                        }
                        .frame(width: 52, height: 52)
                        .matchedGeometryEffect(
                            id: activeIconId,
                            in: gridNamespace,
                            isSource: vm.isShowingDetail
                        )
                        .padding(.bottom, 24)
                    }
                    .matchedGeometryEffect(
                        id: cardGeometryId(for: vm.activeEntityId),
                        in: gridNamespace,
                        isSource: vm.isShowingDetail
                    )
                    .frame(width: 120, height: 340)
                    .shadow(color: Color.black.opacity(0.35), radius: 22, x: 0, y: 10)
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                if !vm.isDraggingBrightness {
                                    vm.isDraggingBrightness = true
                                    vm.dragStartBrightness = effectiveBrightnessForDrag
                                }

                                // Drag up to increase, down to decrease
                                let delta = -Double(value.translation.height) / 3.0
                                let rawPct = Double(vm.dragStartBrightness) + delta

                                // Compute a small, directional overshoot fraction for visual stretch
                                var overshoot: CGFloat = 0.0
                                let overshootLimit: CGFloat = 0.02
                                let deadZone: Double = 3.0  // require a little extra push past the limit

                                if rawPct < -deadZone {
                                    let amount = rawPct // negative
                                    // Map up to about -15% beyond 0% into a small negative stretch
                                    overshoot = max(-overshootLimit, CGFloat(amount / 250.0))
                                } else if rawPct > 100 + deadZone {
                                    let amount = rawPct - 100
                                    // Map up to about +15% beyond 100% into a small positive stretch
                                    overshoot = min(overshootLimit, CGFloat(amount / 250.0))
                                } else {
                                    overshoot = 0.0
                                }
                                vm.brightnessOvershoot = overshoot

                                // Clamp brightness for logic / HA
                                let clampedDouble = min(100, max(0, rawPct))
                                let newPctInt = Int(clampedDouble.rounded())

                                let previousPct: Int
                                if let state = vm.lights[vm.activeEntityId] {
                                    previousPct = state.brightnessPercent ?? vm.dragStartBrightness
                                } else {
                                    previousPct = vm.dragStartBrightness
                                }

                                if vm.lights[vm.activeEntityId] == nil {
                                    vm.lights[vm.activeEntityId] = LightUIState()
                                }
                                vm.lights[vm.activeEntityId]?.brightnessPercent = newPctInt

                                // Fill goes empty when we are at 0
                                vm.visualBrightnessFraction = newPctInt <= 0 ? 0.0 : clampedDouble / 100.0

                                // Haptic when crossing down to 0%
                                if newPctInt == 0 && previousPct > 0 {
                                    impact(.rigid)
                                }

                                vm.lastLocalBrightnessChangeTime = Date()

                                // Only send live brightness updates when the light is actually on
                                if newPctInt > 0 {
                                    liveUpdateBrightness(newPctInt)
                                }
                            }
                            .onEnded { _ in
                                vm.isDraggingBrightness = false

                                // Let the pill snap back from any overshoot
                                withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) {
                                    vm.brightnessOvershoot = 0.0
                                }

                                let finalPct: Int
                                if let state = vm.lights[vm.activeEntityId],
                                   let pct = state.brightnessPercent {
                                    finalPct = pct
                                } else {
                                    finalPct = effectiveBrightnessForDrag
                                }

                                Task {
                                    if finalPct <= 0 {
                                        await turnOffFromSlider()
                                    } else {
                                        await setBrightness(finalPct)
                                    }
                                }
                            }
                    )

                    Spacer().frame(height: verticalGap)

                    // Small color circle button under the brightness slider
                    HStack(spacing: 24) {
                        ZStack {
                            // Outer RGB ring
                            Circle()
                                .strokeBorder(
                                    AngularGradient(
                                        gradient: Gradient(colors: [
                                            .red,
                                            .yellow,
                                            .green,
                                            .cyan,
                                            .blue,
                                            Color(red: 1, green: 0, blue: 1),
                                            .red
                                        ]),
                                        center: .center
                                    ),
                                    lineWidth: 3
                                )

                            // Inner content: either solid color or Adaptive Lighting icon
                            if isAdaptiveLightingOn(for: vm.activeEntityId) {
                                Circle()
                                    .fill(.ultraThinMaterial)
                                    .padding(6)
                                    .overlay(
                                        Image(systemName: "sun.max")
                                            .font(.system(size: 18, weight: .semibold))
                                            .foregroundColor(.white)
                                    )
                            } else {
                                Circle()
                                    .fill(currentLight.color)
                                    .padding(6)
                            }
                        }
                        .frame(width: 52, height: 52)
                        .contentShape(Circle())
                        .onTapGesture {
                            impact(.light)
                            withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) {
                                vm.isShowingColorBrowser = true
                            }
                        }
                    }
                    .opacity(vm.isColorButtonVisible ? 1 : 0)

                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 24)
                .padding(.top, 140)
                .padding(.bottom, 40)
                .zIndex(1)

                // Combined color/temperature browser sheet with stacked layout
                if vm.isShowingColorBrowser {
                    VStack {
                        Spacer()

                        VStack(spacing: 16) {
                            // Grab handle
                            Capsule()
                                .fill(Color.white.opacity(0.4))
                                .frame(width: 40, height: 4)
                                .padding(.top, 8)

                            // Stacked content: Color then Temperature
                            VStack(alignment: .center, spacing: 16) {
                                Text("Color")
                                    .font(.headline)
                                    .foregroundColor(.white.opacity(0.9))
                                    .frame(maxWidth: .infinity, alignment: .leading)

                                HueRingColorPicker(color: activeLightColorBinding)
                                    .frame(width: 260, height: 260)
                                    .frame(maxWidth: .infinity)

                                Text("Temperature")
                                    .font(.headline)
                                    .foregroundColor(.white.opacity(0.9))
                                    .padding(.top, 4)
                                    .frame(maxWidth: .infinity, alignment: .leading)

                                TemperatureSlider(fraction: activeTempFractionBinding)
                                    .frame(width: 260, height: 44)
                                    .frame(maxWidth: .infinity)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .padding(20)
                        .background(.ultraThinMaterial)
                        .cornerRadius(28)
                        .shadow(color: Color.black.opacity(0.35), radius: 20, x: 0, y: 10)
                        .padding(.horizontal, 20)
                        .padding(.bottom, 24)
                    }
                    .offset(y: vm.colorSheetOffset)
                    .gesture(
                        DragGesture()
                            .onChanged { value in
                                let translation = value.translation.height
                                // Only allow dragging down
                                if translation > 0 {
                                    vm.colorSheetOffset = translation
                                }
                            }
                            .onEnded { value in
                                let translation = value.translation.height

                                if translation > 80 {
                                    impact(.light)

                                    withAnimation(.spring(response: 0.60, dampingFraction: 0.9)) {
                                        vm.isShowingColorBrowser = false
                                        vm.colorSheetOffset = 0
                                    }
                                } else {
                                    withAnimation(.spring(response: 0.60, dampingFraction: 0.9)) {
                                        vm.colorSheetOffset = 0
                                    }
                                }
                            }
                    )
                    .ignoresSafeArea()
                    .transition(.move(edge: .bottom))
                    .zIndex(2)
                }
            }
            .transition(.opacity)
            .zIndex(2)
        }
    }


    // Map a light's current HA-driven brightness to a UI fraction for the pill.
    private func uiBrightnessFraction(for light: LightUIState) -> Double {
        guard light.state == "on" else {
            return 0.0
        }
        guard let pct = light.brightnessPercent, pct > 0 else {
            return 0.0
        }
        return max(0.02, min(1.0, Double(pct) / 100.0))
    }

    // Sync the vertical brightness slider to whichever light is currently active.
    // This is the only place that writes visualBrightnessFraction for entry/HA sync.
    private func syncSliderToActiveLight() {
        let light = vm.lights[vm.activeEntityId] ?? LightUIState()
        let frac = uiBrightnessFraction(for: light)
        vm.visualBrightnessFraction = frac
        vm.brightnessOvershoot = 0.0
    }

    // Centralized way to open the detail view for any light entity.
    private func openDetail(for entityId: String) {
        // If this entity is just on/off, there is no brightness UI to show.
        if let state = vm.lights[entityId], state.supportsBrightness == false {
            return
        }
        impact(.rigid)
        vm.activeEntityId = entityId
        vm.isColorButtonVisible = true

        // Always sync slider to this light before animating in
        syncSliderToActiveLight()

        withAnimation(.spring(response: 0.25, dampingFraction: 0.9)) {
            vm.isShowingDetail = true
        }
    }

    private func liveUpdateBrightness(_ pct: Int) {
        let clamped = max(0, min(100, pct))

        // When the slider is at 0, don't spam brightness updates.
        // The actual turn_off happens once at the end of the drag.
        if clamped == 0 {
            return
        }

        let now = Date()
        // ~25 updates per second max
        let minInterval: TimeInterval = 0.04

        // Time-based throttle: if the last send was too recent, skip this one.
        if now.timeIntervalSince(vm.lastBrightnessSendTime) < minInterval {
            return
        }

        // Optional value-based throttle: if brightness hasn't changed meaningfully, skip.
        if let last = vm.lastSentBrightnessPct, abs(last - clamped) < 1 {
            return
        }

        vm.lastSentBrightnessPct = clamped
        vm.lastBrightnessSendTime = now
        // For a short window, treat the local slider as the only truth
        vm.ignoreRemoteBrightnessUntil = now.addingTimeInterval(0.4)

        Task {
            await sendBrightnessToHA(clamped)
        }
    }

    // Recursively expand any group/light IDs into their concrete member lights
    private func expandAdaptiveLightingTargets(from rawIds: [String]) -> [String] {
        guard !rawIds.isEmpty else { return [] }

        var result: [String] = []
        var visited = Set<String>()

        func expand(_ id: String) {
            // Avoid infinite loops if there are nested groups
            if visited.contains(id) { return }
            visited.insert(id)

            if let members = vm.adaptiveLightingGroupMembers[id], !members.isEmpty {
                for m in members {
                    expand(m)
                }
            } else {
                result.append(id)
            }
        }

        for id in rawIds {
            expand(id)
        }

        // Deduplicate while preserving order
        var seen = Set<String>()
        return result.filter { seen.insert($0).inserted }
    }

    @MainActor
    private func updateAdaptiveLighting(from switchId: String, state: String, attributes: [String: Any]?) {
        guard let attrs = attributes else { return }

        // Collect raw target IDs from several possible attribute names.
        var rawIds: [String] = []

        if let arr = attrs["lights"] as? [Any] {
            rawIds = arr.compactMap { $0 as? String }
        } else if let arr = attrs["entity_id"] as? [Any] {
            rawIds = arr.compactMap { $0 as? String }
        } else if let single = attrs["light"] as? String {
            rawIds = [single]
        } else if let single = attrs["entity_id"] as? String {
            rawIds = [single]
        }

        guard !rawIds.isEmpty else { return }

        // Expand groups (and nested groups) into concrete light IDs.
        let expandedLights = expandAdaptiveLightingTargets(from: rawIds)
        guard !expandedLights.isEmpty else { return }

        let isOn = (state == "on")

        // Simple model: assume each light is in at most one AL switch.
        // If there are multiple, the last event wins.
        for lightId in expandedLights {
            vm.adaptiveLightingEnabled[lightId] = isOn
        }
    }

    private func fetchAdaptiveLightingStates() async {
        let urlString = haBaseURLString + "/api/states"
        guard let url = URL(string: urlString) else { return }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(haToken)", forHTTPHeaderField: "Authorization")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)

            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else {
                return
            }

            let json = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] ?? []

            // 1) Build a map of group/light entities to their member lights
            var groupMap: [String: [String]] = [:]

            for item in json {
                guard
                    let entityId = item["entity_id"] as? String,
                    let attrs = item["attributes"] as? [String: Any]
                else {
                    continue
                }

                // Many light groups expose their members in attributes.entity_id
                if let membersAny = attrs["entity_id"] as? [Any] {
                    let members = membersAny.compactMap { $0 as? String }
                    if !members.isEmpty {
                        groupMap[entityId] = members
                    }
                }
            }

            await MainActor.run {
                vm.adaptiveLightingGroupMembers = groupMap
            }

            // 2) Now process all Adaptive Lighting switches
            for item in json {
                guard
                    let entityId = item["entity_id"] as? String,
                    entityId.hasPrefix("switch.adaptive_lighting"),
                    let state = item["state"] as? String
                else {
                    continue
                }

                let attrs = item["attributes"] as? [String: Any]
                await MainActor.run {
                    updateAdaptiveLighting(from: entityId, state: state, attributes: attrs)
                }
            }
        } catch {
            print("Failed to fetch Adaptive Lighting states:", error)
        }
    }

    private func testHAConnection() async {
        let urlString = haBaseURLString + "/api/"
        guard let url = URL(string: urlString) else {
            await MainActor.run {
                vm.statusMessage = "Invalid base URL"
            }
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(haToken)", forHTTPHeaderField: "Authorization")

        do {
            let (_, response) = try await URLSession.shared.data(for: request)

            guard let http = response as? HTTPURLResponse else {
                print("HA test: non HTTP response")
                await MainActor.run {
                    vm.statusMessage = "No HTTP response"
                }
                return
            }

            print("HA test: status code", http.statusCode)

            if (200..<300).contains(http.statusCode) {
                await MainActor.run {
                    vm.statusMessage = "Connected (\(http.statusCode))"
                }
            } else {
                await MainActor.run {
                    vm.statusMessage = "HA error \(http.statusCode)"
                }
            }
        } catch {
            print("HA test error:", error)
            await MainActor.run {
                vm.statusMessage = "Request failed: \(error.localizedDescription)"
            }
        }
    }

    // Generic helper to fetch any light entity state into a LightUIState binding
    private func fetchLightState(entityId: String, into light: Binding<LightUIState>) async {
        if entityId == testEntityId {
            await MainActor.run {
                vm.isWorking = true
            }
        }

        let urlString = haBaseURLString + "/api/states/\(entityId)"
        guard let url = URL(string: urlString) else {
            if entityId == testEntityId {
                await MainActor.run {
                    var state = vm.lights[testEntityId] ?? LightUIState()
                    state.state = "invalid URL"
                    vm.lights[testEntityId] = state
                    vm.isWorking = false
                }
            }
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(haToken)", forHTTPHeaderField: "Authorization")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)

            guard let http = response as? HTTPURLResponse else {
                print("HA state: non HTTP response for", entityId)
                if entityId == testEntityId {
                    await MainActor.run {
                        var state = vm.lights[testEntityId] ?? LightUIState()
                        state.state = "no HTTP response"
                        vm.lights[testEntityId] = state
                        vm.isWorking = false
                    }
                }
                return
            }

            print("HA state (\(entityId)): status code", http.statusCode)

            guard (200..<300).contains(http.statusCode) else {
                if entityId == testEntityId {
                    await MainActor.run {
                        var state = vm.lights[testEntityId] ?? LightUIState()
                        state.state = "error \(http.statusCode)"
                        vm.lights[testEntityId] = state
                        vm.isWorking = false
                    }
                }
                return
            }

            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let state = json?["state"] as? String ?? "missing 'state'"
            let attrs = json?["attributes"] as? [String: Any]
            let name = attrs?["friendly_name"] as? String

            var brightnessPct: Int? = nil
            if let b = attrs?["brightness"] as? Double {
                brightnessPct = Int((b / 255.0 * 100.0).rounded())
            } else if let bInt = attrs?["brightness"] as? Int {
                brightnessPct = Int((Double(bInt) / 255.0 * 100.0).rounded())
            }

            // NEW: detect whether this entity is actually dimmable
            var supportsBrightness = false

            if attrs?["brightness"] != nil {
                // If HA exposes a brightness attribute at all, treat it as dimmable.
                supportsBrightness = true
            } else if let modesAny = attrs?["supported_color_modes"] as? [Any] {
                let modes = modesAny.compactMap { $0 as? String }
                // Any of these imply dimming, everything else (like "onoff") is just a switch.
                let dimmableKeywords: Set<String> = [
                    "brightness", "hs", "xy", "color_temp", "rgb", "rgbw", "rgbww"
                ]
                supportsBrightness = modes.contains(where: { dimmableKeywords.contains($0) })
            }

            // Color temperature attributes (if available)
            var ctMired: Int? = nil
            var minM: Int? = nil
            var maxM: Int? = nil

            if let ct = attrs?["color_temp"] as? Double {
                ctMired = Int(ct)
            } else if let ctInt = attrs?["color_temp"] as? Int {
                ctMired = ctInt
            }

            if let minVal = attrs?["min_mireds"] as? Int {
                minM = minVal
            }
            if let maxVal = attrs?["max_mireds"] as? Int {
                maxM = maxVal
            }

            // Derive a Color from HA's rgb_color attribute if available
            var newColor: Color? = nil
            if let rgb = attrs?["rgb_color"] as? [Any], rgb.count == 3 {
                func toDouble(_ any: Any) -> Double? {
                    if let d = any as? Double { return d }
                    if let i = any as? Int { return Double(i) }
                    return nil
                }
                if let r = toDouble(rgb[0]), let g = toDouble(rgb[1]), let b = toDouble(rgb[2]) {
                    newColor = Color(red: r / 255.0, green: g / 255.0, blue: b / 255.0)
                }
            }

            await MainActor.run {
                // Update the bound light state
                var updated = vm.lights[entityId] ?? LightUIState()
                updated.state = state
                if let n = name {
                    updated.name = n
                }
                updated.brightnessPercent = brightnessPct
                updated.supportsBrightness = supportsBrightness

                // Initialize the detail fill for the active light
                if let pct = brightnessPct, entityId == vm.activeEntityId {
                    vm.visualBrightnessFraction = max(0.02, min(1.0, Double(pct) / 100.0))
                }

                // Update color temperature state if available
                if let minVal = minM {
                    updated.minMired = minVal
                }
                if let maxVal = maxM {
                    updated.maxMired = maxVal
                }
                if let ct = ctMired {
                    updated.colorTemperatureMired = ct
                    updated.tempFraction = fraction(forMired: ct, in: updated)
                }

                if let c = newColor {
                    updated.color = c
                }

                vm.lights[entityId] = updated

                if entityId == testEntityId {
                    vm.isWorking = false
                }
            }
        } catch {
            print("HA state error (\(entityId)):", error)
            if entityId == testEntityId {
                await MainActor.run {
                    var state = vm.lights[testEntityId] ?? LightUIState()
                    state.state = "error: \(error.localizedDescription)"
                    vm.lights[testEntityId] = state
                    vm.isWorking = false
                }
            }
        }
    }

    private func fetchTestLightState() async {
        await fetchLightState(entityId: testEntityId, into: lightBinding(for: testEntityId))
    }

    private func fetchMushroomState() async {
        await fetchLightState(entityId: mushroomEntityId, into: lightBinding(for: mushroomEntityId))
    }
    private func fetchDonutState() async {
        await fetchLightState(entityId: donutEntityId, into: lightBinding(for: donutEntityId))
    }

    // Shared HA service helper to reduce duplication in light POST calls
    private enum HAError: Error {
        case invalidURL(String)
        case nonHTTPResponse
    }

    /// Call a Home Assistant light service with the given payload.
    /// Automatically injects the `entity_id` and returns the HTTP response.
    private func callLightService(
        _ service: String,
        entityId: String,
        payload: [String: Any] = [:]
    ) async throws -> HTTPURLResponse {
        let urlString = haBaseURLString + "/api/services/light/\(service)"
        guard let url = URL(string: urlString) else {
            throw HAError.invalidURL(urlString)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(haToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        var body: [String: Any] = ["entity_id": entityId]
        // Let explicit payload keys override defaults if needed
        for (key, value) in payload {
            body[key] = value
        }

        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (_, response) = try await URLSession.shared.data(for: request)

        guard let http = response as? HTTPURLResponse else {
            throw HAError.nonHTTPResponse
        }
        return http
    }

    // Generic helper to toggle any light entity, updating the given LightUIState binding.
    private func toggleLight(entityId: String, light: Binding<LightUIState>, usesWorkingFlag: Bool) async {
        let assumedCurrent = light.wrappedValue.state ?? "off"
        let newState = (assumedCurrent == "on") ? "off" : "on"
        let previousState = light.wrappedValue.state

        await MainActor.run {
            if usesWorkingFlag {
                vm.isWorking = true
            }
            // Immediately reflect the target state in the UI
            light.wrappedValue.state = newState

            // Only do this for dimmable lights.
            if light.wrappedValue.supportsBrightness,
               newState == "on",
               (light.wrappedValue.brightnessPercent == nil || light.wrappedValue.brightnessPercent == 0) {
                light.wrappedValue.brightnessPercent = 100
            }

            // For a short window, trust our own toggle over HA echoes
            let now = Date()
            vm.ignoreRemoteStateUntil[entityId] = now.addingTimeInterval(0.3)
        }

        let service = (newState == "on") ? "turn_on" : "turn_off"

        do {
            let http = try await callLightService(service, entityId: entityId)
            print("HA toggle (\(entityId)): status code", http.statusCode)

            if !(200..<300).contains(http.statusCode) {
                await MainActor.run {
                    vm.statusMessage = "Toggle error \(http.statusCode)"
                    light.wrappedValue.state = previousState
                    if usesWorkingFlag {
                        vm.isWorking = false
                    }
                }
            } else {
                await MainActor.run {
                    if usesWorkingFlag {
                        vm.isWorking = false
                    }
                }
            }
        } catch {
            print("HA toggle error (\(entityId)):", error)
            await MainActor.run {
                vm.statusMessage = "Toggle failed: \(error.localizedDescription)"
                light.wrappedValue.state = previousState
                if usesWorkingFlag {
                    vm.isWorking = false
                }
            }
        }
    }

    private func toggleTestLight() async {
        await toggleLight(entityId: testEntityId, light: lightBinding(for: testEntityId), usesWorkingFlag: true)
    }

    private func toggleMushroomLight() async {
        await toggleLight(entityId: mushroomEntityId, light: lightBinding(for: mushroomEntityId), usesWorkingFlag: false)
    }

    private func setBrightness(_ pct: Int) async {
        let clamped = max(0, min(100, pct))

        // If clamped is 0, treat this as an “off” action coming from the slider.
        if clamped == 0 {
            await turnOffFromSlider()
            return
        }

        await MainActor.run {
            withAnimation(.spring(response: 0.22, dampingFraction: 0.9)) {
                var state = vm.lights[vm.activeEntityId] ?? LightUIState()
                state.brightnessPercent = clamped
                state.state = (clamped > 0) ? "on" : "off"
                vm.lights[vm.activeEntityId] = state

                vm.visualBrightnessFraction = clamped > 0
                    ? max(0.02, min(1.0, Double(clamped) / 100.0))
                    : 0.0
            }
            let now = Date()
            vm.lastLocalBrightnessChangeTime = now
            // Keep trusting our own slider for a short time after release
            vm.ignoreRemoteBrightnessUntil = now.addingTimeInterval(0.4)
        }

        await sendBrightnessToHA(clamped)
    }

    private func turnOffFromSlider() async {
        await MainActor.run {
            withAnimation(.spring(response: 0.22, dampingFraction: 0.9)) {
                var state = vm.lights[vm.activeEntityId] ?? LightUIState()
                state.state = "off"
                state.brightnessPercent = 0
                vm.lights[vm.activeEntityId] = state

                vm.visualBrightnessFraction = 0.0
            }
            let now = Date()
            vm.lastLocalBrightnessChangeTime = now
            // Ignore any stale HA brightness echoes for a bit
            vm.ignoreRemoteBrightnessUntil = now.addingTimeInterval(0.4)
        }

        do {
            let http = try await callLightService("turn_off", entityId: vm.activeEntityId)
            if !(200..<300).contains(http.statusCode) {
                await MainActor.run {
                    vm.statusMessage = "Turn off error \(http.statusCode)"
                }
            }
        } catch {
            print("HA turn_off error:", error)
            await MainActor.run {
                vm.statusMessage = "Turn off failed: \(error.localizedDescription)"
            }
        }
    }

    private func sendBrightnessToHA(_ clamped: Int) async {
        do {
            let http = try await callLightService(
                "turn_on",
                entityId: vm.activeEntityId,
                payload: ["brightness_pct": clamped]
            )
            print("HA brightness: status code", http.statusCode)

            if !(200..<300).contains(http.statusCode) {
                await MainActor.run {
                    vm.statusMessage = "Brightness error \(http.statusCode)"
                }
            }
        } catch {
            print("HA brightness error:", error)
            await MainActor.run {
                vm.statusMessage = "Brightness failed: \(error.localizedDescription)"
            }
        }
    }

    private func fraction(forMired mired: Int, in light: LightUIState) -> Double {
        let clamped = max(light.minMired, min(light.maxMired, mired))
        let range = light.maxMired - light.minMired
        guard range > 0 else { return 0.5 }
        return Double(clamped - light.minMired) / Double(range)
    }

    private func mired(fromFraction fraction: Double, in light: LightUIState) -> Int {
        let clampedF = max(0.0, min(1.0, fraction))
        let range = light.maxMired - light.minMired
        guard range > 0 else { return light.minMired }
        return light.minMired + Int((Double(range) * clampedF).rounded())
    }

    private func throttledColorTempUpdate(_ mired: Int) {
        let now = Date()
        let minInterval: TimeInterval = 0.08

        if let last = vm.lastSentColorTemp {
            let delta = abs(last - mired)
            let elapsed = now.timeIntervalSince(vm.lastColorTempSendTime)

            if delta < 5 && elapsed < minInterval {
                return
            }
        }

        vm.lastSentColorTemp = mired
        vm.lastColorTempSendTime = now

        Task {
            await sendColorTemperatureToHA(mired)
        }
    }

    private func sendColorTemperatureToHA(_ mired: Int) async {
        do {
            let http = try await callLightService(
                "turn_on",
                entityId: vm.activeEntityId,
                payload: ["color_temp": mired]
            )
            if !(200..<300).contains(http.statusCode) {
                await MainActor.run {
                    vm.statusMessage = "Color temp error \(http.statusCode)"
                }
            }
        } catch {
            print("HA color_temp error:", error)
            await MainActor.run {
                vm.statusMessage = "Color temp failed: \(error.localizedDescription)"
            }
        }
    }

    private func throttledColorUpdate(_ newColor: Color) {
        #if canImport(UIKit)
        let now = Date()
        let minInterval: TimeInterval = 0.08 // ~12–13 updates per second

        // Only allow a send if enough time has passed since the last one
        if now.timeIntervalSince(vm.lastColorSendTime) < minInterval {
            return
        }

        // Optionally skip if the color is effectively the same as the last one
        if let last = vm.lastSentColor {
            func rgbComponents(_ c: Color) -> (CGFloat, CGFloat, CGFloat)? {
                let ui = UIColor(c)
                var r: CGFloat = 0
                var g: CGFloat = 0
                var b: CGFloat = 0
                var a: CGFloat = 0
                if ui.getRed(&r, green: &g, blue: &b, alpha: &a) {
                    return (r, g, b)
                }
                return nil
            }

            if let l = rgbComponents(last), let n = rgbComponents(newColor) {
                let distance = abs(l.0 - n.0) + abs(l.1 - n.1) + abs(l.2 - n.2)
                // If the color barely changed, don't bother sending a new command
                if distance < 0.02 {
                    return
                }
            }
        }

        vm.lastSentColor = newColor
        vm.lastColorSendTime = now

        Task {
            await sendColorToHA(newColor)
        }
        #else
        // Non-UIKit platforms: just send directly but still respect the function call
        Task {
            await sendColorToHA(newColor)
        }
        #endif
    }

    private func sendColorToHA(_ color: Color) async {
#if canImport(UIKit)
        let uiColor = UIColor(color)
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0

        guard uiColor.getRed(&r, green: &g, blue: &b, alpha: &a) else {
            await MainActor.run {
                vm.statusMessage = "Could not read RGB components"
            }
            return
        }

        let rgb: [Int] = [
            Int((r * 255).rounded()),
            Int((g * 255).rounded()),
            Int((b * 255).rounded())
        ]

        do {
            let http = try await callLightService(
                "turn_on",
                entityId: vm.activeEntityId,
                payload: ["rgb_color": rgb]
            )
            if !(200..<300).contains(http.statusCode) {
                await MainActor.run {
                    vm.statusMessage = "Color error \(http.statusCode)"
                }
            }
        } catch {
            print("HA color error:", error)
            await MainActor.run {
                vm.statusMessage = "Color failed: \(error.localizedDescription)"
            }
        }
#endif
    }

    // Centralized helper for on/off animation of a tile
    private func runTileOnOffAnimation(for entityId: String, isOnNow: Bool) {
        let popScale: CGFloat = isOnNow ? 1.08 : 0.92

        // Circle pop: slightly slower spring
        withAnimation(.spring(response: 0.32, dampingFraction: 0.75)) {
            vm.tileCircleScale[entityId] = popScale
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.20) {
            withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) {
                vm.tileCircleScale[entityId] = 1.0
            }
        }

        if isOnNow {
            // Glow pulse when turning on: also a bit slower
            withAnimation(.easeOut(duration: 0.30)) {
                vm.tileGlowOpacity[entityId] = 0.9
                vm.tileGlowScale[entityId] = 1.35
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) {
                withAnimation(.easeOut(duration: 0.32)) {
                    vm.tileGlowOpacity[entityId] = 0.0
                    vm.tileGlowScale[entityId] = 1.0
                }
            }
        } else {
            // Ensure glow is off when turning off
            withAnimation(.easeOut(duration: 0.26)) {
                vm.tileGlowOpacity[entityId] = 0.0
                vm.tileGlowScale[entityId] = 1.0
            }
        }
    }

    // Computed properties for observing changes instead of direct onChange on lights dictionary keys

    private var signeStateForAnimation: String? {
        vm.lights[testEntityId]?.state
    }

    private var mushroomStateForAnimation: String? {
        vm.lights[mushroomEntityId]?.state
    }
    
    private var donutStateForAnimation: String? {
        vm.lights[donutEntityId]?.state
    }

    private var signeColorForChange: Color {
        vm.lights[testEntityId]?.color ?? Color(red: 1.0, green: 0.78, blue: 0.0)
    }

    private var mushroomColorForChange: Color {
        vm.lights[mushroomEntityId]?.color ?? Color(red: 1.0, green: 0.78, blue: 0.0)
    }
    private var donutColorForChange: Color {
        vm.lights[donutEntityId]?.color ?? Color(red: 1.0, green: 0.78, blue: 0.0)
    }

    private var signeTempFractionForChange: Double {
        vm.lights[testEntityId]?.tempFraction ?? 0.5
    }

    private var mushroomTempFractionForChange: Double {
        vm.lights[mushroomEntityId]?.tempFraction ?? 0.5
    }
    
    private var donutTempFractionForChange: Double {
        vm.lights[donutEntityId]?.tempFraction ?? 0.5
    }

    // Handles drag & drop reordering for the light tiles in the overview grid.
    struct LightDropDelegate: DropDelegate {
        let itemId: String
        @Binding var currentDraggingId: String?
        @Binding var lightOrder: [String]
        @Binding var isEditingOverview: Bool

        func dropEntered(info: DropInfo) {
            // Only reorder in edit mode
            guard isEditingOverview else { return }

            guard
                let current = currentDraggingId,
                current != itemId,
                let fromIndex = lightOrder.firstIndex(of: current),
                let toIndex = lightOrder.firstIndex(of: itemId)
            else {
                return
            }

            withAnimation(.bouncy) {
                // Use the standard move(fromOffsets:toOffset:) behavior so that
                // dragging forward keeps relative ordering like in the tutorials.
                lightOrder.move(
                    fromOffsets: IndexSet(integer: fromIndex),
                    toOffset: toIndex > fromIndex ? toIndex + 1 : toIndex
                )
            }
            print("dropEntered: current=\(current), from=\(fromIndex), to=\(toIndex), order=\(lightOrder)")
        }

        func dropUpdated(info: DropInfo) -> DropProposal? {
            // Tell the system this is a move-only operation (no copy, no link),
            // which should also remove the green "+" badge while dragging.
            return SwiftUI.DropProposal(operation: .move)
        }

        func performDrop(info: DropInfo) -> Bool {
            print("performDrop called, final order:", lightOrder)
            // Clear drag state when drop finishes
            currentDraggingId = nil
            return true
        }

        func dropExited(_ info: DropInfo) {
            // Optional: handle exit if needed
        }
    }
} // <-- closing brace for HomeAssistantTestView struct

// MARK: - Jiggle Modifier

private struct JiggleModifier: ViewModifier {
    let isEnabled: Bool
    @State private var phase: Bool = false
    // Slight random delay so tiles don't move in perfect sync
    private let randomDelay = Double.random(in: 0...0.15)

    func body(content: Content) -> some View {
        content
            .rotationEffect(
                .degrees(
                    isEnabled
                    ? (phase ? 1.5 : -1.5)
                    : 0
                ),
                anchor: .center
            )
            .animation(
                isEnabled
                    ? Animation.easeInOut(duration: 0.14)
                        .repeatForever(autoreverses: true)
                        .delay(randomDelay)
                    : .easeOut(duration: 0.16),
                value: phase
            )
            .onChange(of: isEnabled) { _, newValue in
                if newValue {
                    // Turning jiggle on: flip the phase once to kick off the repeatForever animation
                    phase.toggle()
                } else {
                    // Turning jiggle off: reset to neutral so the tile snaps back to 0°
                    phase = false
                }
            }
            .onAppear {
                // First time this tile appears while edit mode is active, start the jiggle
                if isEnabled && !phase {
                    phase.toggle()
                }
            }
    }
}

struct ReorderLightsView: View {
    @Binding var lightOrder: [String]
    let configs: [LightConfig]

    var body: some View {
        NavigationStack {
            List {
                ForEach(lightOrder, id: \.self) { id in
                    if let config = configs.first(where: { $0.id == id }) {
                        HStack {
                            Text(config.fallbackName)
                                .font(.body)
                            Spacer()
                        }
                    } else {
                        Text(id)
                            .foregroundColor(.secondary)
                    }
                }
                .onMove { indices, newOffset in
                    lightOrder.move(fromOffsets: indices, toOffset: newOffset)
                }
            }
            .navigationTitle("Reorder lights")
        }
    }
}

// MARK: - Grid Row Span Support

private struct GridRowSpanKey: LayoutValueKey {
    static let defaultValue: Int = 1
}

private extension View {
    func gridRowSpan(_ span: Int) -> some View {
        layoutValue(key: GridRowSpanKey.self, value: span)
    }
}

struct HomeGridLayout: Layout {
    var columns: Int = 2
    var spacing: CGFloat = 16

    func sizeThatFits(proposal: ProposedViewSize,
                      subviews: Subviews,
                      cache: inout ()) -> CGSize {

        let width = proposal.width ?? 0
        let columnCount = max(columns, 1)
        guard columnCount > 0, width > 0 else {
            return CGSize(width: width, height: 0)
        }

        let columnWidth = (width - spacing * CGFloat(columnCount - 1)) / CGFloat(columnCount)

        // Measure heights + read row spans
        var itemHeights: [CGFloat] = []
        var spans: [Int] = []

        for subview in subviews {
            let size = subview.sizeThatFits(
                ProposedViewSize(width: columnWidth, height: nil)
            )
            itemHeights.append(size.height)
            spans.append(subview[GridRowSpanKey.self])
        }

        // Derive a "row height" from 1-row items, or fall back to minimum
        let oneRowHeights = zip(itemHeights, spans).filter { $0.1 == 1 }.map { $0.0 }
        let baseRowHeight: CGFloat
        if let avg = oneRowHeights.average {
            baseRowHeight = avg
        } else if let minHeight = itemHeights.min(), let minSpan = spans.min(), minSpan > 0 {
            baseRowHeight = minHeight / CGFloat(minSpan)
        } else {
            baseRowHeight = 0
        }

        let layout = computePositions(spans: spans, columns: columnCount)
        let rowCount = layout.rowCount

        let totalHeight: CGFloat
        if rowCount == 0 || baseRowHeight == 0 {
            totalHeight = 0
        } else {
            totalHeight =
                CGFloat(rowCount) * baseRowHeight +
                CGFloat(max(0, rowCount - 1)) * spacing
        }

        return CGSize(width: width, height: totalHeight)
    }

    func placeSubviews(in bounds: CGRect,
                       proposal: ProposedViewSize,
                       subviews: Subviews,
                       cache: inout ()) {

        let width = bounds.width
        let columnCount = max(columns, 1)
        guard columnCount > 0, width > 0 else { return }

        let columnWidth = (width - spacing * CGFloat(columnCount - 1)) / CGFloat(columnCount)

        // Measure again (cheap, few items)
        var itemHeights: [CGFloat] = []
        var spans: [Int] = []

        for subview in subviews {
            let size = subview.sizeThatFits(
                ProposedViewSize(width: columnWidth, height: nil)
            )
            itemHeights.append(size.height)
            spans.append(subview[GridRowSpanKey.self])
        }

        let oneRowHeights = zip(itemHeights, spans).filter { $0.1 == 1 }.map { $0.0 }
        let baseRowHeight: CGFloat
        if let avg = oneRowHeights.average {
            baseRowHeight = avg
        } else if let minHeight = itemHeights.min(), let minSpan = spans.min(), minSpan > 0 {
            baseRowHeight = minHeight / CGFloat(minSpan)
        } else {
            baseRowHeight = 0
        }

        let layout = computePositions(spans: spans, columns: columnCount)
        let positions = layout.positions

        for (index, subview) in subviews.enumerated() {
            guard index < positions.count else { continue }
            let (col, row) = positions[index]

            let x = bounds.minX + CGFloat(col) * (columnWidth + spacing)
            let y = bounds.minY + CGFloat(row) * (baseRowHeight + spacing)

            let height = itemHeights[index]
            subview.place(
                at: CGPoint(x: x, y: y),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: columnWidth, height: height)
            )
        }
    }

    // MARK: - Slot solver

    // Computes where each item goes (column, row), plus total row count.
    private func computePositions(spans: [Int], columns: Int)
        -> (positions: [(Int, Int)], rowCount: Int)
    {
        struct Slot: Hashable { let col: Int; let row: Int }
        var occupied = Set<Slot>()
        var positions: [(Int, Int)] = Array(repeating: (0, 0), count: spans.count)
        var maxRowUsed = 0

        for i in 0..<spans.count {
            let span = max(1, spans[i])

            var placed = false
            var row = 0

            while !placed {
                for col in 0..<columns {
                    var fits = true
                    for r in row..<(row + span) {
                        if occupied.contains(Slot(col: col, row: r)) {
                            fits = false
                            break
                        }
                    }
                    if fits {
                        positions[i] = (col, row)
                        for r in row..<(row + span) {
                            occupied.insert(Slot(col: col, row: r))
                        }
                        maxRowUsed = max(maxRowUsed, row + span)
                        placed = true
                        break
                    }
                }
                if !placed {
                    row += 1
                }
            }
        }

        return (positions, maxRowUsed)
    }
}

// Tiny helper for averages
private extension Array where Element == CGFloat {
    var average: CGFloat? {
        guard !isEmpty else { return nil }
        let sum = reduce(0, +)
        return sum / CGFloat(count)
    }
}

// MARK: - Conditional Modifier Helper
private extension View {
    @ViewBuilder
    func conditionalModifier<Content: View>(_ condition: Bool,
                                            transform: (Self) -> Content) -> some View {
        if condition {
            transform(self)
        } else {
            self
        }
    }
}


struct HueRingColorPicker: View {
    @Binding var color: Color

    var body: some View {
        GeometryReader { geo in
            let size: CGFloat = min(geo.size.width, geo.size.height)
            let radius: CGFloat = size / 2.0

            ZStack {
                // Base hue ring + soft white center
                Circle()
                    .fill(
                        AngularGradient(
                            gradient: Gradient(colors: [
                                .red, .yellow, .green, .cyan, .blue, Color(red: 1, green: 0, blue: 1), .red
                            ]),
                            center: .center
                        )
                    )
                    .overlay(
                        Circle().fill(
                            RadialGradient(
                                gradient: Gradient(stops: [
                                    .init(color: Color.white.opacity(0.95), location: 0.0),
                                    .init(color: Color.white.opacity(0.0),  location: 0.55),
                                    .init(color: Color.white.opacity(0.0),  location: 1.0)
                                ]),
                                center: .center,
                                startRadius: 0,
                                endRadius: radius
                            )
                        )
                    )
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                let center = CGPoint(x: geo.size.width / 2.0,
                                                     y: geo.size.height / 2.0)
                                let dx = value.location.x - center.x
                                let dy = value.location.y - center.y

                                let angle = atan2(dy, dx)
                                var hue = angle / (2.0 * .pi)
                                if hue < 0 { hue += 1 }

                                let distance = min(sqrt(dx * dx + dy * dy), radius)
                                let saturation = max(0.0, min(1.0, distance / radius))

                                color = Color(
                                    hue: Double(hue),
                                    saturation: Double(saturation),
                                    brightness: 1.0
                                )
                            }
                    )

                // Selection thumb – a bit larger
                Circle()
                    .strokeBorder(Color.white, lineWidth: 4)
                    .background(Circle().fill(color))
                    .frame(width: 32, height: 32)
                    .position(position(for: color, in: CGSize(width: size, height: size)))
            }
            .frame(width: size, height: size)
        }
    }

    private func position(for color: Color, in size: CGSize) -> CGPoint {
        #if canImport(UIKit)
        let ui = UIColor(color)
        var h: CGFloat = 0
        var s: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        if ui.getHue(&h, saturation: &s, brightness: &b, alpha: &a) {
            let radius = min(size.width, size.height) / 2.0
            let angle = Double(h) * 2.0 * .pi
            let sat = Double(s)
            let r = radius * sat
            let center = CGPoint(x: size.width / 2.0, y: size.height / 2.0)
            let x = center.x + CGFloat(cos(angle)) * r
            let y = center.y + CGFloat(sin(angle)) * r
            return CGPoint(x: x, y: y)
        }
        #endif
        return CGPoint(x: size.width / 2.0, y: size.height / 2.0)
    }
}

struct TemperatureSlider: View {
    @Binding var fraction: Double

    var body: some View {
        GeometryReader { geo in
            let trackHeight: CGFloat = 28
            let thumbDiameter: CGFloat = 28
            let width: CGFloat = geo.size.width

            // Colors for the gradient in order: cool white → warm amber
            let coolWhite = Color(red: 0.88, green: 0.92, blue: 1.0)   // slightly bluish, "cold" white
            let warmAmber = Color(red: 1.0, green: 0.78, blue: 0.45)  // warm, amber-ish white
            let gradientColors: [Color] = [
                coolWhite,
                warmAmber
            ]

            ZStack {
                // The gradient track
                RoundedRectangle(cornerRadius: trackHeight / 2)
                    .fill(
                        LinearGradient(
                            colors: gradientColors,
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(height: trackHeight)

                // The thumb circle
                Circle()
                    .fill(Color.white)
                    .frame(width: thumbDiameter, height: thumbDiameter)
                    .shadow(radius: 1)
                    .offset(x: CGFloat(fraction) * (width - thumbDiameter) - (width / 2) + thumbDiameter / 2)
            }
            .frame(height: trackHeight)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        // Clamp the touch to the track bounds
                        let clampedX = min(max(0, value.location.x), width)
                        var computedFraction = Double((clampedX - thumbDiameter / 2) / (width - thumbDiameter))
                        computedFraction = min(max(0, computedFraction), 1)
                        withAnimation(.spring(response: 0.20, dampingFraction: 0.85)) {
                            fraction = computedFraction
                        }
                    }
            )
        }
    }
}

