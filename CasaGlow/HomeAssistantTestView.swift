import SwiftUI
import Combine
import UIKit
import UniformTypeIdentifiers

struct HomeAssistantTestView: View {
    @State private var statusMessage = "Connecting…"

    @State private var lights: [String: LightUIState] = [:]
    @State private var activeEntityId: String = "light.signe_gradient_floor_1"

    @State private var isWorking = false
    @State private var isShowingDetail = false
    @State private var isShowingColorBrowser = false
    @State private var isColorButtonVisible = false
    @State private var colorSheetOffset: CGFloat = 0.0
    @Namespace private var tileNamespace
    @State private var isDraggingBrightness = false
    @State private var dragStartBrightness: Int = 100
    @State private var visualBrightnessFraction: Double = 1.0
    @State private var brightnessOvershoot: CGFloat = 0.0
    @State private var hasAnimatedEntrance: Bool = false
    @State private var isOverviewVisible: Bool = false
    @State private var isShowingReorder = false

    @State private var draggingLightId: String? = nil
    @State private var isEditingOverview: Bool = false

    // Adaptive Lighting state per light entity
    @State private var adaptiveLightingEnabled: [String: Bool] = [:]
    // Maps group/light entities to the lights they contain (for Adaptive Lighting)
    @State private var adaptiveLightingGroupMembers: [String: [String]] = [:]

    // Animation for tiles, per entity
    @State private var tileCircleScale: [String: CGFloat] = [:]
    @State private var tileGlowOpacity: [String: Double] = [:]
    @State private var tileGlowScale: [String: CGFloat] = [:]
    @State private var jiggleAmount: Double = 0

    // Tile ordering state for edit mode
    @State private var lightOrder: [String] = []

    // Overview edit mode state (top-right Liquid Glass button)
    @State private var largeTiles = Set<String>()
    @State private var tileShowingResize: String? = nil

    // Throttle and tracking
    @State private var lastSentBrightnessPct: Int? = nil
    @State private var lastBrightnessSendTime: Date = .distantPast
    @State private var lastLocalBrightnessChangeTime: Date = .distantPast
    @State private var ignoreRemoteBrightnessUntil: Date = .distantPast
    @State private var lastSentColor: Color? = nil
    @State private var lastColorSendTime: Date = .distantPast
    @State private var colorDebounceTask: Task<Void, Never>? = nil

    // For optimistic on/off: ignore stale HA echoes for each entity
    @State private var ignoreRemoteStateUntil: [String: Date] = [:]

    @State private var lastSentColorTemp: Int? = nil
    @State private var lastColorTempSendTime: Date = .distantPast

    // FIX 1: Changed to @State because HAWebSocketClient isn't an ObservableObject
    @State private var wsClient = HAWebSocketClient()

    private let haBaseURLString = CasaSecrets.haBaseURLString
    private let haToken = CasaSecrets.haToken
    private let testEntityId = "light.signe_gradient_floor_1"
    private let mushroomEntityId = "light.mushroom"
    private let donutEntityId = "light.donut_socket_1"

    private let lightConfigs: [LightConfig]

    init() {
        // FIX 1: Removed StateObject initialization
        self.lightConfigs = [
            LightConfig(id: "light.signe_gradient_floor_1",
                        fallbackName: "Corner Floor Lamp",
                        usesWorkingFlag: true),
            LightConfig(id: "light.mushroom",
                        fallbackName: "Mushroom",
                        usesWorkingFlag: false),
            LightConfig(id: "light.donut_socket_1",
                        fallbackName: "Donut Light",
                        usesWorkingFlag: false)
        ]
    }

    private func config(for id: String) -> LightConfig? {
        lightConfigs.first { $0.id == id }
    }

    private func impact(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        #if canImport(UIKit)
        let generator = UIImpactFeedbackGenerator(style: style)
        generator.prepare()
        generator.impactOccurred()
        #endif
    }

    private func lightBinding(for entityId: String) -> Binding<LightUIState> {
        Binding(
            get: {
                lights[entityId] ?? LightUIState()
            },
            set: { newValue in
                lights[entityId] = newValue
            }
        )
    }

    // Precomputed background gradient colors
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

                    Text("Living Room")
                        .font(.title2)
                        .foregroundColor(.white.opacity(0.7))

                    HStack(spacing: 6) {
                        Circle()
                            .fill(statusMessage == "Connected" ? Color.green : Color.orange)
                            .frame(width: 7, height: 7)

                        Text(statusMessage)
                            .font(.caption.weight(.medium))
                    }
                    .foregroundColor(.white.opacity(0.82))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.ultraThinMaterial, in: Capsule())
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Home Assistant status")
                    .accessibilityValue(statusMessage)
                }

                ScrollView {
                    // HomeGridLayout receives the proposed width directly from the
                    // ScrollView, so no GeometryReader wrapper is needed. Wrapping it
                    // in a GeometryReader collapsed the scroll content height and broke
                    // scrolling once the grid grew taller than the viewport.
                    HomeGridLayout(spacing: 16) {
                        ForEach(lightOrder, id: \.self) { id in
                            if let cfg = config(for: id) {
                                lightTile(for: cfg)
                                    .id(id)
                            }
                        }
                    }
                    .animation(
                        .spring(response: 0.42, dampingFraction: 0.82),
                        value: lightOrder
                    )
                    // Resize (largeTiles) is animated by the explicit withAnimation
                    // in resizeButton so the tile, icon and label all move under one
                    // spring. A second implicit animation here double-drove the same
                    // change and contributed to the icon flicker.
                }
                .scrollIndicators(.hidden)
            }
            .padding()
            .opacity(isOverviewVisible ? 1 : 0)
            .offset(y: isOverviewVisible ? 0 : 12)

            // --- THE EXPANDED OVERLAY ---
            detailSheet
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard isEditingOverview else { return }
            impact(.light)
            withAnimation(.easeOut(duration: 0.18)) {
                isEditingOverview = false
            }
        }
        .overlay(alignment: .topTrailing) {
            glassNavMenu
                .padding(.trailing, 20)
                .padding(.top, 14)
                .zIndex(3)
        }
        // NOTE: open/close + active-light changes are driven explicitly via
        // withAnimation in openDetail()/closeDetail(). Ambient .animation(value:)
        // modifiers here previously fought those transactions and made the morph
        // timing inconsistent, so they have been removed.
        .onAppear {
            if !hasAnimatedEntrance {
                hasAnimatedEntrance = true
                isOverviewVisible = false
                withAnimation(.spring(response: 0.5, dampingFraction: 0.85)) {
                    isOverviewVisible = true
                }
            } else {
                isOverviewVisible = true
            }

            for cfg in lightConfigs {
                if lights[cfg.id] == nil {
                    lights[cfg.id] = LightUIState()
                }
                if tileCircleScale[cfg.id] == nil {
                    tileCircleScale[cfg.id] = 1.0
                }
                if tileGlowOpacity[cfg.id] == nil {
                    tileGlowOpacity[cfg.id] = 0.0
                }
                if tileGlowScale[cfg.id] == nil {
                    tileGlowScale[cfg.id] = 1.0
                }
            }
            if lightOrder.isEmpty {
                lightOrder = lightConfigs.map { $0.id }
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

            await wsClient.connect(
                baseURLString: haBaseURLString,
                token: haToken,
                onStateChange: { entityId, newState, newName, newBrightness, rgbTriple, attrs in

                Task { @MainActor in
                    if entityId.hasPrefix("switch.adaptive_lighting") {
                        updateAdaptiveLighting(from: entityId, state: newState, attributes: attrs)
                        return
                    }

                    guard entityId == testEntityId
                            || entityId == mushroomEntityId
                            || entityId == donutEntityId else {
                        return
                    }

                    let light = lightBinding(for: entityId)

                    let now = Date()
                    let deadline = ignoreRemoteStateUntil[entityId] ?? .distantPast
                    if now >= deadline {
                        light.wrappedValue.state = newState
                    }

                    if let n = newName {
                        light.wrappedValue.name = n
                    }

                    if !isDraggingBrightness && Date() >= ignoreRemoteBrightnessUntil {
                        if newState == "on", let pct = newBrightness {
                            light.wrappedValue.brightnessPercent = pct
                        }

                        if activeEntityId == entityId {
                            syncSliderToActiveLight()
                        }
                    }
                }
                },
                onDisconnect: {}
            )
        }
    }

    // --- HELPER FUNCTIONS ---
    
    private func lightTile(for config: LightConfig, isGhost: Bool = false) -> some View {
        let isLarge = largeTiles.contains(config.id)
        let baseHeight: CGFloat = 70
        let rowGap: CGFloat = 16
        let largeHeight: CGFloat = baseHeight * 2 + rowGap
        let effectiveHeight: CGFloat = isLarge ? largeHeight : baseHeight

        // While this tile is expanded into the detail overlay, leave a clear
        // placeholder in its grid slot. Removing the real tile (and its
        // matchedGeometryEffect source) in the same transaction is what lets the
        // detail card visibly morph OUT of this slot, instead of the detail card
        // simply cross-fading in at full size (the previous behaviour).
        let isActiveInDetail = isShowingDetail && activeEntityId == config.id && !isGhost

        return Group {
            if isActiveInDetail {
                Color.clear
                    .frame(maxWidth: .infinity)
                    .frame(height: effectiveHeight)
                    .gridRowSpan(isLarge ? 2 : 1)
            } else {
                tileBody(for: config,
                         isGhost: isGhost,
                         effectiveHeight: effectiveHeight,
                         isLarge: isLarge)
            }
        }
    }

    private func tileBody(for config: LightConfig,
                          isGhost: Bool,
                          effectiveHeight: CGFloat,
                          isLarge: Bool) -> some View {
        let light = lightBinding(for: config.id)
        let isOn = (light.wrappedValue.state == "on")
        let isShowingResize = (tileShowingResize == config.id)

        return ZStack {
            // ONE persistent hierarchy — no structural HStack⇄VStack swap. The
            // icon and label keep their identity (and the icon keeps its
            // matchedGeometry) across a resize, so nothing is torn down and
            // rebuilt — that swap was the flicker. Each element just re-aligns
            // within the content rect, and the alignment/padding changes animate:
            //   • small → icon and label centered on one row
            //   • large → icon top-left, label slides down to bottom-left
            ZStack {
                tileLabel(for: config, light: light, isOn: isOn)
                    .padding(.leading, isLarge ? 0 : 46) // sits right of the icon when small
                    .frame(maxWidth: .infinity, maxHeight: .infinity,
                           alignment: isLarge ? .bottomLeading : .leading)

                tileIcon(for: config, light: light, isOn: isOn, isGhost: isGhost)
                    .frame(maxWidth: .infinity, maxHeight: .infinity,
                           alignment: isLarge ? .topLeading : .leading)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                if isEditingOverview {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        if tileShowingResize == config.id {
                            tileShowingResize = nil
                        } else {
                            tileShowingResize = config.id
                        }
                    }
                    return
                }

                let supports = lights[config.id]?.supportsBrightness ?? true

                if supports {
                    openDetail(for: config.id)
                } else {
                    toggleTile(config, light: light)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(light.wrappedValue.name ?? config.fallbackName)
            .accessibilityValue(lightSubtitle(for: light.wrappedValue))
            .accessibilityHint(
                light.wrappedValue.supportsBrightness
                ? "Opens light controls"
                : "Toggles the light"
            )
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                guard !isEditingOverview else { return }
                if light.wrappedValue.supportsBrightness {
                    openDetail(for: config.id)
                } else {
                    toggleTile(config, light: light)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity)
            .frame(height: effectiveHeight)
            .allowsHitTesting(!isShowingDetail)
            .background(
                RoundedRectangle(cornerRadius: 26, style: .continuous)
                    .fill(tileFillColor(for: config.id, isOn: isOn))
            )
            .compositingGroup()
            .clipShape(
                RoundedRectangle(cornerRadius: 26, style: .continuous)
            )
            // Layered AFTER the clip so it isn't sliced by the rounded corner,
            // then pushed OUT so it straddles the top-right corner — centered on
            // the edge, half spilling outside the tile, like an iOS badge.
            .overlay(alignment: .topTrailing) {
                if isEditingOverview && isShowingResize && !isGhost {
                    resizeButton(for: config)
                        .offset(x: 13, y: -13)
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .contentShape(
                .dragPreview,
                RoundedRectangle(cornerRadius: 26, style: .continuous)
            )
        }
        .matchedGeometryEffect(
            id: cardGeometryId(for: config.id),
            in: tileNamespace,
            isSource: !isGhost
        )
        .modifier(JiggleModifier(isEnabled: isEditingOverview && !isGhost, amplitude: 2.0))
        .gridRowSpan(isLarge ? 2 : 1)
        .onDrag {
            guard isEditingOverview else {
                return NSItemProvider()
            }
            draggingLightId = config.id
            return NSItemProvider(object: config.id as NSString)
        }
        .onDrop(
            of: [UTType.text],
            delegate: LightDropDelegate(
                itemId: config.id,
                currentDraggingId: $draggingLightId,
                lightOrder: $lightOrder,
                isEditingOverview: $isEditingOverview
            )
        )
    }

    @ViewBuilder
    private func tileIcon(for config: LightConfig,
                          light: Binding<LightUIState>,
                          isOn: Bool,
                          isGhost: Bool) -> some View {
        ZStack {
            Circle()
                .fill(Color(red: 1.0, green: 0.9, blue: 0.4))
                .scaleEffect(glowScale(for: config.id))
                .opacity(glowOpacity(for: config.id))
                .blur(radius: 8)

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
            in: tileNamespace,
            isSource: !isGhost
        )
        .contentShape(Circle())
        .onTapGesture {
            guard !isEditingOverview else { return }
            toggleTile(config, light: light)
        }
    }

    @ViewBuilder
    private func tileLabel(for config: LightConfig,
                           light: Binding<LightUIState>,
                           isOn: Bool) -> some View {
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
    }

    /// Liquid-Glass resize control shown in the tile's top-right while editing.
    @ViewBuilder
    private func resizeButton(for config: LightConfig) -> some View {
        Button {
            impact(.light)
            // Lower damping gives the slight overshoot — the icon "jumps up" and
            // settles, the label slides down — like Apple Home's resize.
            withAnimation(.spring(response: 0.42, dampingFraction: 0.66)) {
                if largeTiles.contains(config.id) {
                    largeTiles.remove(config.id)
                } else {
                    largeTiles.insert(config.id)
                }
            }
        } label: {
            Image(systemName: largeTiles.contains(config.id)
                  ? "arrow.down.right.and.arrow.up.left"
                  : "arrow.up.left.and.arrow.down.right")
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(.white)
                .frame(width: 30, height: 30)
                .background(.ultraThinMaterial, in: Circle())
                .overlay(
                    Circle().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
                )
                .shadow(color: Color.black.opacity(0.30), radius: 4, x: 0, y: 1)
        }
        .buttonStyle(.plain)
    }

    /// Optimistic toggle from a grid tile: haptic + glow/pop animation, then the
    /// network call. Centralised so the icon tap and the whole-tile tap (for
    /// non-dimmable lights) behave identically.
    private func toggleTile(_ config: LightConfig, light: Binding<LightUIState>) {
        let willBeOn = !(light.wrappedValue.state == "on")
        impact(.light)
        runTileOnOffAnimation(for: config.id, isOnNow: willBeOn)
        Task {
            await toggleLight(entityId: config.id,
                              light: light,
                              usesWorkingFlag: config.usesWorkingFlag)
        }
    }

    @ViewBuilder
    private var glassNavMenu: some View {
        let iconColor = Color.white.opacity(0.82)

        HStack(spacing: 14) {
            Image(systemName: "plus")
                .contentShape(Rectangle())
                .onTapGesture {
                    impact(.light)
                }

            HStack(spacing: 4) {
                Circle().frame(width: 4, height: 4)
                Circle().frame(width: 4, height: 4)
                Circle().frame(width: 4, height: 4)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                impact(.light)
                withAnimation(.easeInOut(duration: 0.16)) {
                    isEditingOverview.toggle()
                }
            }
        }
        .foregroundStyle(iconColor)
        .font(.system(size: 15, weight: .semibold))
        .padding(.horizontal, 18)
        .padding(.vertical, 9)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .opacity(isShowingDetail ? 0 : 1)
        .allowsHitTesting(!isShowingDetail)
        .animation(.easeOut(duration: 0.16), value: isShowingDetail)
    }

    @ViewBuilder
    private var detailSheet: some View {
        if isShowingDetail {
            ZStack {
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .ignoresSafeArea()
                    .onTapGesture {
                        if isShowingColorBrowser {
                            impact(.light)
                            withAnimation(.spring(response: 0.60, dampingFraction: 0.9)) {
                                isShowingColorBrowser = false
                                colorSheetOffset = 0
                            }
                        } else {
                            closeDetail()
                        }
                    }

                let currentLight = lights[activeEntityId] ?? LightUIState()
                let isLightOnState: Bool = (currentLight.state == "on")

                let _: Int = {
                    if !isLightOnState {
                        return 0
                    }
                    return currentLight.brightnessPercent ?? 100
                }()

                let sliderFraction = max(0.0, min(1.0, visualBrightnessFraction))
                let uiBrightnessPercent = Int((sliderFraction * 100.0).rounded())
                let isOnNow: Bool = uiBrightnessPercent > 0

                let computedFillFraction: Double = {
                    if sliderFraction <= 0.0 { return 0.0 }
                    return max(0.02, sliderFraction)
                }()

                let verticalGap: CGFloat = 32

                VStack(spacing: 0) {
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
                                    // While dragging, the fill tracks the finger 1:1 (no
                                    // animation) so it never lags behind. On release it
                                    // springs to the settled value.
                                    .animation(
                                        isDraggingBrightness
                                            ? nil
                                            : .spring(response: 0.30, dampingFraction: 0.82),
                                        value: computedFillFraction
                                    )
                                    .clipShape(RoundedRectangle(cornerRadius: 32, style: .continuous))
                                }
                            )
                            .scaleEffect(
                                y: 1.0 + abs(brightnessOvershoot),
                                anchor: brightnessOvershoot >= 0 ? .bottom : .top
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
                            in: tileNamespace,
                            isSource: isShowingDetail
                        )
                        .padding(.bottom, 24)
                    }
                    .matchedGeometryEffect(
                        id: cardGeometryId(for: activeEntityId),
                        in: tileNamespace,
                        isSource: isShowingDetail
                    )
                    .frame(width: 120, height: 340)
                    .shadow(color: Color.black.opacity(0.35), radius: 22, x: 0, y: 10)
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                // FIX 2: Call the extracted function
                                handleBrightnessDrag(value)
                            }
                            .onEnded { value in
                                // FIX 2: Call the extracted function
                                handleBrightnessDragEnd(value)
                            }
                    )

                    Spacer().frame(height: verticalGap)

                    HStack(spacing: 24) {
                        ZStack {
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

                            if isAdaptiveLightingOn(for: activeEntityId) {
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
                                isShowingColorBrowser = true
                            }
                        }
                    }
                    .opacity(isColorButtonVisible ? 1 : 0)

                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 24)
                .padding(.top, 140)
                .padding(.bottom, 40)
                .zIndex(1)

                if isShowingColorBrowser {
                    VStack {
                        Spacer()

                        VStack(spacing: 16) {
                            Capsule()
                                .fill(Color.white.opacity(0.4))
                                .frame(width: 40, height: 4)
                                .padding(.top, 8)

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
                    .offset(y: colorSheetOffset)
                    .gesture(
                        DragGesture()
                            .onChanged { value in
                                let translation = value.translation.height
                                if translation > 0 {
                                    colorSheetOffset = translation
                                }
                            }
                            .onEnded { value in
                                let translation = value.translation.height

                                if translation > 80 {
                                    impact(.light)

                                    withAnimation(.spring(response: 0.60, dampingFraction: 0.9)) {
                                        isShowingColorBrowser = false
                                        colorSheetOffset = 0
                                    }
                                } else {
                                    withAnimation(.spring(response: 0.60, dampingFraction: 0.9)) {
                                        colorSheetOffset = 0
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

    // --- LOGIC FUNCTIONS ---
    
    // FIX 2: Extracted logic to satisfy the calls
    private func handleBrightnessDrag(_ value: DragGesture.Value) {
        let currentLight = lights[activeEntityId] ?? LightUIState()
        let isLightOnState: Bool = (currentLight.state == "on")

        let effectiveBrightnessForDrag: Int = {
            if !isLightOnState { return 0 }
            return currentLight.brightnessPercent ?? 100
        }()

        if !isDraggingBrightness {
            isDraggingBrightness = true
            dragStartBrightness = effectiveBrightnessForDrag
        }

        let delta = -Double(value.translation.height) / 3.0
        let rawPct = Double(dragStartBrightness) + delta

        var overshoot: CGFloat = 0.0
        let overshootLimit: CGFloat = 0.02
        let deadZone: Double = 3.0

        if rawPct < -deadZone {
            let amount = rawPct
            overshoot = max(-overshootLimit, CGFloat(amount / 250.0))
        } else if rawPct > 100 + deadZone {
            let amount = rawPct - 100
            overshoot = min(overshootLimit, CGFloat(amount / 250.0))
        } else {
            overshoot = 0.0
        }
        brightnessOvershoot = overshoot

        let clampedDouble = min(100, max(0, rawPct))
        let newPctInt = Int(clampedDouble.rounded())

        let previousPct: Int
        if let state = lights[activeEntityId] {
            previousPct = state.brightnessPercent ?? dragStartBrightness
        } else {
            previousPct = dragStartBrightness
        }

        if lights[activeEntityId] == nil {
            lights[activeEntityId] = LightUIState()
        }
        lights[activeEntityId]?.brightnessPercent = newPctInt

        visualBrightnessFraction = newPctInt <= 0 ? 0.0 : clampedDouble / 100.0

        // Tactile ticks at both extremes, like Apple Home: a firm tap when the
        // light snaps off at the bottom, a light tap when it reaches full.
        if newPctInt == 0 && previousPct > 0 {
            impact(.rigid)
        } else if newPctInt >= 100 && previousPct < 100 {
            impact(.light)
        }

        lastLocalBrightnessChangeTime = Date()

        if newPctInt > 0 {
            liveUpdateBrightness(newPctInt)
        }
    }

    // FIX 2: Extracted logic
    private func handleBrightnessDragEnd(_ value: DragGesture.Value) {
        isDraggingBrightness = false

        withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) {
            brightnessOvershoot = 0.0
        }

        let finalPct: Int
        if let state = lights[activeEntityId], let pct = state.brightnessPercent {
            finalPct = pct
        } else {
            let currentLight = lights[activeEntityId] ?? LightUIState()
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

    private func openDetail(for entityId: String) {
        if let state = lights[entityId], state.supportsBrightness == false {
            return
        }
        impact(.rigid)
        // Set the active id + sync the slider BEFORE the animated transaction so
        // the matchedGeometry ids and the brightness fill are correct on frame 0
        // of the morph.
        activeEntityId = entityId
        syncSliderToActiveLight()
        withAnimation(.spring(response: 0.44, dampingFraction: 0.82)) {
            isShowingDetail = true
        }
        // Reveal the colour control just after the card settles, so it doesn't
        // pop in mid-morph.
        withAnimation(.easeOut(duration: 0.28).delay(0.14)) {
            isColorButtonVisible = true
        }
    }

    private func closeDetail() {
        impact(.light)
        isDraggingBrightness = false
        withAnimation(.spring(response: 0.5, dampingFraction: 0.7)) {
            brightnessOvershoot = 0.0
        }
        withAnimation(.spring(response: 0.44, dampingFraction: 0.86)) {
            isShowingDetail = false
            isColorButtonVisible = false
        }
    }

    private func syncSliderToActiveLight() {
        let light = lights[activeEntityId] ?? LightUIState()
        let frac = uiBrightnessFraction(for: light)
        visualBrightnessFraction = frac
        brightnessOvershoot = 0.0
    }

    private func uiBrightnessFraction(for light: LightUIState) -> Double {
        guard light.state == "on" else { return 0.0 }
        guard let pct = light.brightnessPercent, pct > 0 else { return 0.0 }
        return max(0.02, min(1.0, Double(pct) / 100.0))
    }

    private func liveUpdateBrightness(_ pct: Int) {
        let clamped = max(0, min(100, pct))
        if clamped == 0 { return }
        let now = Date()
        let minInterval: TimeInterval = 0.04
        if now.timeIntervalSince(lastBrightnessSendTime) < minInterval { return }
        if let last = lastSentBrightnessPct, abs(last - clamped) < 1 { return }

        lastSentBrightnessPct = clamped
        lastBrightnessSendTime = now
        ignoreRemoteBrightnessUntil = now.addingTimeInterval(0.4)

        Task {
            await sendBrightnessToHA(clamped)
        }
    }

    private func sendBrightnessToHA(_ clamped: Int) async {
        do {
            let http = try await callLightService(
                "turn_on",
                entityId: activeEntityId,
                payload: ["brightness_pct": clamped]
            )
            if !(200..<300).contains(http.statusCode) {
                await MainActor.run { statusMessage = "Brightness error \(http.statusCode)" }
            }
        } catch {
            await MainActor.run { statusMessage = "Brightness failed: \(error.localizedDescription)" }
        }
    }

    private func setBrightness(_ pct: Int) async {
        let clamped = max(0, min(100, pct))
        if clamped == 0 {
            await turnOffFromSlider()
            return
        }
        await MainActor.run {
            withAnimation(.spring(response: 0.22, dampingFraction: 0.9)) {
                var state = lights[activeEntityId] ?? LightUIState()
                state.brightnessPercent = clamped
                state.state = "on"
                lights[activeEntityId] = state
                visualBrightnessFraction = max(0.02, min(1.0, Double(clamped) / 100.0))
            }
            let now = Date()
            lastLocalBrightnessChangeTime = now
            ignoreRemoteBrightnessUntil = now.addingTimeInterval(0.4)
        }
        await sendBrightnessToHA(clamped)
    }

    private func turnOffFromSlider() async {
        await MainActor.run {
            withAnimation(.spring(response: 0.22, dampingFraction: 0.9)) {
                var state = lights[activeEntityId] ?? LightUIState()
                state.state = "off"
                state.brightnessPercent = 0
                lights[activeEntityId] = state
                visualBrightnessFraction = 0.0
            }
            let now = Date()
            lastLocalBrightnessChangeTime = now
            ignoreRemoteBrightnessUntil = now.addingTimeInterval(0.4)
        }
        do {
            let http = try await callLightService("turn_off", entityId: activeEntityId)
            if !(200..<300).contains(http.statusCode) {
                await MainActor.run {
                    statusMessage = "Turn off error \(http.statusCode)"
                }
            }
        } catch {
            await MainActor.run {
                statusMessage = "Turn off failed: \(error.localizedDescription)"
            }
        }
    }

    private func toggleLight(entityId: String, light: Binding<LightUIState>, usesWorkingFlag: Bool) async {
        let assumedCurrent = light.wrappedValue.state ?? "off"
        let newState = (assumedCurrent == "on") ? "off" : "on"
        let previousState = light.wrappedValue.state

        await MainActor.run {
            if usesWorkingFlag { isWorking = true }
            light.wrappedValue.state = newState
            if light.wrappedValue.supportsBrightness, newState == "on", (light.wrappedValue.brightnessPercent == nil || light.wrappedValue.brightnessPercent == 0) {
                light.wrappedValue.brightnessPercent = 100
            }
            ignoreRemoteStateUntil[entityId] = Date().addingTimeInterval(0.3)
        }

        let service = (newState == "on") ? "turn_on" : "turn_off"
        do {
            let http = try await callLightService(service, entityId: entityId)
            if !(200..<300).contains(http.statusCode) {
                await MainActor.run {
                    statusMessage = "Toggle error \(http.statusCode)"
                    light.wrappedValue.state = previousState
                    if usesWorkingFlag { isWorking = false }
                }
            } else {
                await MainActor.run {
                    if usesWorkingFlag { isWorking = false }
                }
            }
        } catch {
            await MainActor.run {
                statusMessage = "Toggle failed: \(error.localizedDescription)"
                light.wrappedValue.state = previousState
                if usesWorkingFlag { isWorking = false }
            }
        }
    }

    private func fetchLightState(entityId: String) async {
        guard let url = URL(string: haBaseURLString + "/api/states/\(entityId)") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(haToken)", forHTTPHeaderField: "Authorization")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else {
                let code = (response as? HTTPURLResponse)?.statusCode
                await MainActor.run {
                    statusMessage = code.map { "Home Assistant error \($0)" } ?? "Invalid response"
                }
                return
            }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            let state = json["state"] as? String ?? "unknown"
            let attrs = json["attributes"] as? [String: Any]
            let name = attrs?["friendly_name"] as? String

            var brightnessPct: Int? = nil
            if let b = attrs?["brightness"] as? Double {
                brightnessPct = Int((b / 255.0 * 100.0).rounded())
            }

            var supportsBrightness = false
            if attrs?["brightness"] != nil {
                supportsBrightness = true
            }

            var newColor: Color? = nil
            if let rgb = attrs?["rgb_color"] as? [Any], rgb.count == 3 {
                if let r = rgb[0] as? Double, let g = rgb[1] as? Double, let b = rgb[2] as? Double {
                    newColor = Color(red: r/255.0, green: g/255.0, blue: b/255.0)
                }
            }

            await MainActor.run {
                var updated = lights[entityId] ?? LightUIState()
                updated.state = state
                if let n = name { updated.name = n }
                updated.brightnessPercent = brightnessPct
                updated.supportsBrightness = supportsBrightness
                if let c = newColor { updated.color = c }
                lights[entityId] = updated
            }
        } catch {
            print("Error fetching state:", error)
        }
    }

    private func callLightService(_ service: String, entityId: String, payload: [String: Any] = [:]) async throws -> HTTPURLResponse {
        guard let url = URL(string: haBaseURLString + "/api/services/light/\(service)") else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(haToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body = payload
        body["entity_id"] = entityId
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (_, response) = try await URLSession.shared.data(for: request)
        return response as! HTTPURLResponse
    }

    private func testHAConnection() async {
        guard let url = URL(string: haBaseURLString + "/api/") else {
            await MainActor.run { statusMessage = "Invalid server address" }
            return
        }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(haToken)", forHTTPHeaderField: "Authorization")

        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                await MainActor.run { statusMessage = "Invalid response" }
                return
            }

            await MainActor.run {
                statusMessage = (200..<300).contains(http.statusCode)
                    ? "Connected"
                    : "Connection failed (\(http.statusCode))"
            }
        } catch {
            await MainActor.run {
                statusMessage = "Offline"
            }
        }
    }
    private func fetchTestLightState() async { await fetchLightState(entityId: testEntityId) }
    private func fetchMushroomState() async { await fetchLightState(entityId: mushroomEntityId) }
    private func fetchDonutState() async { await fetchLightState(entityId: donutEntityId) }
    private func fetchAdaptiveLightingStates() async { }
    private func updateAdaptiveLighting(from switchId: String, state: String, attributes: [String: Any]?) {}

    private var activeLightColorBinding: Binding<Color> {
        Binding(
            get: { lights[activeEntityId]?.color ?? Color(red: 1.0, green: 0.78, blue: 0.0) },
            set: { lights[activeEntityId]?.color = $0 }
        )
    }

    private var activeTempFractionBinding: Binding<Double> {
        Binding(
            get: { lights[activeEntityId]?.tempFraction ?? 0.5 },
            set: { lights[activeEntityId]?.tempFraction = $0 }
        )
    }

    private func isAdaptiveLightingOn(for entityId: String) -> Bool {
        adaptiveLightingEnabled[entityId] ?? false
    }

    private func iconId(for entityId: String) -> String { "lightIcon_\(entityId)" }
    private func cardGeometryId(for entityId: String) -> String { "lightCard_\(entityId)" }
    private var activeIconId: String { iconId(for: activeEntityId) }

    private func tileFillColor(for entityId: String, isOn: Bool) -> Color {
        // The expanded tile is now rendered as a clear placeholder (see
        // lightTile), so the detail card owns the visuals during the morph and
        // this only needs to describe the resting grid appearance.
        isOn ? Color.white : Color.black.opacity(0.28)
    }

    private func lightSubtitle(for light: LightUIState) -> String {
        guard let state = light.state else { return "Loading…" }
        if state == "on" {
            if light.supportsBrightness, let pct = light.brightnessPercent {
                return "\(pct)%"
            }
            return "On"
        } else {
            return "Off"
        }
    }

    private func circleScale(for entityId: String) -> CGFloat { tileCircleScale[entityId] ?? 1.0 }
    private func glowOpacity(for entityId: String) -> Double { tileGlowOpacity[entityId] ?? 0.0 }
    
    // FIX 3: Removed duplicate glowScale(for:)
    private func glowScale(for entityId: String) -> CGFloat { tileGlowScale[entityId] ?? 1.0 }

    private func fraction(forMired mired: Int, in light: LightUIState) -> Double { 0.5 } // Placeholder
    private func mired(fromFraction fraction: Double, in light: LightUIState) -> Int { 300 } // Placeholder
    private func throttledColorTempUpdate(_ mired: Int) {}
    private func throttledColorUpdate(_ newColor: Color) {}
    private func sendColorToHA(_ color: Color) async {}
    private func sendColorTemperatureToHA(_ mired: Int) async {}
    /// Springy feedback when a tile is toggled: the icon disk "pops" and, when
    /// switching on, a soft glow blooms outward and fades.
    private func runTileOnOffAnimation(for entityId: String, isOnNow: Bool) {
        // Pop the icon disk out and let it spring back.
        withAnimation(.spring(response: 0.26, dampingFraction: 0.55)) {
            tileCircleScale[entityId] = 1.16
        }
        withAnimation(.spring(response: 0.45, dampingFraction: 0.72).delay(0.11)) {
            tileCircleScale[entityId] = 1.0
        }

        if isOnNow {
            // Reset the glow small + bright, then bloom it outward as it fades.
            tileGlowScale[entityId] = 0.7
            tileGlowOpacity[entityId] = 0.85
            withAnimation(.easeOut(duration: 0.55)) {
                tileGlowScale[entityId] = 1.9
                tileGlowOpacity[entityId] = 0.0
            }
        } else {
            withAnimation(.easeOut(duration: 0.25)) {
                tileGlowOpacity[entityId] = 0.0
            }
        }
    }
}
