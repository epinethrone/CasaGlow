import SwiftUI
import Combine
import UIKit
import UniformTypeIdentifiers
import AudioToolbox
import CoreImage

/// A single authenticated artwork fetch feeds both the visible cover and its
/// atmosphere color. The small in-memory cache prevents repeated image decode
/// and Core Image work as a media tile opens, closes, or receives HA updates.
private final class CachedMediaArtwork: NSObject {
    let image: UIImage
    let atmosphereColor: UIColor

    init(image: UIImage, atmosphereColor: UIColor) {
        self.image = image
        self.atmosphereColor = atmosphereColor
    }
}

@MainActor
private enum MediaArtworkCache {
    static let shared: NSCache<NSURL, CachedMediaArtwork> = {
        let cache = NSCache<NSURL, CachedMediaArtwork>()
        cache.totalCostLimit = 48 * 1_024 * 1_024
        cache.countLimit = 24
        return cache
    }()
    private static let context = CIContext(options: [.cacheIntermediates: false])

    static func artwork(for url: URL) async -> CachedMediaArtwork? {
        if let cached = shared.object(forKey: url as NSURL) {
            return cached
        }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(CasaSecrets.haToken)", forHTTPHeaderField: "Authorization")
        request.cachePolicy = .returnCacheDataElseLoad

        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse).map({ 200..<300 ~= $0.statusCode }) ?? true,
              let image = UIImage(data: data)
        else { return nil }

        let result = CachedMediaArtwork(
            image: image,
            atmosphereColor: atmosphereColor(from: data)
        )
        shared.setObject(result, forKey: url as NSURL, cost: data.count)
        return result
    }

    private static func atmosphereColor(from data: Data) -> UIColor {
        guard let input = CIImage(data: data), !input.extent.isEmpty,
              let filter = CIFilter(name: "CIAreaAverage")
        else { return UIColor(red: 0.20, green: 0.16, blue: 0.31, alpha: 1) }

        filter.setValue(input, forKey: kCIInputImageKey)
        filter.setValue(CIVector(cgRect: input.extent), forKey: kCIInputExtentKey)
        guard let output = filter.outputImage else {
            return UIColor(red: 0.20, green: 0.16, blue: 0.31, alpha: 1)
        }

        var pixel = [UInt8](repeating: 0, count: 4)
        context.render(
            output,
            toBitmap: &pixel,
            rowBytes: 4,
            bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
            format: .RGBA8,
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )

        let raw = UIColor(
            red: CGFloat(pixel[0]) / 255,
            green: CGFloat(pixel[1]) / 255,
            blue: CGFloat(pixel[2]) / 255,
            alpha: 1
        )
        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        var alpha: CGFloat = 0
        guard raw.getHue(
            &hue,
            saturation: &saturation,
            brightness: &brightness,
            alpha: &alpha
        ) else { return raw }

        // Artwork averages naturally lose saturation. Restore enough color to
        // feel intentional while keeping the lower controls dark and legible.
        return UIColor(
            hue: hue,
            saturation: min(max(saturation * 1.28, 0.18), 0.82),
            brightness: min(max(brightness * 0.82, 0.20), 0.56),
            alpha: 1
        )
    }
}

/// Edge-to-edge cover artwork that dissolves into a dark, artwork-derived
/// control surface. It intentionally keeps controls outside this view so the
/// content and interaction layers remain independent.
private struct MediaArtworkAtmosphere: View {
    let url: URL
    let artworkHeight: CGFloat

    @State private var artwork: UIImage?
    @State private var atmosphereColor = UIColor(
        red: 0.20,
        green: 0.16,
        blue: 0.31,
        alpha: 1
    )

    var body: some View {
        GeometryReader { geometry in
            let accent = Color(uiColor: atmosphereColor)
            let artworkBoundary = min(
                max(artworkHeight / max(geometry.size.height, 1), 0),
                1
            )

            ZStack(alignment: .top) {
                LinearGradient(
                    stops: [
                        .init(color: accent, location: 0),
                        .init(color: accent, location: artworkBoundary),
                        .init(
                            color: Color(red: 0.075, green: 0.065, blue: 0.11),
                            location: 1
                        )
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )

                Group {
                    if let artwork {
                        ZStack {
                            Image(uiImage: artwork)
                                .resizable()
                                .scaledToFill()
                                .blur(radius: 22)
                                .scaleEffect(1.08)
                                .opacity(0.46)

                            Image(uiImage: artwork)
                                .resizable()
                                .scaledToFit()
                        }
                        .transition(.opacity)
                    } else {
                        Rectangle()
                            .fill(accent.opacity(0.68))
                            .overlay {
                                ProgressView()
                                    .tint(.white.opacity(0.55))
                            }
                    }
                }
                .frame(width: geometry.size.width, height: artworkHeight)
                .clipped()
                .overlay(alignment: .bottom) {
                    LinearGradient(
                        colors: [
                            .clear,
                            accent.opacity(0.22),
                            accent.opacity(0.86),
                            accent
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: min(116, artworkHeight * 0.44))
                }
            }
        }
        .task(id: url) {
            guard let result = await MediaArtworkCache.artwork(for: url) else { return }
            withAnimation(.easeOut(duration: 0.24)) {
                artwork = result.image
                atmosphereColor = result.atmosphereColor
            }
        }
    }
}

/// Bridges SwiftUI to iOS's text-edit menu. Unlike SwiftUI `Menu`, this is
/// the compact contextual command Apple uses for editing actions, so tapping
/// a value presents a local Copy button instead of turning the command into
/// a free-floating Liquid Glass control.
private struct CopyEditMenuPresenter: UIViewRepresentable {
    let value: String

    func makeCoordinator() -> Coordinator {
        Coordinator(value: value)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.backgroundColor = .clear
        view.isAccessibilityElement = false

        let interaction = UIEditMenuInteraction(delegate: context.coordinator)
        view.addInteraction(interaction)

        let tap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.showCopyMenu(_:))
        )
        view.addGestureRecognizer(tap)
        context.coordinator.hostView = view
        context.coordinator.interaction = interaction
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.value = value
    }

    final class Coordinator: NSObject, UIEditMenuInteractionDelegate {
        var value: String
        weak var hostView: UIView?
        weak var interaction: UIEditMenuInteraction?

        init(value: String) {
            self.value = value
        }

        @objc func showCopyMenu(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended,
                  let hostView,
                  let interaction else { return }
            let point = recognizer.location(in: hostView)
            interaction.presentEditMenu(
                with: UIEditMenuConfiguration(
                    identifier: nil,
                    sourcePoint: point
                )
            )
        }

        func editMenuInteraction(
            _ interaction: UIEditMenuInteraction,
            menuFor configuration: UIEditMenuConfiguration,
            suggestedActions: [UIMenuElement]
        ) -> UIMenu? {
            UIMenu(children: [
                UIAction(title: "Copy") { [weak self] _ in
                    guard let self else { return }
                    UIPasteboard.general.string = self.value
                }
            ])
        }
    }
}

private struct AccessoryFramePreferenceKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]

    static func reduce(
        value: inout [String: CGRect],
        nextValue: () -> [String: CGRect]
    ) {
        value.merge(nextValue(), uniquingKeysWith: { _, newest in newest })
    }
}

/// The "Remove Accessory" row's own bounds, as an `Anchor` rather than a
/// resolved `CGRect` — captured once via `.anchorPreference` on the
/// button, then resolved back to a rect through `GeometryProxy`'s own
/// subscript wherever `.overlayPreferenceValue` reads it. Anchors are
/// what makes this position correctly: they carry no coordinate space of
/// their own, so there's no `.global`-vs-local mismatch to get wrong
/// between a button sitting inside a `ScrollView` and an overlay sized
/// to the whole sheet above it — the exact bug a raw `.popover` hit here
/// (it appeared below the button and ran off the bottom of the sheet).
private struct RemoveAccessoryAnchorKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>?

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

private struct AccessoryLabelFrames: Equatable {
    var title: CGRect = .zero
    var subtitle: CGRect = .zero
}

private struct AccessoryLabelFramePreferenceKey: PreferenceKey {
    static var defaultValue: [String: AccessoryLabelFrames] = [:]

    static func reduce(
        value: inout [String: AccessoryLabelFrames],
        nextValue: () -> [String: AccessoryLabelFrames]
    ) {
        for (id, next) in nextValue() {
            var merged = value[id] ?? AccessoryLabelFrames()
            if next.title.width > 0, next.title.height > 0 {
                merged.title = next.title
            }
            if next.subtitle.width > 0, next.subtitle.height > 0 {
                merged.subtitle = next.subtitle
            }
            value[id] = merged
        }
    }
}

private enum AccessoryLabelFrameRole {
    case title
    case subtitle
}

private struct AccessoryLabelFrameReader: ViewModifier {
    let accessoryID: String
    let role: AccessoryLabelFrameRole

    func body(content: Content) -> some View {
        content.background {
            GeometryReader { proxy in
                let frame = proxy.frame(in: .global)
                let frames = role == .title
                    ? AccessoryLabelFrames(title: frame)
                    : AccessoryLabelFrames(subtitle: frame)
                Color.clear.preference(
                    key: AccessoryLabelFramePreferenceKey.self,
                    value: [accessoryID: frames]
                )
            }
        }
    }
}

private struct TitleSizePreferenceKey: PreferenceKey {
    static var defaultValue: CGSize = .zero

    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next != .zero { value = next }
    }
}

/// Reorders a single zone's tile order as the dragged tile passes over
/// another tile's drop target, mirroring `LightDropDelegate`'s pattern but
/// scoped to a per-zone `order` binding instead of one global list.
private struct AccessoryDropDelegate: DropDelegate {
    let itemId: String
    @Binding var draggingId: String?
    @Binding var order: [String]
    let isEditing: Bool

    func dropEntered(info: DropInfo) {
        guard isEditing,
              let current = draggingId,
              current != itemId,
              let fromIndex = order.firstIndex(of: current),
              let toIndex = order.firstIndex(of: itemId)
        else { return }

        order.move(
            fromOffsets: IndexSet(integer: fromIndex),
            toOffset: toIndex > fromIndex ? toIndex + 1 : toIndex
        )
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        draggingId = nil
        return true
    }
}

/// Reorders a single status pill as the dragged pill passes over another
/// pill's drop target, mirroring `AccessoryDropDelegate`'s pattern but
/// scoped to the global `statusPillOrder` binding instead of a per-zone one.
private struct StatusPillDropDelegate: DropDelegate {
    let itemId: String
    @Binding var draggingId: String?
    @Binding var order: [String]
    let isEditing: Bool

    func dropEntered(info: DropInfo) {
        guard isEditing,
              let current = draggingId,
              current != itemId,
              let fromIndex = order.firstIndex(of: current),
              let toIndex = order.firstIndex(of: itemId)
        else { return }

        order.move(
            fromOffsets: IndexSet(integer: fromIndex),
            toOffset: toIndex > fromIndex ? toIndex + 1 : toIndex
        )
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        draggingId = nil
        return true
    }
}

/// Real `Button` styling (not a hand-rolled gesture) so tap recognition
/// correctly participates in the enclosing `ScrollView`'s own gesture
/// arbitration — SwiftUI/UIKit cancels a `Button`'s press the moment the
/// scroll view's pan recognizer wins, which a raw `DragGesture` distance
/// threshold can't reliably replicate (a slow-starting scroll, or a small
/// scroll "catch" mid-deceleration, can have a net translation under any
/// fixed threshold and would still fire as a tap).
///
/// A flat, non-bouncy dim — deliberately *not* a scale-and-spring. This
/// button navigates to the detail screen; it isn't a control being
/// switched on/off, so it shouldn't share the elastic, physical-button
/// feel reserved for `TileIconButtonStyle`. Apple Home draws the same
/// distinction: tapping a tile row to open detail just highlights: the
/// bounce-and-haptic is reserved for the accessory's own toggle icon.
private struct TileBodyButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.92 : 1)
            .brightness(configuration.isPressed ? -0.06 : 0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// Keeps UIKit's feedback engines alive instead of constructing and priming
/// one synchronously in the same main-thread turn that must commit a morph.
/// The first preparation happens while the launch bridge is still covering
/// the dashboard; subsequent impacts immediately prepare the generator for
/// the next interaction.
@MainActor
final class CasaGlowHaptics {
    static let shared = CasaGlowHaptics()

    private let light = UIImpactFeedbackGenerator(style: .light)
    private let soft = UIImpactFeedbackGenerator(style: .soft)
    private let rigid = UIImpactFeedbackGenerator(style: .rigid)

    private init() {}

    func prepareDashboardFeedback() {
        light.prepare()
        soft.prepare()
        rigid.prepare()
    }

    func prepare(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        generator(for: style).prepare()
    }

    /// `prepare()` during the loading screen only keeps the Taptic/haptic
    /// engine warm for a couple of seconds — by the time the user actually
    /// taps something, it has often idled back out, and `impactOccurred()`
    /// silently eats the cost of restarting it. Every call site in this file
    /// fires `impact()` synchronously as the very first line of a tap
    /// handler, immediately before a `withAnimation` that's supposed to
    /// start that same frame — so that restart cost was showing up as a
    /// freeze right before the tap's visible response, at any of them (edit
    /// mode entry, tile resize, opening detail), not just the one call site
    /// this was first diagnosed at. Dispatching here, once, protects every
    /// current and future caller instead of relying on each one to remember
    /// to defer it themselves.
    func impact(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        let generator = generator(for: style)
        DispatchQueue.main.async {
            generator.impactOccurred()
            generator.prepare()
        }
    }

    private func generator(
        for style: UIImpactFeedbackGenerator.FeedbackStyle
    ) -> UIImpactFeedbackGenerator {
        switch style {
        case .light, .medium:
            light
        case .soft, .heavy:
            soft
        case .rigid:
            rigid
        @unknown default:
            light
        }
    }
}

private struct TileIconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(
                configuration.isPressed ? CasaGlowMotion.tileIconPressedScale : 1
            )
            .animation(.spring(duration: 0.34, bounce: 0.30), value: configuration.isPressed)
            .onChange(of: configuration.isPressed) { _, isPressed in
                if isPressed {
                    CasaGlowHaptics.shared.prepare(.rigid)
                }
            }
    }
}

/// The tile card's hit-test region with the bulb icon's circle removed.
///
/// The bulb is a sibling `Button` layered on top of the card `Button`, not
/// nested inside it (nesting one SwiftUI `Button` in another's label doesn't
/// reliably let both respond). Left as two *overlapping* full-bleed hit
/// regions, both buttons install a scroll-aware tap gesture over the same
/// pixels under the bulb, and disambiguating which one owns a touch — while
/// also deciding it isn't the start of a scroll — needs a settling window
/// that a genuinely fast tap can complete before either gesture claims it,
/// so quick taps there did nothing. Punching the bulb's circle out of the
/// card's content shape means every pixel maps to exactly one button, so
/// arbitration resolves immediately.
///
/// The hole position is driven by `smallHeight`/`largeHeight` and the live
/// animated `rect.height` so the hole slides smoothly with the bulb icon
/// during a resize instead of snapping to its final spot on the first frame.
private struct TileCardHitShape: Shape {
    var cornerRadius: CGFloat
    var smallHeight: CGFloat
    var largeHeight: CGFloat
    var bulbSize: CGFloat
    var horizontalInset: CGFloat

    func path(in rect: CGRect) -> Path {
        let card = Path(
            roundedRect: rect,
            cornerRadius: cornerRadius,
            style: .continuous
        )

        let range = max(largeHeight - smallHeight, 1)
        let progress = max(0, min(1, (rect.height - smallHeight) / range))

        let ySmall = rect.midY - bulbSize / 2
        let yLarge = rect.minY + horizontalInset
        let bulbY = ySmall + (yLarge - ySmall) * progress

        let bulbRect = CGRect(
            x: rect.minX + horizontalInset,
            y: bulbY,
            width: bulbSize,
            height: bulbSize
        )
        let hole = Path(ellipseIn: bulbRect)
        return card.subtracting(hole)
    }
}

/// Reaches the enclosing `UIScrollView` and turns off `delaysContentTouches`
/// so a tap on a tile control highlights *immediately* instead of after
/// UIScrollView's ~150 ms scroll-vs-tap settling window — the crisp, instant
/// press feel Apple's own Home grid has. `canCancelContentTouches` is left at
/// its default `true`, so a touch that turns into a scroll still cancels the
/// button press correctly; only the up-front delay is removed.
private struct ScrollTouchDelayDisabler: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let probe = UIView()
        probe.isUserInteractionEnabled = false
        // Superview chain isn't wired up yet inside makeUIView — retry up to
        // 10 times at 50 ms intervals so a timing miss doesn't silently no-op.
        attemptDelayDisable(probe: probe, remaining: 10)
        return probe
    }

    func updateUIView(_ uiView: UIView, context: Context) {}

    private func attemptDelayDisable(probe: UIView, remaining: Int) {
        guard remaining > 0 else { return }
        var ancestor: UIView? = probe
        while let current = ancestor {
            if let scrollView = current as? UIScrollView {
                scrollView.delaysContentTouches = false
                return
            }
            ancestor = current.superview
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50)) { [weak probe] in
            guard let probe else { return }
            attemptDelayDisable(probe: probe, remaining: remaining - 1)
        }
    }
}

/// `.scrollDisabled(_:)` sets `isScrollEnabled = false` declaratively, but
/// that alone doesn't reliably stop a `UIScrollView`'s own pan recognizer
/// from still contesting a touch — normally harmless, but the status pill
/// row scrolls *horizontally* and reordering a pill also drags it
/// *horizontally*, the one place in the app where a reorder gesture's axis
/// exactly matches its enclosing scroll view's own axis. The tile grid
/// doesn't have this problem (it scrolls vertically while tiles reorder
/// within a 2-column row), which is why only the pill row's reorder-drag
/// stops actually moving anything once you start dragging — the scroll
/// view's recognizer wins the same way `ScrollTouchDelayDisabler` (above)
/// fixes for taps. Reaching into the real `UIScrollView` and toggling
/// `isScrollEnabled` directly removes its claim on the touch outright.
private struct HorizontalScrollLock: UIViewRepresentable {
    let isLocked: Bool

    func makeUIView(context: Context) -> UIView {
        let probe = UIView()
        probe.isUserInteractionEnabled = false
        applyLock(from: probe, remaining: 10)
        return probe
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        applyLock(from: uiView, remaining: 10)
    }

    private func applyLock(from probe: UIView, remaining: Int) {
        guard remaining > 0 else { return }
        var ancestor: UIView? = probe
        while let current = ancestor {
            if let scrollView = current as? UIScrollView {
                scrollView.isScrollEnabled = !isLocked
                return
            }
            ancestor = current.superview
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50)) { [weak probe] in
            guard let probe else { return }
            applyLock(from: probe, remaining: remaining - 1)
        }
    }
}

private extension View {
    /// Installs a reorder drag interaction *only* while editing.
    ///
    /// A live `.onDrag` installs a `UIDragInteraction` whose recognizer holds
    /// every touch that lands anywhere in the view in order to decide
    /// lift-vs-tap. Outside of edit mode that permanently suppresses a
    /// sibling `Button`'s pressed state — `configuration.isPressed` never
    /// commits, so no press animation ever runs — even though the tap action
    /// still fires on release. Gating the modifier to edit mode removes the
    /// interaction entirely during normal use so any button underneath (tile
    /// toggle icon, status pill) can animate. Used for both the accessory
    /// grid and the status pill row, which reorder the same way.
    ///
    /// Because `enabled` toggling changes which branch is mounted, apply
    /// this BEFORE `JiggleModifier` in the chain (i.e. `JiggleModifier`
    /// should be the outermost/last modifier) — anything placed *inside*
    /// this conditional loses its identity and resets its own `@State`
    /// every time edit mode toggles, which is exactly what broke
    /// `JiggleModifier`'s spring-to-rest exit animation when the order was
    /// reversed.
    @ViewBuilder
    func reorderDrag(
        enabled: Bool,
        provider: @escaping () -> NSItemProvider
    ) -> some View {
        if enabled {
            onDrag(provider)
        } else {
            self
        }
    }

    /// Installs a drop interaction only while overview editing is active.
    /// Keeping the delegate behind a closure is intentional: it avoids even
    /// constructing per-tile drop delegates during normal dashboard use.
    /// Apply this before `JiggleModifier`, just like `reorderDrag`, so the
    /// jiggle modifier remains the stable outer view across edit-mode changes
    /// and can preserve its spring-to-rest state on exit.
    @ViewBuilder
    func reorderDrop<Delegate: DropDelegate>(
        enabled: Bool,
        of supportedTypes: [UTType],
        delegate: () -> Delegate
    ) -> some View {
        if enabled {
            onDrop(of: supportedTypes, delegate: delegate())
        } else {
            self
        }
    }
}

/// Single source of truth for linear interpolation — previously hand‑copied
/// 4 times across `ContinuousAccessoryLabel`, `ContinuousTileLabel`,
/// `CasaGlowDashboardView.interpolate`, and `CGRect.interpolated`.
private func lerp(from start: CGFloat, to end: CGFloat, progress p: CGFloat) -> CGFloat {
    start + (end - start) * p
}

/// Shared spin physics for one accessory. The same fan can be rendered by
/// up to three independent views at once — the grid tile (never unmounted,
/// just hidden behind the detail overlay), the live detail overlay, and the
/// closing/departing overlay — and each used to own its own private
/// angle/velocity `@State`. Every structural handoff between them (e.g. the
/// live overlay unmounting into a freshly-mounted departing overlay when you
/// close the detail screen) reset a brand-new instance to angle 0, so the
/// icon visibly snapped to a standstill and re-wound mid-transition. Reading
/// and writing one shared object instead means whichever view is on screen
/// always shows the same continuously-integrated angle, so a structural
/// swap between renderers is invisible.
@MainActor
private final class FanSpinPhase {
    private(set) var angle: Double = 0
    private(set) var velocity: Double = 0
    private var lastTimestamp: Date?

    /// ~1.3 revolutions/sec at full speed.
    private static let maxVelocity: Double = 2 * .pi * 1.3
    /// Higher = the motor "catches" faster. This value gives a wind-up/
    /// coast-down over a few hundred ms, not an instant snap.
    private static let accelRate: Double = 2.4

    var isCoasting: Bool { abs(velocity) >= 0.01 }

    /// Advances the shared physics to `now` and returns the current angle.
    /// Whichever `FanSpin` instance's `TimelineView` ticks first for a given
    /// frame does the integration; any others rendering the same frame see
    /// `dt == 0` and just read the same angle back — this is what makes a
    /// same-frame handoff between renderers rotation-continuous instead of
    /// each integrating (and diverging) independently.
    func advance(to now: Date, isSpinning: Bool) -> Double {
        guard let last = lastTimestamp else {
            lastTimestamp = now
            return angle
        }
        let dt = now.timeIntervalSince(last)
        guard dt > 0 else { return angle }
        lastTimestamp = now

        // Clamp dt so a pause (e.g. the tile scrolling off-screen and the
        // TimelineView suspending) doesn't integrate one huge catch-up step.
        let step = min(dt, 1.0 / 20)
        let target = isSpinning ? Self.maxVelocity : 0
        velocity += (target - velocity) * min(1, step * Self.accelRate)
        angle += velocity * step
        if !isSpinning && abs(velocity) < 0.01 { velocity = 0 }
        return angle
    }
}

/// Stable per-accessory storage for `FanSpinPhase`. Deliberately not
/// `@Published` — this exists purely so SwiftUI keeps one dictionary alive
/// across renders, not to trigger view updates; the phases themselves are
/// read directly inside each `FanSpin`'s own `TimelineView` tick.
@MainActor
private final class FanSpinPhaseStore: ObservableObject {
    private var phases: [String: FanSpinPhase] = [:]

    func phase(for id: String) -> FanSpinPhase {
        if let existing = phases[id] { return existing }
        let phase = FanSpinPhase()
        phases[id] = phase
        return phase
    }
}

/// Physically spins its content instead of snapping a fan icon to full
/// speed the instant it's toggled — angular *velocity* eases toward a
/// target (max when on, zero when off), so it visibly winds up and coasts
/// to a stop like a real motor, matching Apple Home's own fan tile.
/// `withAnimation`/`Animation.repeatForever` can't produce this: they
/// interpolate a single property between two fixed values, not a
/// continuously-integrated rate, so the spin would start/stop at constant
/// speed instead of accelerating.
private struct FanSpin: ViewModifier {
    let isSpinning: Bool
    let phase: FanSpinPhase

    @State private var isAnimating = false

    func body(content: Content) -> some View {
        Group {
            if isAnimating {
                TimelineView(.animation) { context in
                    content
                        .rotationEffect(.radians(phase.advance(to: context.date, isSpinning: isSpinning)))
                        .onChange(of: context.date) { _, _ in
                            if !isSpinning && !phase.isCoasting {
                                isAnimating = false
                            }
                        }
                }
            } else {
                content
                    .rotationEffect(.radians(phase.angle))
            }
        }
        .onAppear {
            // Adopt a phase that's already moving — e.g. this overlay
            // mounting mid-close while the hidden tile's own instance is
            // still ticking it.
            if isSpinning || phase.isCoasting { isAnimating = true }
        }
        .onChange(of: isSpinning) { _, spinning in
            if spinning { isAnimating = true }
        }
    }
}

private extension View {
    /// Non-fan glyphs stay as the original view, so they never allocate a
    /// `FanSpin` modifier or mount its animation machinery. Fan callers pass
    /// the stable shared phase from `FanSpinPhaseStore`, preserving rotation
    /// continuity across tile/detail/departing morph renderers.
    @ViewBuilder
    func fanSpinIfNeeded(isSpinning: Bool, phase: FanSpinPhase?) -> some View {
        if let phase {
            modifier(FanSpin(isSpinning: isSpinning, phase: phase))
        } else {
            self
        }
    }
}

struct CasaGlowDashboardView: View {
    private enum StatusPillKind: String, CaseIterable, Identifiable {
        case lights
        case climate
        case security
        case speakersAndTVs

        var id: String { rawValue }

        /// Large-title text for this pill's own full-screen chip detail —
        /// see `chipContent`. Every kind needs one regardless of whether it
        /// currently opens anything (`opensChipDetail`), so adding a new
        /// interactive chip later is just flipping that flag on, not also
        /// wiring up a title.
        var title: String {
            switch self {
            case .lights: "Lights"
            case .climate: "Climate"
            case .security: "Security"
            case .speakersAndTVs: "Speakers & TVs"
            }
        }

        /// Whether tapping this pill opens the shared full-screen chip
        /// detail (title collapse, pill-row lift, background scale-down,
        /// tap-outside-dismiss — see `openChip`/`chipContent`). `.climate`,
        /// `.lights`, `.security`, and `.speakersAndTVs` do; flipping this
        /// on for another kind is the entire wiring needed to give it the
        /// same treatment, once `chipTopContent`/`chipEntityContent` also
        /// have a case for it.
        var opensChipDetail: Bool {
            self == .climate || self == .lights || self == .security || self == .speakersAndTVs
        }
    }

    private enum RootSection: String, CaseIterable, Identifiable {
        case home
        case automations

        var id: Self { self }

        var title: String {
            switch self {
            case .home: "Home"
            case .automations: "Automations"
            }
        }

        var symbol: String {
            switch self {
            case .home: "house.fill"
            case .automations: "bolt.horizontal.circle.fill"
            }
        }
    }

    private struct ColorPreset: Identifiable {
        let id: String
        let name: String
        let color: Color
        let kelvin: Int?

        init(id: String, name: String, color: Color, kelvin: Int? = nil) {
            self.id = id
            self.name = name
            self.color = color
            self.kelvin = kelvin
        }
    }

    /// A dismissed detail keeps its own geometry until its return animation
    /// finishes. This lets a newly selected tile begin expanding immediately
    /// instead of waiting for the previous tile's completion callback.
    private struct DepartingDetail: Identifiable {
        let id = UUID()
        let accessory: SmartAccessory
        let sourceFrame: CGRect
        let sourceLabelFrames: AccessoryLabelFrames
        /// Scroll position at the instant dismissal began, in whichever
        /// surface's coordinate space the tile was tapped from. The
        /// dashboard is interactive again during a dashboard-opened detail's
        /// return morph, so its source geometry must follow any subsequent
        /// finger-driven scroll instead of remaining pinned to the screen —
        /// and the same is true of an open chip's own scroll once a
        /// chip-opened detail starts departing (the chip becomes
        /// hit-testable again the instant `selectedAccessory` clears, before
        /// the departing card has finished animating away). Using the wrong
        /// surface's offset here would compensate the departing frame by a
        /// scroll delta that has nothing to do with where the tile actually
        /// is.
        let sourceScrollOffset: CGFloat
        /// Which chip's detail screen this tile was tapped from, if any —
        /// `nil` means it was tapped directly on the dashboard grid.
        let sourceChipKind: StatusPillKind?
        let brightness: Double
        let bulbIllumination: Double
        let bulbGlow: Double
        var progress: CGFloat
    }

    /// Singular, not an array like `DepartingDetail` — there is exactly one
    /// pill open at a time, not many tiles, so at most one departing
    /// snapshot can ever exist at a time. No source frame to carry: unlike
    /// the tile-detail system, a chip's overlay never grows a card from the
    /// pill's rect (see `chipMorphOverlay`), so there's no geometry here to
    /// compensate for scroll drift during — just a fade.
    private struct DepartingChip {
        let kind: StatusPillKind
        var progress: CGFloat
    }

    /// An arm/disarm call waiting on a code from `alarmKeypadSheet`.
    /// `target` is the HA state name being requested ("armed_home"/
    /// "armed_away"/"armed_night"/"disarmed").
    private struct PendingAlarmAction: Identifiable {
        let id = UUID()
        let accessory: SmartAccessory
        let target: String
    }

    /// The "classic Apple" breathing fade for security's pending/arming
    /// feedback (status text + selection capsule fill) — opacity oscillates
    /// between ~45% and full, never fully out. Computed as a pure function
    /// of wall-clock time via `TimelineView` rather than a toggled `@State`
    /// wrapped in `.repeatForever`: that approach was tried first and
    /// froze whenever the reader view remounted mid-animation (e.g.
    /// closing the accessory detail and reopening it while still arming)
    /// — a `repeatForever` transaction only keeps animating views that
    /// were already mounted when it was declared, so a fresh
    /// `alarmModePill` instance just read the frozen instantaneous value
    /// with no transaction to interpolate through. Deriving straight from
    /// `context.date` sidesteps that: any view that mounts, at any point,
    /// immediately renders the correct phase of the cycle.
    private struct AlarmPulsingOpacity<Content: View>: View {
        let isActive: Bool
        @ViewBuilder let content: (Double) -> Content

        var body: some View {
            if isActive {
                TimelineView(.periodic(from: .now, by: 0.05)) { context in
                    content(Self.opacity(at: context.date))
                }
            } else {
                content(1)
            }
        }

        private static func opacity(at date: Date) -> Double {
            let cycle = 1.8
            let t = date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: cycle)
            let phase = (sin(t / cycle * 2 * .pi) + 1) / 2
            return 0.45 + phase * 0.55
        }
    }

    enum Layout {
        static let pageInset: CGFloat = 20
        static let gridColumnGap: CGFloat = 14
        static let gridRowGap: CGFloat = 10
        static let tileHeight: CGFloat = 68
        static let tileCorner: CGFloat = 26
        static let tileIconSize: CGFloat = 41
        static let tileSymbolSize: CGFloat = 21
        static let tileTitleSize: CGFloat = 16
        static let tileSubtitleSize: CGFloat = 13
        static let detailTitleSize: CGFloat = 28
        static let detailSubtitleSize: CGFloat = 18
        static let detailTitleY: CGFloat = 94
        static let detailSubtitleY: CGFloat = 132
        static let tileHorizontalInset: CGFloat = 10
        static let tileContentGap: CGFloat = 10
        static let dimmerCorner: CGFloat = 36
        static let colorControlSize: CGFloat = 56
        static let statusPillHeight: CGFloat = 44
    }

    /// One persistent title/subtitle hierarchy for the entire tile ↔ detail
    /// journey. Making progress the view's animatable data forces typography,
    /// frame, spacing, color, and position to be evaluated on every rendered
    /// frame instead of creating two independently animated text renderers.
    private struct ContinuousAccessoryLabel: View, Animatable {
        var progress: CGFloat
        let title: String
        let subtitle: String
        let sourceFrame: CGRect
        let sourceLabelFrames: AccessoryLabelFrames
        let containerSize: CGSize
        let sourceIsLarge: Bool
        let sourceIsOn: Bool
        /// Breathing-fade multiplier for the subtitle only, while an
        /// `alarm_control_panel` is mid pending/arming — 1 (no effect) for
        /// every other kind/state. See `AlarmPulsingOpacity`.
        var subtitlePulseOpacity: Double = 1

        var animatableData: CGFloat {
            get { progress }
            set { progress = newValue }
        }

        var body: some View {
            let p = min(max(progress, 0), 1)
            // Geometry must use the exact same normalized presentation value
            // as the morphing tile. A second easing curve makes short and
            // long return paths appear to finish at different times.
            let q = p
            let titleSize = interpolate(
                Layout.tileTitleSize,
                Layout.detailTitleSize,
                q
            )
            let subtitleSize = interpolate(
                Layout.tileSubtitleSize,
                Layout.detailSubtitleSize,
                q
            )
            let sourceTitleFont = roundedFont(
                size: Layout.tileTitleSize,
                weight: .semibold
            )
            let sourceSubtitleFont = roundedFont(
                size: Layout.tileSubtitleSize,
                weight: .regular
            )
            let sourceLeading = sourceFrame.minX
                + Layout.tileHorizontalInset
                + (sourceIsLarge ? 0 : Layout.tileIconSize + Layout.tileContentGap)
            let sourceWidth = max(
                sourceFrame.maxX - Layout.tileHorizontalInset - sourceLeading,
                20
            )
            let targetWidth = max(containerSize.width - 112, 180)
            let fallbackTitleY = sourceIsLarge
                ? sourceFrame.maxY
                    - Layout.tileHorizontalInset
                    - sourceSubtitleFont.lineHeight
                    - sourceTitleFont.lineHeight / 2
                : sourceFrame.midY - sourceSubtitleFont.lineHeight / 2
            let fallbackSubtitleY = sourceIsLarge
                ? sourceFrame.maxY
                    - Layout.tileHorizontalInset
                    - sourceSubtitleFont.lineHeight / 2
                : sourceFrame.midY + sourceTitleFont.lineHeight / 2
            let measuredTitle = sourceLabelFrames.title
            let measuredSubtitle = sourceLabelFrames.subtitle
            let sourceTitleRect = measuredTitle.width > 0
                ? measuredTitle
                : CGRect(
                    x: sourceLeading,
                    y: fallbackTitleY - sourceTitleFont.lineHeight / 2,
                    width: sourceWidth,
                    height: sourceTitleFont.lineHeight
                )
            let sourceSubtitleRect = measuredSubtitle.width > 0
                ? measuredSubtitle
                : CGRect(
                    x: sourceLeading,
                    y: fallbackSubtitleY - sourceSubtitleFont.lineHeight / 2,
                    width: sourceWidth,
                    height: sourceSubtitleFont.lineHeight
                )
            let currentTitleWidth = interpolate(
                sourceTitleRect.width,
                targetWidth,
                q
            )
            // Like the bulb icon, each line now has exactly one geometric
            // path: measured source center → detail center. Width and font
            // can change without injecting a second horizontal translation.
            let currentTitleX = interpolate(
                sourceTitleRect.midX,
                containerSize.width / 2,
                q
            )
            let currentSubtitleWidth = interpolate(
                sourceSubtitleRect.width,
                targetWidth,
                q
            )
            let currentSubtitleX = interpolate(
                sourceSubtitleRect.midX,
                containerSize.width / 2,
                q
            )
            let currentTitleY = interpolate(
                sourceTitleRect.midY,
                Layout.detailTitleY,
                q
            )
            let currentSubtitleY = interpolate(
                sourceSubtitleRect.midY,
                Layout.detailSubtitleY,
                q
            )
            let sourceWhite: CGFloat = sourceIsOn ? 0 : 1
            let titleWhite = interpolate(sourceWhite, 1, q)
            let subtitleWhite = interpolate(sourceWhite, 1, q)
            let titleOpacity = interpolate(0.94, 1, q)
            let sourceSubtitleOpacity: CGFloat = sourceIsOn ? 0.50 : 0.60
            let subtitleOpacity = interpolate(sourceSubtitleOpacity, 0.48, q)

            ZStack(alignment: .topLeading) {
                Text(title)
                    .font(
                        .system(
                            size: titleSize,
                            weight: .semibold
                        )
                    )
                    .foregroundStyle(
                        Color(white: Double(titleWhite))
                            .opacity(Double(titleOpacity))
                    )
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(width: currentTitleWidth, alignment: .center)
                    .position(
                        x: currentTitleX,
                        y: currentTitleY
                    )

                Text(subtitle)
                    .font(
                        .system(
                            size: subtitleSize,
                            weight: .regular
                        )
                    )
                    .foregroundStyle(
                        Color(white: Double(subtitleWhite))
                            .opacity(Double(subtitleOpacity))
                    )
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .contentTransition(.numericText())
                    .opacity(subtitlePulseOpacity)
                    .frame(width: currentSubtitleWidth, alignment: .center)
                    .position(
                        x: currentSubtitleX,
                        y: currentSubtitleY
                    )
            }
            .frame(
                width: containerSize.width,
                height: containerSize.height,
                alignment: .topLeading
            )
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }

        private func interpolate(
            _ from: CGFloat,
            _ to: CGFloat,
            _ progress: CGFloat
        ) -> CGFloat {
            lerp(from: from, to: to, progress: progress)
        }

        private func roundedFont(
            size: CGFloat,
            weight: UIFont.Weight
        ) -> UIFont {
            let base = UIFont.systemFont(ofSize: size, weight: weight)
            guard let descriptor = base.fontDescriptor.withDesign(.rounded) else {
                return base
            }
            return UIFont(descriptor: descriptor, size: size)
        }

    }

    /// The floating accessory icon — a circular "bulb" badge for dimmable
    /// accessories, or a two-position rocker "thumb" for on/off-only ones —
    /// as its own `Animatable` sibling of `ContinuousAccessoryLabel` above,
    /// not nested inside the card `morphingSurface` renders. Two reasons:
    ///
    /// 1. SwiftUI evaluates a plain function's body once per state change
    ///    and animates leaf attributes (`.frame`, `.position`, `.opacity`)
    ///    between the old/new *resolved* values from that one call — it
    ///    does not re-invoke the function with genuinely intermediate
    ///    values. Nonlinear math on progress (the `min(1, …)` glyph
    ///    crossfade sums below) needs real per-frame evaluation to actually
    ///    run, exactly like `ContinuousAccessoryLabel` already needs it for
    ///    text truncation. Wrapping the WHOLE overlay (card included) in an
    ///    `Animatable` reader to fix this was tried and reverted: the
    ///    card's own motion was never broken — it was already correctly
    ///    leaf-attribute-animated — and the wrap replaced that
    ///    battle-tested multi-channel animation with a single point of
    ///    failure, which is what caused the "card and icon fade instead of
    ///    morphing" regression on close.
    /// 2. Once the card goes back to being a plain (non-`Animatable`)
    ///    function, its mid-flight frame is a presentation-only value no
    ///    per-frame body code can read — so the bulb can no longer be
    ///    positioned card-relative without desyncing from the card's own
    ///    springy overshoot. Computing its position straight from
    ///    `morphSourceFrame`/`destinationFrame`, in the same global overlay
    ///    coordinate space `ContinuousAccessoryLabel` already uses,
    ///    sidesteps that entirely.
    private struct ContinuousAccessoryBulb: View, Animatable {
        var progress: CGFloat
        let accessory: SmartAccessory
        let state: LightUIState
        let isOn: Bool
        let isLarge: Bool
        let morphSourceFrame: CGRect
        let destinationFrame: CGRect
        let renderedBrightness: Double
        let renderedOverscroll: CGFloat
        let renderedBulbIllumination: Double
        let renderedBulbGlow: Double
        let containerSize: CGSize
        let fanSpinPhase: FanSpinPhase?
        let bulbIllumination: [String: Double]
        let bulbGlow: [String: Double]
        let onToggle: () -> Void

        var animatableData: CGFloat {
            get { progress }
            set { progress = newValue }
        }

        var body: some View {
            let bulbProgress = min(max(progress, 0), 1)
            let bulbTileAppearance = Double(1 - bulbProgress)
            let bulbDetailAppearance = Double(bulbProgress)
            let tileIsOn = state.state == "on"
            let tileIllumination = bulbIllumination[accessory.id] ?? (tileIsOn ? 1 : 0)
            let tileGlow = bulbGlow[accessory.id] ?? 0
            let tileWhiteOpacity = tileIsOn
                ? max(0.58, min(max(tileIllumination, 0), 1))
                : min(max(tileIllumination, 0), 1)
            let detailWhiteOpacity = min(max(renderedBulbIllumination, 0), 1)
            let amberGlyphOpacity = min(
                1,
                bulbTileAppearance * (1 - tileWhiteOpacity)
                    + bulbDetailAppearance * (1 - detailWhiteOpacity) * 0.47
            )
            let slashOpacity = bulbDetailAppearance * (1 - detailWhiteOpacity)
            let combinedGlow = min(
                1,
                bulbTileAppearance * tileGlow
                    + bulbDetailAppearance * renderedBulbGlow
            )
            let effectiveOverscroll = renderedOverscroll * bulbProgress
            let frame = morphSourceFrame.interpolated(to: destinationFrame, progress: bulbProgress)
            let surfaceHeight = frame.height + abs(effectiveOverscroll)
            let surfaceOffsetY = effectiveOverscroll / 2
            let detailBulbSize: CGFloat = 50
            let renderedBulbSize = lerp(
                from: Layout.tileIconSize,
                to: detailBulbSize,
                progress: bulbProgress
            )
            let renderedGlyphSize = lerp(
                from: Layout.tileSymbolSize,
                to: 27,
                progress: bulbProgress
            )
            let glowOnOpacity = bulbTileAppearance * (tileIsOn ? 1 : 0)
                + bulbDetailAppearance * (isOn ? 1 : 0)
            let bulbSourceX = morphSourceFrame.minX
                + Layout.tileHorizontalInset
                + Layout.tileIconSize / 2
            let bulbSourceY = isLarge
                ? morphSourceFrame.minY
                    + Layout.tileHorizontalInset
                    + Layout.tileIconSize / 2
                : morphSourceFrame.midY
            let bulbGlobalX = lerp(
                from: bulbSourceX,
                to: destinationFrame.midX,
                progress: bulbProgress
            )
            let bulbGlobalY = lerp(
                from: bulbSourceY,
                to: destinationFrame.maxY - destinationFrame.width * 0.382 + 4,
                progress: bulbProgress
            ) + max(effectiveOverscroll, 0)

            let isOnOffOnly = !state.supportsBrightness
            let thumbInset: CGFloat = 8
            let thumbCornerRadius = lerp(
                from: Layout.tileIconSize / 2,
                to: Layout.dimmerCorner - 4,
                progress: bulbProgress
            )
            let destinationThumbWidth = destinationFrame.width - thumbInset * 2
            let destinationThumbHeight = destinationFrame.height * 0.445
            let renderedThumbWidth = lerp(
                from: Layout.tileIconSize,
                to: destinationThumbWidth,
                progress: bulbProgress
            )
            let renderedThumbHeight = lerp(
                from: Layout.tileIconSize,
                to: destinationThumbHeight,
                progress: bulbProgress
            )
            let onThumbCenterY = destinationFrame.minY
                + thumbInset
                + destinationThumbHeight / 2
            let offThumbCenterY = destinationFrame.maxY
                - thumbInset
                - destinationThumbHeight / 2
            let destinationThumbCenterY = lerp(
                from: offThumbCenterY,
                to: onThumbCenterY,
                progress: CGFloat(min(max(renderedBrightness, 0), 1))
            )
            let thumbGlobalX = lerp(
                from: bulbSourceX,
                to: destinationFrame.midX,
                progress: bulbProgress
            )
            let thumbGlobalY = lerp(
                from: bulbSourceY,
                to: destinationThumbCenterY,
                progress: bulbProgress
            )
            let thumbGlyphSize = lerp(
                from: Layout.tileSymbolSize,
                to: 32,
                progress: bulbProgress
            )
            let onOffDetailOpacity: Double = isOn ? 1 : 0
            let onOffAmberGlyphOpacity = min(
                1,
                bulbTileAppearance * (1 - tileWhiteOpacity)
                    + bulbDetailAppearance * (1 - onOffDetailOpacity)
            )
            let onOffWhiteGlyphOpacity = min(
                1,
                bulbTileAppearance * tileWhiteOpacity
                    + bulbDetailAppearance * onOffDetailOpacity
            )
            let onOffSlashOpacity = bulbDetailAppearance * (1 - onOffDetailOpacity)
            let fillBoundaryY = surfaceOffsetY
                + surfaceHeight * CGFloat(1 - renderedBrightness)
            let fillCoverageAtBulb = Double(
                min(max((bulbGlobalY - frame.minY + 12 - fillBoundaryY) / 24, 0), 1)
            )
            let displayFillColor = accessory.kind == .fan
                ? Palette.activeIconBlue
                : accessory.kind == .security
                    ? Palette.activeIconTeal
                    : state.color
            let fillLuminance = displayFillColor.casaGlowRelativeLuminance
            let lightBackgroundAmount = min(
                max((fillLuminance - 0.45) / 0.35, 0),
                1
            )
            let darkContrastAmount = fillCoverageAtBulb * lightBackgroundAmount
            let whiteGlyphOpacity = min(
                1,
                bulbTileAppearance * tileWhiteOpacity
                    + bulbDetailAppearance * detailWhiteOpacity * (1 - darkContrastAmount)
            )
            let darkGlyphOpacity = min(
                1,
                bulbDetailAppearance * detailWhiteOpacity * darkContrastAmount
            )
            let accentColor: Color = switch accessory.kind {
            case .fan: Palette.activeIconBlue
            case .security: Palette.activeIconTeal
            case .mediaPlayer: Color.white.opacity(0.16)
            default: Palette.activeIconAmber
            }
            let glyphTint: Color = switch accessory.kind {
            case .fan: Palette.glyphBlue
            case .security: Palette.glyphTeal
            case .mediaPlayer: Color.white.opacity(0.90)
            default: Palette.glyphAmber
            }

            Group {
                if isOnOffOnly {
                    ZStack {
                        RoundedRectangle(cornerRadius: thumbCornerRadius, style: .continuous)
                            .fill(isOn ? accentColor : Palette.offIconSurface)

                        ZStack {
                            ZStack {
                                MDIIcon(iconSlug: accessory.symbol, size: thumbGlyphSize)
                                    .foregroundStyle(glyphTint)
                                    .opacity(onOffAmberGlyphOpacity)

                                MDIIcon(iconSlug: accessory.symbol, size: thumbGlyphSize)
                                    .foregroundStyle(Color.white)
                                    .opacity(onOffWhiteGlyphOpacity)
                            }
                            .fanSpinIfNeeded(
                                isSpinning: isOn,
                                phase: fanSpinPhase
                            )

                            Capsule()
                                .fill(glyphTint)
                                .frame(width: 2.4, height: thumbGlyphSize * 1.5)
                                .rotationEffect(.degrees(-42))
                                .opacity(onOffSlashOpacity)
                        }
                    }
                    .frame(width: renderedThumbWidth, height: renderedThumbHeight)
                    .contentShape(RoundedRectangle(cornerRadius: thumbCornerRadius, style: .continuous))
                    .onTapGesture {
                        guard bulbProgress > 0.88 else { return }
                        onToggle()
                    }
                    .position(x: thumbGlobalX, y: thumbGlobalY)
                } else {
                    ZStack {
                        Circle()
                            .fill(tileIsOn ? accentColor : Palette.offIconSurface)
                            .opacity(bulbTileAppearance)

                        Circle()
                            .fill(Color.white.opacity(0.32 * combinedGlow))
                            .scaleEffect(CGFloat(0.64 + 0.30 * combinedGlow))
                            .blur(radius: 7)
                            .opacity(combinedGlow * glowOnOpacity)

                        ZStack {
                            ZStack {
                                MDIIcon(iconSlug: accessory.symbol, size: renderedGlyphSize)
                                    .foregroundStyle(glyphTint)
                                    .opacity(amberGlyphOpacity)

                                MDIIcon(iconSlug: accessory.symbol, size: renderedGlyphSize)
                                    .foregroundStyle(Color.white)
                                    .opacity(whiteGlyphOpacity)

                                MDIIcon(iconSlug: accessory.symbol, size: renderedGlyphSize)
                                    .foregroundStyle(Color.black.opacity(0.72))
                                    .opacity(darkGlyphOpacity)
                            }
                            .fanSpinIfNeeded(
                                isSpinning: isOn,
                                phase: fanSpinPhase
                            )

                            Capsule()
                                .fill(glyphTint)
                                .frame(width: 2.2, height: 26)
                                .rotationEffect(.degrees(-42))
                                .opacity(slashOpacity)
                        }
                        .shadow(
                            color: Color.white.opacity(
                                0.56 * combinedGlow * glowOnOpacity
                                    * (1 - darkContrastAmount)
                            ),
                            radius: 7
                        )
                    }
                    .frame(width: renderedBulbSize, height: renderedBulbSize)
                    .contentShape(Circle())
                    .highPriorityGesture(
                        TapGesture().onEnded {
                            guard bulbProgress > 0.88 else { return }
                            onToggle()
                        }
                    )
                    .position(x: bulbGlobalX, y: bulbGlobalY)
                }
            }
            .frame(width: containerSize.width, height: containerSize.height, alignment: .topLeading)
            .accessibilityHidden(true)
        }
    }

    /// Same technique as `ContinuousAccessoryLabel` above, applied to the
    /// small<->large tile resize instead of the tile<->detail morph: making
    /// `progress` the view's own `animatableData` forces SwiftUI to
    /// re-evaluate frame/position/truncation on every rendered frame. That
    /// was the actual fix for "part of the name glides, then the rest pops
    /// in once the layout catches up" on the detail morph — driving the
    /// same width/position from plain `let`s inside a `GeometryReader`
    /// closure (fed by an enclosing `withAnimation` transaction) doesn't
    /// carry the same per-frame guarantee, which is why that failure mode
    /// resurfaced here for long, truncated names.
    private struct ContinuousTileLabel: View, Animatable {
        var progress: CGFloat
        let accessory: SmartAccessory
        let title: String
        let subtitle: String
        let isOn: Bool
        let isUnavailable: Bool
        let containerSize: CGSize
        /// Breathing-fade multiplier for the subtitle only, while an
        /// `alarm_control_panel` is mid pending/arming — 1 (no effect) for
        /// every other kind/state. See `AlarmPulsingOpacity`.
        var subtitlePulseOpacity: Double = 1

        var animatableData: CGFloat {
            get { progress }
            set { progress = newValue }
        }

        var body: some View {
            let p = min(max(progress, 0), 1)
            let inset = Layout.tileHorizontalInset
            // Matches accessoryTile's resting geometry exactly: the outer
            // horizontal padding plus the icon's own width+gap in the small
            // state, collapsing to just the outer inset once large.
            let smallLeadingX = inset * 2 + Layout.tileIconSize + Layout.tileContentGap
            let leadingX = interpolate(smallLeadingX, inset, p)
            let width = max(containerSize.width - leadingX - inset, 1)
            let blockHeight = UIFont.systemFont(ofSize: Layout.tileTitleSize, weight: .semibold).lineHeight
                + UIFont.systemFont(ofSize: Layout.tileSubtitleSize, weight: .regular).lineHeight
            let centerY = interpolate(
                containerSize.height / 2,
                containerSize.height - inset - blockHeight / 2,
                p
            )

            VStack(alignment: .leading, spacing: 0) {
                Text(title)
                    .font(
                        .system(
                            size: Layout.tileTitleSize,
                            weight: .semibold
                        )
                    )
                    .foregroundStyle(
                        isOn && !isUnavailable
                            ? Color.black.opacity(0.94)
                            : Color.white.opacity(0.94)
                    )
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .modifier(
                        AccessoryLabelFrameReader(accessoryID: accessory.id, role: .title)
                    )

                Text(subtitle)
                    .font(
                        .system(
                            size: Layout.tileSubtitleSize,
                            weight: .regular
                        )
                    )
                    .foregroundStyle(
                        isOn && !isUnavailable
                            ? Color.black.opacity(0.50)
                            : Color.white.opacity(0.60)
                    )
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .contentTransition(.numericText())
                    .opacity(subtitlePulseOpacity)
                    .modifier(
                        AccessoryLabelFrameReader(accessoryID: accessory.id, role: .subtitle)
                    )
            }
            .frame(width: width, alignment: .leading)
            .position(x: leadingX + width / 2, y: centerY)
        }

        private func interpolate(
            _ from: CGFloat,
            _ to: CGFloat,
            _ progress: CGFloat
        ) -> CGFloat {
            lerp(from: from, to: to, progress: progress)
        }
    }

    private enum DetailBackdrop {
        static let gradientOpacity = 0.90
        static let blurRadius: CGFloat = 18
        static let scrimOpacity = 0.30
        /// Fraction the dashboard content "pinches" inward while a detail is
        /// open — measured off a real Apple Home screen recording (pixel
        /// scanline comparison of a tile edge at rest vs. mid-transition),
        /// starting value pending on-device tuning.
        static let scale: CGFloat = 0.05
    }

    enum Palette {
        static let activeIconAmber = Color(
            .displayP3,
            red: 246 / 255,
            green: 206 / 255,
            blue: 70 / 255
        )
        static let glyphAmber = Color(
            .displayP3,
            red: 248 / 255,
            green: 215 / 255,
            blue: 74 / 255
        )
        /// Fans get their own accent, matching Apple Home's own convention
        /// of a distinct color per accessory category rather than every
        /// tile sharing the light's amber.
        static let activeIconBlue = Color(
            .displayP3,
            red: 90 / 255,
            green: 199 / 255,
            blue: 235 / 255
        )
        static let glyphBlue = Color(
            .displayP3,
            red: 96 / 255,
            green: 204 / 255,
            blue: 238 / 255
        )
        /// Security/alarm accent — matches the reference screenshot's teal
        /// alarm-bell icon, its own distinct category color same as fans
        /// get their own blue.
        static let activeIconTeal = Color(
            .displayP3,
            red: 84 / 255,
            green: 209 / 255,
            blue: 189 / 255
        )
        static let glyphTeal = Color(
            .displayP3,
            red: 92 / 255,
            green: 214 / 255,
            blue: 195 / 255
        )
        static let offIconSurface = Color.black.opacity(0.16)
        static let activeTileSurface = Color.white.opacity(1.0)
        static let dimmerOffSurface = Color.black.opacity(0.28)

        /// The background gradient colors, defined once so the collapsed
        /// title-bar gradient stays in sync — change here and both update.
        static let backgroundGradientColors: [Color] = [
            Color(red: 0.62, green: 0.48, blue: 0.72),
            Color(red: 0.46, green: 0.36, blue: 0.68),
            Color(red: 0.28, green: 0.28, blue: 0.60),
            Color(red: 0.16, green: 0.22, blue: 0.48),
        ]
    }

    @StateObject private var model = CasaGlowHomeModel()
    @StateObject private var fanSpinPhases = FanSpinPhaseStore()
    @Environment(\.scenePhase) private var scenePhase
    /// The device's REAL appearance, read from `UIScreen` rather than
    /// `@Environment(\.colorScheme)`. Two attempts before this one didn't
    /// work: `.preferredColorScheme(nil)` on a sheet doesn't reset it to
    /// "follow system" (a documented SwiftUI gap — `nil` just fails to
    /// update the presentation at all), and reading
    /// `@Environment(\.colorScheme)` as a stored property on this view —
    /// on the theory that it'd resolve from this view's OWN position in
    /// the hierarchy, before `.preferredColorScheme(.dark)` inside `body`
    /// could affect anything — ALSO didn't work, because that's not how
    /// `.preferredColorScheme` propagates: it's a SwiftUI *preference*,
    /// which bubbles UP to the window/hosting controller and overrides
    /// ITS trait environment, which then flows back DOWN to every view in
    /// that window — including this one's own `@Environment` read.
    /// Source-order position inside `body` doesn't matter; once
    /// `.preferredColorScheme(.dark)` exists anywhere in this window, no
    /// `@Environment(\.colorScheme)` read anywhere else in it can see the
    /// true system setting anymore. `UIScreen` sits a level further out
    /// than the window, so it isn't caught in that loop.
    private var systemColorScheme: ColorScheme {
        UIScreen.main.traitCollection.userInterfaceStyle == .dark ? .dark : .light
    }

    @State private var selectedRootSection = RootSection.home
    @State private var tileFrames: [String: CGRect] = [:]
    @State private var tileLabelFrames: [String: AccessoryLabelFrames] = [:]
    @State private var sourceLabelFrames = AccessoryLabelFrames()
    @State private var selectedAccessory: SmartAccessory?
    @State private var sourceFrame = CGRect.zero
    @State private var morphProgress: CGFloat = 0
    @State private var departingDetails: [DepartingDetail] = []
    @State private var detailTransitionGeneration = 0
    @State private var draftBrightness = 0.0
    @State private var draftMediaVolume = 0.0
    @State private var isDraggingMediaVolume = false
    @State private var draftColor = Color.white
    @State private var draftTemperatureKelvin = 3_000.0
    @State private var colorEditorUsesTemperature = false
    @State private var selectedColorPreset: String?
    @State private var showingColorPicker = false
    @State private var colorEditorOriginalColor = Color.white
    @State private var colorEditorOriginalBrightness = 1.0
    @State private var colorEditorOriginalTemperatureKelvin = 3_000.0
    @State private var colorEditorCommitted = false
    @State private var colorBrightnessUpdateTask: Task<Void, Never>?
    @State private var colorTemperatureUpdateTask: Task<Void, Never>?
    @State private var accessorySettingsTarget: SmartAccessory?
    @State private var accessoryNameDraft = ""
    @State private var showingLightGrouping = false
    @State private var lightGroupNameDraft = ""
    @State private var selectedLightGroupMemberIDs: Set<String> = []
    @State private var relatedAutomationsForSheet: [RelatedAutomation] = []
    @State private var showingRelatedAutomationsList = false
    @State private var relatedAutomationsSearchText = ""
    @State private var showingRemoveAccessoryConfirm = false
    @State private var showingIssuesSheet = false
    @State private var showingSecurityActivity = false
    @State private var mediaRemoteAccessory: SmartAccessory?
    @State private var mediaControlsAccessory: SmartAccessory?
    @State private var mediaControlDrafts: [String: Double] = [:]
    @State private var mediaControlGroup: MediaDeviceControl.Group = .equalizer
    /// An arm/disarm action that's waiting on a code — non-nil presents
    /// `alarmKeypadSheet` via `.sheet(item:)`, independent of whichever
    /// accessory detail is open underneath it (that detail stays mounted,
    /// exactly like an accessory detail stacking on top of an open chip
    /// already does elsewhere).
    @State private var pendingAlarmAction: PendingAlarmAction?
    @State private var alarmKeypadCode = ""
    /// The HA target state ("armed_home"/.../"armed_night") most recently
    /// requested per accessory. HA's own `pending`/`arming` transitional
    /// states don't say what they're transitioning TOWARD — Alarmo's own
    /// entry/exit-delay countdown is just "pending" or "arming", full
    /// stop — so this is what lets `alarmModePill` know which row the
    /// sliding selection indicator should sit on during that countdown.
    /// Deliberately never cleared once set — a stale entry for an
    /// accessory that's since settled is harmless, since every read site
    /// also requires the CURRENT state to still read pending/arming.
    @State private var alarmPendingTargets: [String: String] = [:]
    /// True right after HA actually rejects a submitted code (wrong
    /// passcode) — drives the keypad's "Incorrect Passcode" message and
    /// dot-row shake. Cleared as soon as the user starts a new attempt.
    @State private var alarmKeypadError = false
    /// Plain horizontal offset for the wrong-code dot-row shake, stepped
    /// through a short sequence of values by `shakeAlarmKeypadDots()`
    /// rather than driven through a `GeometryEffect`'s `animatableData` —
    /// simpler to reason about and confirm actually renders each step.
    @State private var alarmKeypadShakeOffset: CGFloat = 0
    /// Non-nil while the "which sensors make up this reading" sheet is
    /// showing — set by tapping the Temperature or Humidity column in
    /// `climateSensorRow`. `ClimateSensorReading.Kind` conforms to
    /// `Identifiable` (see its own declaration) so this can drive a plain
    /// `.sheet(item:)` directly.
    @State private var sensorDetailKind: ClimateSensorReading.Kind?
    /// Non-nil while an individual sensor's settings sheet (rename,
    /// "Include in Home Summaries") is showing — set by tapping a tile in
    /// `sensorDetailSheet`. `ClimateSensorReading` is already
    /// `Identifiable`.
    @State private var selectedSensorReading: ClimateSensorReading?
    /// Local draft for `selectedSensorReading`'s name field — kept
    /// separate from the live model value so the field doesn't fight the
    /// user's typing; committed to HA (`renameClimateSensor`) on submit
    /// and when the sheet closes.
    @State private var sensorNameDraft = ""
    /// Drives `roomPickerSheet`, nested inside `sensorSettingsSheet`.
    @State private var showingRoomPicker = false
    /// The wheel picker's own selection, seeded from the sensor's current
    /// room when opened — not committed to HA until "Done".
    @State private var roomPickerDraft: String?
    /// Areas created THIS SESSION via "Create New" in `roomPickerSheet` —
    /// kept separate from `model.zones` (accessory-driven, rendered
    /// directly on the main dashboard with no empty-zone guard) so a
    /// freshly created, still-empty area doesn't show up as a bare
    /// section there. Session-local rather than persisted: once the app
    /// relaunches and reloads real HA data, a genuinely-created area
    /// will appear in `model.zones` on its own the moment it has an
    /// accessory in it.
    @State private var extraRoomOptions: [RoomOption] = []
    @State private var showingCreateRoomAlert = false
    @State private var newRoomNameDraft = ""
    /// Shared identity for `alarmModePill`'s sliding selection capsule —
    /// tagging the currently-selected row's highlight and the previous
    /// one with the same `matchedGeometryEffect` id is what makes it glide
    /// between rows instead of just cross-fading in place.
    @Namespace private var alarmSelectionNamespace
    /// Which pill's full-screen chip detail is currently open, if any — the
    /// generic replacement for what used to be a Climate-only `Bool`. Every
    /// piece of the open/close/animate machinery below is now keyed off
    /// this instead of being hardcoded to Climate, so a second kind opting
    /// into `StatusPillKind.opensChipDetail` gets the exact same behavior
    /// for free.
    @State private var openChipKind: StatusPillKind?
    @State private var chipMorphProgress: CGFloat = 0
    @State private var departingChip: DepartingChip?
    @State private var chipTransitionGeneration = 0
    /// Which pills have reported a laid-out (non-zero) frame at least once,
    /// via `.onGeometryChange` on `statusPillView`. Only ever read as an
    /// "is this pill laid out yet" readiness guard in `openChip` — the chip
    /// overlay doesn't grow a card from any pill's rect (see
    /// `chipMorphOverlay`), so no actual frame values are needed, just the
    /// readiness signal, for whichever kind is about to open.
    @State private var pillFramesReady: Set<StatusPillKind> = []
    /// Global (screen-absolute) Y of the invisible title placeholder's top
    /// edge and the real inline pill row's top edge, at rest. An earlier
    /// attempt tried to compute these analytically (nav bar height +
    /// padding constants) for the chip-open title/pill overlay, both of
    /// which render at root level outside the `NavigationStack` that
    /// normally supplies this layout — the formula was consistently ~65pt
    /// off in practice (some layout detail of how `NavigationStack`
    /// allocates safe area to its content wasn't being modeled correctly),
    /// so this measures the real rendered positions directly instead.
    @State private var titleRestGlobalMinY: CGFloat = 0
    /// `dashboard()`'s own nav-bar strip height (`safeArea.top - statusBarTop`),
    /// captured into state so `chipContent` — a root-level overlay outside
    /// the `NavigationStack` that normally supplies this — can compute where
    /// its own collapsed small title/pill row land, the same way
    /// `floatingTitle` positions the dashboard's collapsed title.
    @State private var measuredNavBarHeight: CGFloat = 0
    /// The open chip's own vertical scroll position, tracked independently
    /// of `dashboardScrollOffset` since it's a completely separate
    /// `ScrollView` — drives `chipHeaderCollapseProgress`, mirroring how
    /// `dashboardScrollOffset` drives `headerCollapseProgress`.
    @State private var chipScrollOffset: CGFloat = 0
    /// `contentOffset.y + contentInsets.top`'s value on the very first
    /// geometry read, before any real scrolling — unlike the dashboard's
    /// identical tracking (which lives inside a `NavigationStack` and reads
    /// exactly 0 at rest), this `ScrollView` sits inside a subtree that
    /// `.ignoresSafeArea()`s, which changes its automatic content-inset
    /// baseline to something nonzero (measured ~90pt on device). Subtracting
    /// this baseline is what makes `chipScrollOffset` actually read 0 at
    /// rest — without it the header rendered fully collapsed from the
    /// moment the chip opened, before the user had scrolled at all.
    @State private var chipScrollBaseline: CGFloat?
    @State private var bulbIllumination: [String: Double] = [:]
    @State private var bulbGlow: [String: Double] = [:]
    @State private var bulbTransitionGeneration: [String: Int] = [:]
    @State private var detailBulbIllumination = 1.0
    @State private var detailBulbGlow = 0.0
    @State private var detailBulbTransitionGeneration = 0
    @State private var dimmerOverscroll: CGFloat = 0
    @State private var dimmerDragStartBrightness: Double = 0
    @State private var dashboardScrollOffset: CGFloat = 0
    @State private var titleRestSize: CGSize = .zero
    /// The open chip's own large title, measured at `largeTitleFontSize` —
    /// analogous to `titleRestSize` for "CasaGlow". `chipFloatingHeader`
    /// used to reuse `titleRestSize.width` directly, which is "CasaGlow"'s
    /// width, not necessarily the open chip's title's width; centering a
    /// narrower string on a point computed from a wider one's width shifts
    /// it visibly off-center. Re-measured every time a different kind
    /// opens, since each title is a different string/width.
    @State private var chipTitleRestSize: CGSize = .zero
    @State private var isEditingOverview = false
    @State private var draggingAccessoryId: String?
    @State private var accessoryOrder: [String: [String]] = Self.loadStoredAccessoryOrder()
    @State private var largeTiles: Set<String> = Self.loadStoredLargeTiles()
    @State private var tileShowingResize: String?
    @State private var statusPillOrder: [String] = Self.loadStoredPillOrder()
    @State private var draggingPillId: String?
    /// Programmatic seed for BOTH `homeStatusBar()` instances (the
    /// dashboard's own inline copy, and the second one that mounts fresh
    /// as an open chip's fixed header each time — see `openChip`/
    /// `closeChip`) via `.scrollPosition($pillRowScrollPosition)` on
    /// each. `ScrollPosition` alone can't carry a user's scroll gesture
    /// across that remount: per SwiftUI's own docs, a user-driven scroll
    /// sets `isPositionedByUser`, which reads back `point`/`edge`/
    /// `viewID` as nil — it's a command handle for programmatic
    /// scrolling, not a persistent record of "where the user left it."
    /// `pillRowOffsetX` below is that persistent record, mirrored by
    /// hand, and `openChip`/`closeChip` call `.scrollTo(x:)` with it
    /// right before the other copy (re)mounts.
    @State private var pillRowScrollPosition = ScrollPosition()
    /// Last known horizontal content offset of whichever `homeStatusBar()`
    /// copy the user most recently scrolled — see `pillRowScrollPosition`.
    @State private var pillRowOffsetX: CGFloat = 0
    /// Climate sensors excluded from the Temperature/Humidity aggregate
    /// range and the Climate pill's own summary value — the "Include in
    /// Home Summaries" toggle in `sensorSettingsSheet`. Purely a CasaGlow
    /// display preference, not synced to HA (unlike a rename), so it's
    /// UserDefaults-persisted the same way `largeTiles`/`statusPillOrder`
    /// are rather than living on the model.
    @State private var excludedClimateSensorIDs: Set<String> = Self.loadStoredExcludedClimateSensorIDs()
    /// Accessories excluded from the compact status summaries at the top
    /// of Home. They remain visible and controllable everywhere else.
    @State private var excludedFromSummaryAccessoryIDs: Set<String> = Self.loadStoredExcludedFromSummaryAccessoryIDs()
    /// Accessories with "Add to Home View" off in `accessorySettingsSheet`
    /// — hidden from the main dashboard grid entirely. CasaGlow has no
    /// separate Room-view surface for a hidden tile to fall back into
    /// (unlike Apple Home), so this is a real, if blunter, hide rather
    /// than the softer "still visible in Room View" Apple offers.
    @State private var hiddenFromHomeAccessoryIDs: Set<String> = Self.loadStoredHiddenFromHomeAccessoryIDs()
    /// Accessories with "Include in Favorites" on — surfaced in the
    /// dashboard's own Favorites section, above the room-grouped grid.
    @State private var favoriteAccessoryIDs: Set<String> = Self.loadStoredFavoriteAccessoryIDs()

    private static let accessoryOrderDefaultsKey = "CasaGlowAccessoryOrderByZone"
    private static let pillOrderDefaultsKey = "CasaGlowStatusPillOrder"
    private static let largeTilesDefaultsKey = "CasaGlowLargeTileIDs"
    private static let excludedClimateSensorIDsDefaultsKey = "CasaGlowExcludedClimateSensorIDs"
    private static let excludedFromSummaryAccessoryIDsDefaultsKey = "CasaGlowExcludedFromSummaryAccessoryIDs"
    private static let hiddenFromHomeAccessoryIDsDefaultsKey = "CasaGlowHiddenFromHomeAccessoryIDs"
    private static let favoriteAccessoryIDsDefaultsKey = "CasaGlowFavoriteAccessoryIDs"

    private let headerCollapseDistance: CGFloat = 90
    private let collapsedTitleFontSize: CGFloat = 17
    private let largeTitleFontSize: CGFloat = 34
    private let collapsedBarContentHeight: CGFloat = 44
    private let collapsedFadeExtraSpread: CGFloat = 60
    private let headerTopPadding: CGFloat = 12
    /// Vertical gap between the title and the pill row, matching
    /// `dashboardHeader`'s old internal `VStack(spacing: 12)` — kept as its
    /// own constant now that the row lives outside that VStack entirely.
    private let pillRowTopGap: CGFloat = 12

    private var headerCollapseProgress: CGFloat {
        min(max(dashboardScrollOffset / headerCollapseDistance, 0), 1)
    }

    /// Same shape as `headerCollapseProgress`, driven by Climate's own
    /// scroll instead — real Apple Home collapses the "Climate" title into
    /// a small centered one exactly like "CasaGlow" does, and the pill row
    /// rides along with it, settling into a sticky header with the small
    /// title once collapsed (confirmed frame-by-frame against a source
    /// recording), rather than staying at a single fixed position.
    private var chipHeaderCollapseProgress: CGFloat {
        min(max(chipScrollOffset / headerCollapseDistance, 0), 1)
    }

    /// Overview labels clear early in the detail morph while tile surfaces and
    /// icons remain in place under the background blur.
    private var overviewDeclutterOpacity: Double {
        1 - ramp(detailBackdropProgress, from: 0.05, to: 0.45)
    }

    private var detailBackdropProgress: CGFloat {
        max(
            morphProgress,
            departingDetails.map(\.progress).max() ?? 0,
            chipBackdropProgress
        )
    }

    /// Isolated from `detailBackdropProgress` so anything that should key
    /// off Climate specifically (and not also an accessory tile's detail)
    /// can use just this.
    private var chipBackdropProgress: CGFloat {
        max(chipMorphProgress, departingChip?.progress ?? 0)
    }

    /// The accessory-only portion of `detailBackdropProgress` — everything
    /// that feeds it EXCEPT Climate's own contribution. Climate's content
    /// needs to fade away while an accessory detail is stacked on top of it
    /// (opened from inside Climate; see `openDetail`), the same way the
    /// dashboard fades away behind ANY detail — but Climate can't just read
    /// `detailBackdropProgress` for that, since that already includes
    /// Climate's own opening progress and would make it fade itself out
    /// while it's the one opening.
    private var accessoryBackdropProgress: CGFloat {
        max(morphProgress, departingDetails.map(\.progress).max() ?? 0)
    }

    private var isAnyDetailOpen: Bool {
        selectedAccessory != nil || openChipKind != nil
    }

    /// Root-relative top offset for `chipContent`'s title, so it lands
    /// exactly on top of the real "CasaGlow" title's rest position —
    /// `titleRestGlobalMinY` is that title's measured screen-absolute Y
    /// (see the state doc above), converted to an offset from
    /// `chipContent`'s own `safeArea.top` (also root-absolute, same
    /// reference frame).
    private func titleTopOffset(safeAreaTop: CGFloat) -> CGFloat {
        titleRestGlobalMinY > 0 ? max(titleRestGlobalMinY - safeAreaTop, 0) : headerTopPadding
    }

    private let warmColorPresets = [
        ColorPreset(
            id: "warm-white",
            name: "Warm white",
            color: Color(red: 1.00, green: 0.85, blue: 0.72)
        ),
        ColorPreset(
            id: "soft-amber",
            name: "Soft amber",
            color: Color(red: 1.00, green: 0.68, blue: 0.40)
        ),
        ColorPreset(
            id: "sunset",
            name: "Sunset orange",
            color: Color(red: 1.00, green: 0.47, blue: 0.24)
        ),
        ColorPreset(
            id: "violet",
            name: "Violet",
            color: Color(red: 0.48, green: 0.29, blue: 1.00)
        )
    ]

    private let coolColorPresets = [
        ColorPreset(
            id: "cool-white",
            name: "Cool white",
            color: Color(red: 0.93, green: 0.94, blue: 1.00)
        ),
        ColorPreset(
            id: "daylight",
            name: "Daylight blue",
            color: Color(red: 0.73, green: 0.82, blue: 1.00)
        )
    ]

    var body: some View {
        ZStack {
            GeometryReader { proxy in
            ZStack {
                ZStack {
                    // A full-bleed copy lives below the navigation/tab hierarchy so
                    // Gaussian blur never samples the system's black backing at the
                    // safe-area edges. The dashboard's own background still renders
                    // normally above this; this layer is only visible through gaps.
                    dashboardBackground

                    TabView(selection: $selectedRootSection) {
                    Tab(
                        RootSection.home.title,
                        systemImage: RootSection.home.symbol,
                        value: RootSection.home
                    ) {
                        // A real NavigationStack toolbar hosts the "+"/"•••"
                        // pill: on iOS 26 a ToolbarItemGroup renders its
                        // buttons in one shared glass capsule, and menus
                        // presented from those buttons get the system's
                        // liquid-glass morph (droplet travel, content
                        // blur-in) — the exact machinery Apple Home uses.
                        // Hand-rolled GlassEffectContainer morphs can only
                        // approximate it, and Menu inside a
                        // GlassEffectContainer is broken on iOS 26.1.
                        NavigationStack {
                            GeometryReader { inner in
                                dashboard(
                                    size: inner.size,
                                    safeArea: inner.safeAreaInsets,
                                    statusBarTop: proxy.safeAreaInsets.top
                                )
                            }
                            .toolbar { headerToolbarContent }
                            .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
                        }
                        // The TabView's `.tint(.orange)` below cascades into
                        // this NavigationStack's toolbar by default (tinting
                        // the "+"/"•••" glyphs and menu icons orange); this
                        // overrides it back to a neutral white just for the
                        // header, independent of the tab bar's own tint.
                        .tint(.white)
                        .allowsHitTesting(!isAnyDetailOpen)
                        .accessibilityHidden(isAnyDetailOpen)
                    }

                    Tab(
                        RootSection.automations.title,
                        systemImage: RootSection.automations.symbol,
                        value: RootSection.automations
                    ) {
                        CasaGlowAutomationsView()
                    }
                    }
                    .tint(.orange)

                    // Apple Home's background treatment retains the source
                    // environment's color while suppressing bright accessory
                    // silhouettes. Reusing the exact dashboard gradient here
                    // creates that color wash before the entire group is
                    // blurred — a native `Material` was tried in place of
                    // this blur+wash pair (simpler, one layer instead of
                    // two) but its built-in neutral tint/vibrancy blending
                    // (there to guarantee legibility over arbitrary content)
                    // desaturates whatever's behind it, which read as muddy
                    // next to Apple Home's actual vibrant color retention —
                    // that's the specific problem this wash layer solves,
                    // by re-injecting the dashboard's own palette after blur
                    // rather than a generic neutral tint.
                    dashboardGradient
                        .opacity(
                            DetailBackdrop.gradientOpacity
                                * Double(detailBackdropProgress)
                        )
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }
                // Blur the live overview and its color wash as one layer. Every
                // non-selected tile keeps its real position and silhouette.
                .blur(radius: DetailBackdrop.blurRadius * detailBackdropProgress)
                // Keep the dashboard visually alive behind detail. `disabled`
                // propagates disabled styling through native controls and makes
                // the whole overview appear to fade; hit testing blocks input
                // without changing how the background content is rendered.
                .allowsHitTesting(!isAnyDetailOpen)
                .accessibilityHidden(isAnyDetailOpen)
                // Whenever a chip is open, its own entity-list copy of
                // `accessoryTile` is mounted for the SAME accessory IDs as
                // this (backgrounded, still-mounted) dashboard grid — both
                // independently report their frame via the same preference
                // keys. `PreferenceKey` reduction is declaration-order
                // deterministic (this group is declared first, so it would
                // normally settle correctly), but `openDetail`/`closeDetail`
                // read `tileFrames`/`tileLabelFrames` synchronously at tap
                // time, which can land mid-layout-pass on a stale or
                // `.scaleEffect`-pinched frame from THIS copy instead of the
                // open chip's. Zeroing this group's writes while a chip owns
                // the tiles makes the chip's copy the only writer, full
                // stop, rather than relying on settle-order timing.
                .transformPreference(AccessoryFramePreferenceKey.self) { frames in
                    if openChipKind != nil { frames = [:] }
                }
                .transformPreference(AccessoryLabelFramePreferenceKey.self) { frames in
                    if openChipKind != nil { frames = [:] }
                }

                // A native `Material` was tried here in place of this scrim
                // (paired with dropping the `.blur()`/wash above) but its
                // built-in neutral tint desaturated the dashboard's colors
                // next to Apple Home's actual vibrant retention — see the
                // `dashboardGradient` wash comment above for the full
                // reasoning. Reverted to a plain black scrim over the
                // separately-blurred content.
                Color.black
                    .opacity(
                        DetailBackdrop.scrimOpacity
                            * Double(detailBackdropProgress)
                    )
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .allowsHitTesting(isAnyDetailOpen)
                    .onTapGesture {
                        // Close whichever is topmost, not both at once — an
                        // accessory opened from inside an open chip stacks
                        // on top of it (the chip stays open underneath, see
                        // `openDetail`), so tapping outside should dismiss
                        // just the accessory and reveal the chip again, not
                        // drop straight back to the dashboard.
                        if selectedAccessory != nil {
                            closeDetail()
                        } else {
                            closeChip()
                        }
                    }
                    .zIndex(40)

                // A closing tile is the same kind of foreground, in-focus
                // element the live `morphOverlay` below is — not background
                // content — so it needs the same treatment: outside the
                // blurred/scrimmed group, above the scrim's zIndex. Living
                // INSIDE that group (its previous position) meant the blur
                // radius and the black scrim were both painted on TOP of it
                // while closing, so the card was actually morphing the whole
                // time — just invisible underneath its own backdrop, reading
                // as "the tile fades in" once the backdrop thinned out rather
                // than "the card visibly shrinks back into place." Kept in
                // root coordinates so it still follows the scroll-compensated
                // source frame without changing spaces.
                if let openChipKind {
                    chipMorphOverlay(
                        kind: openChipKind,
                        size: proxy.size,
                        safeArea: proxy.safeAreaInsets,
                        presentedProgress: chipMorphProgress
                    )
                    .zIndex(50)
                }

                if let departingChip {
                    departingChipMorphOverlay(
                        departingChip,
                        size: proxy.size,
                        safeArea: proxy.safeAreaInsets
                    )
                    .allowsHitTesting(false)
                    .zIndex(45)
                }

                // Both this and the live accessory overlay below sit above
                // the open chip's own zIndex (50) — an accessory can now be
                // opened FROM a chip (`openDetail` no longer closes it
                // first), so a tile departing back to its spot inside the
                // chip's own entity list needs to render on top of the
                // chip's content while it shrinks, not underneath it.
                ForEach(departingDetails) { departing in
                    departingMorphOverlay(
                        departing,
                        size: proxy.size,
                        safeArea: proxy.safeAreaInsets
                    )
                    .allowsHitTesting(false)
                    // Between a departing tile and a newly-opening one, not
                    // equal to it — if you close one tile while opening
                    // another, the newly-opening detail should explicitly
                    // draw above the still-departing one, not rely on
                    // ZStack declaration-order tie-breaking to get that
                    // right.
                    .zIndex(52)
                }

                if let accessory = selectedAccessory {
                    morphOverlay(
                        for: accessory,
                        size: proxy.size,
                        safeArea: proxy.safeAreaInsets
                    )
                    .zIndex(55)
                }


            }
            .onPreferenceChange(AccessoryFramePreferenceKey.self) { frames in
                let rootFrame = proxy.frame(in: .global)
                let normalizedFrames = frames.mapValues { frame in
                    frame.offsetBy(dx: -rootFrame.minX, dy: -rootFrame.minY)
                }
                let updated = tileFrames.merging(
                    normalizedFrames,
                    uniquingKeysWith: { _, newest in newest }
                )
                guard updated != tileFrames else { return }
                tileFrames = updated
            }
            .onPreferenceChange(AccessoryLabelFramePreferenceKey.self) { frames in
                let rootFrame = proxy.frame(in: .global)
                let normalizedFrames = frames.mapValues { pair in
                    AccessoryLabelFrames(
                        title: pair.title.offsetBy(
                            dx: -rootFrame.minX,
                            dy: -rootFrame.minY
                        ),
                        subtitle: pair.subtitle.offsetBy(
                            dx: -rootFrame.minX,
                            dy: -rootFrame.minY
                        )
                    )
                }
                let updated = tileLabelFrames.merging(
                    normalizedFrames,
                    uniquingKeysWith: { _, newest in newest }
                )
                guard updated != tileLabelFrames else { return }
                tileLabelFrames = updated
            }
        }
        .preferredColorScheme(.dark)
        .task {
            CasaGlowHaptics.shared.prepareDashboardFeedback()
            await model.connect()
        }
        .onChange(of: scenePhase) { _, newPhase in
            guard newPhase == .active else { return }
            // iOS tears down a backgrounded app's CoreHaptics engine, but
            // `CasaGlowHaptics`'s generators are long-lived singletons that
            // never get recreated — the next `impactOccurred()` after any
            // background trip (including the phone simply locking) hit a
            // dead engine and silently errored ("Player was not running")
            // instead of producing feedback. Re-priming on every return to
            // foreground, not just at launch, keeps them backed by a live
            // engine.
            CasaGlowHaptics.shared.prepareDashboardFeedback()
            Task {
                await model.handleForeground()
            }
        }
        .onChange(of: selectedAccessoryState) { _, newState in
            syncDetailFromRemoteChange(newState)
        }
        .sheet(isPresented: $showingColorPicker) {
            if let accessory = selectedAccessory {
                colorPickerSheet(for: accessory)
            }
        }
        .sheet(item: $accessorySettingsTarget) { accessory in
            accessorySettingsSheet(for: accessory)
        }
        .sheet(isPresented: $showingIssuesSheet) {
            issuesSheet
        }
        .sheet(isPresented: $showingSecurityActivity) {
            securityActivitySheet
        }
        .sheet(item: $mediaRemoteAccessory) { accessory in
            mediaRemoteSheet(for: accessory)
        }
        .sheet(item: $mediaControlsAccessory) { accessory in
            mediaDeviceControlsSheet(for: accessory)
        }
        .sheet(item: $pendingAlarmAction) { pending in
            alarmKeypadSheet(for: pending)
        }
        .sheet(item: $sensorDetailKind) { kind in
            sensorDetailSheet(for: kind)
        }
        }

    }

    private func dashboard(
        size: CGSize,
        safeArea: EdgeInsets,
        statusBarTop: CGFloat
    ) -> some View {
        // Inside the NavigationStack the top safe area includes the nav bar
        // strip that hosts the "+"/"•••" pill; the difference from the raw
        // status-bar inset is the strip's height, which the collapsed title
        // centers into (matching Apple Home's small-title position).
        let navBarHeight = max(safeArea.top - statusBarTop, 0)

        return ZStack(alignment: .top) {
            dashboardBackground

            ScrollView {
                LazyVStack(spacing: 26) {
                    // Not scaled — the source recording confirms the status
                    // pill row and title never move or resize during this
                    // transition, only the tile grid pinches (see the tile
                    // grid's own `.scaleEffect` below). Scaling this whole
                    // `LazyVStack` (an earlier attempt) dragged the pill row
                    // along with it, so the hoisted ghost copy (rendered
                    // statically, outside this scaled subtree) visibly
                    // diverged from the shrinking real one mid-transition.
                    dashboardHeader

                    VStack(spacing: 26) {
                        favoritesSection

                        ForEach(model.zones) { zone in
                            // A favorited accessory is pinned into
                            // `favoritesSection` above instead of also
                            // appearing here — besides being redundant on
                            // one continuous scroll (unlike Apple Home's
                            // separate Favorites tab), rendering the same
                            // accessory id in two `accessoryTile`s at once
                            // would double-register it in
                            // `AccessoryFramePreferenceKey`, and whichever
                            // instance's frame lands last in that merge
                            // would win as the tap-to-open morph's source
                            // rect — wrong whenever that isn't the one
                            // actually tapped.
                            let visible = orderedAccessories(for: zone).filter {
                                !hiddenFromHomeAccessoryIDs.contains($0.id)
                                    && !favoriteAccessoryIDs.contains($0.id)
                            }
                            if !visible.isEmpty {
                                accessorySection(
                                    title: zone.name,
                                    accessories: visible,
                                    order: orderBinding(for: zone)
                                )
                            }
                        }
                    }
                    // `chipBackdropProgress`, not the universal
                    // `detailBackdropProgress` — the pinch/zoom-out is
                    // specific to opening the Climate chip (its own
                    // full-screen surface pulling back to make room), not a
                    // treatment every ordinary tile-tap detail should also
                    // trigger. Using the universal progress here made an
                    // everyday light/fan tile tap zoom out the whole grid
                    // behind it, which only Climate is supposed to do.
                    .scaleEffect(1 - DetailBackdrop.scale * chipBackdropProgress)

                    Spacer(minLength: 24)
                }
                .padding(.horizontal, Layout.pageInset)
                .padding(.top, 12)
                // Instant press feedback for tile controls: disables the
                // scroll view's touch-delivery delay from inside its subtree.
                .background(ScrollTouchDelayDisabler())
            }
            .scrollIndicators(.hidden)
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.contentOffset.y + geometry.contentInsets.top
            } action: { _, newValue in
                // This must track the finger 1:1 every frame — any implicit
                // animation here makes the title/fade visibly lag behind
                // the actual scroll position instead of moving with it.
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    dashboardScrollOffset = newValue
                }
            }

            collapsedTitleBar(safeAreaTop: safeArea.top)
            floatingTitle(screenWidth: size.width, navBarHeight: navBarHeight)
        }
        .onPreferenceChange(TitleSizePreferenceKey.self) { size in
            guard size != titleRestSize else { return }
            titleRestSize = size
        }
        .onChange(of: accessoryOrder) { _, _ in
            persistAccessoryOrder()
        }
        .onChange(of: largeTiles) { _, _ in
            persistLargeTiles()
        }
        .onChange(of: excludedClimateSensorIDs) { _, _ in
            persistExcludedClimateSensorIDs()
        }
        .onChange(of: excludedFromSummaryAccessoryIDs) { _, _ in
            persistExcludedFromSummaryAccessoryIDs()
        }
        .onChange(of: hiddenFromHomeAccessoryIDs) { _, _ in
            persistHiddenFromHomeAccessoryIDs()
        }
        .onChange(of: favoriteAccessoryIDs) { _, _ in
            persistFavoriteAccessoryIDs()
        }
        .task(id: navBarHeight) {
            measuredNavBarHeight = navBarHeight
        }
    }

    /// A soft fade panel that appears as the dashboard scrolls, so content
    /// underneath melts gradually into the same background gradient instead
    /// of hitting a hard rectangular edge. Pairs with `floatingTitle`, which
    /// renders the actual collapsing title on top of this.
    /// Uses `Palette.backgroundGradientColors` so the fade always matches
    /// whatever the current background is — no hardcoded color to forget.
    private func collapsedTitleBar(safeAreaTop: CGFloat) -> some View {
        let topColor = Palette.backgroundGradientColors.first ?? .black

        return ZStack {
            Rectangle()
                .fill(.ultraThinMaterial)

            LinearGradient(
                colors: [topColor, topColor.opacity(0)],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .mask(
            LinearGradient(
                stops: [
                    .init(color: .black, location: 0),
                    .init(color: .black, location: 0.35),
                    .init(color: .clear, location: 1)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        )
        .frame(
            height: safeAreaTop + collapsedBarContentHeight + collapsedFadeExtraSpread
        )
        .frame(maxWidth: .infinity)
        .opacity(headerCollapseProgress)
        .ignoresSafeArea(edges: .top)
        .allowsHitTesting(false)
    }

    /// The single "CasaGlow" title, continuously translated and scaled
    /// between its large resting position and the small pinned position —
    /// one element moving, not a crossfade between two copies. The rest
    /// position is computed analytically from the fixed header layout
    /// constants (rather than measuring the placeholder's on-screen frame,
    /// which moves with scroll and is fragile to correct for), using only
    /// the title's measured intrinsic size, which is scroll-independent.
    ///
    /// This view doesn't ignore the safe area, so — like the rest of the
    /// dashboard's non-background content — its `position()` origin already
    /// sits just below it; adding `safeAreaTop` again here would double it.
    /// The collapsed target sits centered in the nav-bar strip (negative y,
    /// above this view's safe-area origin), level with the "+"/"•••" pill,
    /// exactly where Apple Home parks its small title.
    private func floatingTitle(screenWidth: CGFloat, navBarHeight: CGFloat) -> some View {
        let collapsedCenter = CGPoint(
            x: screenWidth / 2,
            y: navBarHeight > 0
                ? -navBarHeight / 2
                : collapsedBarContentHeight / 2
        )
        let restCenter = titleRestSize == .zero
            ? collapsedCenter
            : CGPoint(
                x: Layout.pageInset + titleRestSize.width / 2,
                y: headerTopPadding + titleRestSize.height / 2
            )
        let center = CGPoint(
            x: interpolate(from: restCenter.x, to: collapsedCenter.x, progress: headerCollapseProgress),
            y: interpolate(from: restCenter.y, to: collapsedCenter.y, progress: headerCollapseProgress)
        )
        let fontSize = interpolate(
            from: largeTitleFontSize,
            to: collapsedTitleFontSize,
            progress: headerCollapseProgress
        )

        return Text("CasaGlow")
            .font(.system(size: fontSize, weight: .bold))
            .foregroundStyle(.white)
            .opacity(overviewDeclutterOpacity)
            .position(center)
            .allowsHitTesting(false)
    }

    private var dashboardGradient: some View {
        LinearGradient(
            colors: Palette.backgroundGradientColors,
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    private var dashboardBackground: some View {
        ZStack {
            dashboardGradient

            Rectangle()
                .fill(.ultraThinMaterial)
                .opacity(0.55)
        }
        .ignoresSafeArea()
    }

    private var dashboardHeader: some View {
        VStack(alignment: .leading, spacing: pillRowTopGap) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    // Invisible — only reserves layout space and reports its
                    // intrinsic size for `floatingTitle` to animate from. The
                    // real, visible title is that single floating overlay.
                    Text("CasaGlow")
                        .font(.system(size: largeTitleFontSize, weight: .bold))
                        .opacity(0)
                        .background {
                            GeometryReader { proxy in
                                Color.clear.preference(
                                    key: TitleSizePreferenceKey.self,
                                    value: proxy.size
                                )
                            }
                        }
                        .accessibilityHidden(true)
                        // `minY + dashboardScrollOffset`, not bare `minY` —
                        // a rigid translation, so this sum stays constant
                        // regardless of the current scroll position (scroll
                        // down: minY drops, scrollOffset rises by the same
                        // amount). Capturing bare `minY` on every geometry
                        // change meant whatever scroll position happened to
                        // be live at that instant got "stuck" as the
                        // supposed rest value — this is scroll-invariant by
                        // construction instead, so it's always correct
                        // regardless of when it fires.
                        .onGeometryChange(for: CGFloat.self) { proxy in
                            proxy.frame(in: .global).minY + dashboardScrollOffset
                        } action: { newValue in
                            // Only capture the true rest position while the
                            // dashboard is the frontmost view. Freezing it
                            // once a chip opens keeps its header's top
                            // padding (which reads this) from being nudged
                            // by any geometry event that fires during the
                            // transition or while the chip is up.
                            if newValue > 0, openChipKind == nil, departingChip == nil {
                                titleRestGlobalMinY = newValue
                            }
                        }
                }

                Spacer()
            }

            // The real, inline pill row — scrolls and fades with the rest of
            // the dashboard exactly as it always has. While Climate is open a
            // second copy of this same `homeStatusBar()` renders as the
            // Climate view's own fixed header (see `chipContent`); this
            // inline copy just fades out under the blur. During an accessory
            // tile's detail it likewise fades with the rest of the dashboard.
            homeStatusBar()
                .opacity(overviewDeclutterOpacity * (1 - chipBackdropProgress))
        }
    }

    /// Which pill kinds currently exist — "Unavailable" only shows up when
    /// there's something unavailable to report, "Climate" only when there's
    /// at least one temperature/humidity sensor or fan to summarize.
    /// "Unavailable" was retired as a pill entirely — it's covered by the
    /// "•••" menu's own "N Issues" row / `issuesSheet` now, which doesn't
    /// cost a permanent slot in the row the way a pill does.
    private var summaryAccessories: [SmartAccessory] {
        model.zones
            .flatMap(\.accessories)
            .filter { !excludedFromSummaryAccessoryIDs.contains($0.id) }
    }

    private var summaryLightAccessories: [SmartAccessory] {
        summaryAccessories.filter {
            $0.kind == .light || $0.kind == .mediaLight
        }
    }

    private var summaryLightsOnCount: Int {
        summaryLightAccessories.reduce(into: 0) { count, accessory in
            if model.state(for: accessory).state == "on" {
                count += 1
            }
        }
    }

    private var summaryMediaPlayerAccessories: [SmartAccessory] {
        summaryAccessories.filter { $0.kind == .mediaPlayer }
    }

    private var summaryMediaPlayersPlayingCount: Int {
        summaryMediaPlayerAccessories.reduce(into: 0) { count, accessory in
            if model.state(for: accessory).state == "playing" {
                count += 1
            }
        }
    }

    private var summarySecurityAccessories: [SmartAccessory] {
        summaryAccessories.filter { $0.kind == .security }
    }

    private var summaryClimateFans: [SmartAccessory] {
        model.climateFans.filter {
            !excludedFromSummaryAccessoryIDs.contains($0.id)
        }
    }

    private var availablePillKinds: [StatusPillKind] {
        var kinds: [StatusPillKind] = []
        if !summaryLightAccessories.isEmpty {
            kinds.append(.lights)
        }
        if localClimatePillValue != nil {
            kinds.append(.climate)
        }
        if !summarySecurityAccessories.isEmpty {
            kinds.append(.security)
        }
        if !summaryMediaPlayerAccessories.isEmpty {
            kinds.append(.speakersAndTVs)
        }
        return kinds
    }

    /// The saved order, filtered to currently-available kinds and with any
    /// newly-available kind appended.
    private var resolvedPillOrder: [String] {
        let available = Set(availablePillKinds.map(\.rawValue))
        let saved = statusPillOrder.filter { available.contains($0) }
        let missing = availablePillKinds.map(\.rawValue).filter { !saved.contains($0) }
        return saved + missing
    }

    private var orderedStatusPillKinds: [StatusPillKind] {
        resolvedPillOrder.compactMap { StatusPillKind(rawValue: $0) }
    }

    /// `StatusPillDropDelegate` needs a binding that matches what's actually
    /// on screen. `$statusPillOrder` alone doesn't — it's the raw persisted
    /// array, empty until the user has manually reordered once, while the
    /// row always renders the fully-populated `resolvedPillOrder`. Looking
    /// up a dragged pill's index in an empty array always failed, so
    /// `dropEntered` silently no-op'd on every attempt. Mirrors
    /// `orderBinding(for:)`'s same fallback-to-full-list pattern for tiles.
    private var pillOrderBinding: Binding<[String]> {
        Binding(
            get: { resolvedPillOrder },
            set: { statusPillOrder = $0 }
        )
    }

    /// Two real instances render this: the dashboard's own inline copy
    /// (always mounted, just fades), and a second one that mounts fresh
    /// as an open chip's fixed header EVERY time a chip opens (see
    /// `chipFloatingHeader`, gated on `openChipKind`) — an earlier
    /// attempt at one shared instance (kept a non-interactive duplicate
    /// pinned on screen during Climate while the real, scrollable row
    /// stayed inline, synced by hand) kept breaking from that hand-sync,
    /// so both copies are now fully real/interactive.
    /// `.scrollPosition($pillRowScrollPosition)` seeds each copy's
    /// initial position, but only a `.scrollTo(x:)` call actually sets
    /// that seed — `openChip`/`closeChip` do that with `pillRowOffsetX`,
    /// the offset this mirrors by hand below, right before the other
    /// copy (re)mounts. See `pillRowScrollPosition`'s own doc comment
    /// for why the binding alone doesn't keep two independent
    /// `ScrollView`s in agreement.
    private func homeStatusBar(tracksOpeningPillFrame: Bool = true) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(orderedStatusPillKinds) { kind in
                    statusPillView(for: kind, tracksOpeningPillFrame: tracksOpeningPillFrame)
                }
            }
            .animation(
                .spring(response: 0.35, dampingFraction: 0.82),
                value: statusPillOrder
            )
            .padding(.horizontal, Layout.pageInset)
        }
        .scrollPosition($pillRowScrollPosition)
        .onScrollGeometryChange(for: CGFloat.self) { geometry in
            geometry.contentOffset.x
        } action: { _, newValue in
            pillRowOffsetX = newValue
        }
        .scrollIndicators(.hidden)
        .scrollDisabled(isEditingOverview)
        .background(HorizontalScrollLock(isLocked: isEditingOverview))
        .padding(.horizontal, -Layout.pageInset)
        .onChange(of: statusPillOrder) { _, _ in
            persistPillOrder()
        }
    }

    /// The `.climate` branch doesn't call `statusPill(...)` like the
    /// others (it needs an `MDIIcon`, not a plain SF Symbol), so this whole
    /// function must be `@ViewBuilder` — without it,
    /// `some View` opaque-type inference requires every switch branch to
    /// resolve to the exact same underlying concrete type, which only held
    /// before because all branches called the one `statusPill`.
    @ViewBuilder
    private func pillContent(for kind: StatusPillKind, isOpen: Bool = false) -> some View {
        switch kind {
        case .lights:
            statusPill(
                title: "Lights",
                value: summaryLightsOnCount > 0 ? "\(summaryLightsOnCount) On" : "All Off",
                isOpen: isOpen
            ) {
                Image(systemName: "lightbulb.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Palette.glyphAmber)
            }
        case .climate:
            climateStatusPill(isOpen: isOpen)
        case .security:
            statusPill(
                title: "Security",
                value: securityPillValue,
                isOpen: isOpen
            ) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Palette.glyphTeal)
            }
        case .speakersAndTVs:
            statusPill(
                title: "Speakers & TVs",
                value: speakersPillValue,
                isOpen: isOpen
            ) {
                speakersAndTVsIcon(isOpen: isOpen)
            }
        }
    }

    /// Built from two independent, individually solid SF Symbols
    /// (`tv.fill`/`hifispeaker.fill`) rather than the single compound
    /// `tv.and.hifispeaker.fill` symbol — that compound symbol's TV
    /// layer rendered as a thin outline no matter the rendering mode or
    /// color, since a layer's own path (filled vs stroked) is baked into
    /// the symbol's design, not something `.foregroundStyle` can change.
    /// Composing two known-solid symbols by hand gives real control over
    /// both. Colors invert with `isOpen` the same way the pill's own
    /// title/value text does, since the pill's background turns solid
    /// white while its chip is open — a plain white speaker glyph would
    /// vanish against that the same way white text would.
    private func speakersAndTVsIcon(isOpen: Bool) -> some View {
        ZStack(alignment: .bottomTrailing) {
            // `.compositingGroup()` flattens the TV icon and the hole
            // below into one layer BEFORE it's composited onto the
            // pill's own real surface (`accessorySurface` — a
            // translucent material wash over a gradient when closed, a
            // flat white when open, not one fixed color either way). A
            // flat-color circle approximating that surface (an earlier
            // attempt) visibly didn't match it and read as a wrong-
            // colored patch. `.blendMode(.destinationOut)` erases a real
            // transparent hole in the flattened layer instead, so
            // whatever's genuinely behind it shows through — a true
            // cutout, not a guessed color, correct in both states with
            // no per-state color needed for the hole itself.
            Image(systemName: "tv.fill")
                .font(.system(size: 16, weight: .semibold))
                // `Color(.systemGray4)` is appearance-adaptive — it
                // still read dark here since it's calibrated for a
                // true light/dark systemBackground context, not this
                // custom dark purple pill. A fixed white-opacity value,
                // like the value text's own `.opacity(0.58)` right next
                // to it, is what actually stays light regardless of the
                // system appearance setting.
                .foregroundStyle(isOpen ? Color.black.opacity(0.35) : Color.white.opacity(0.75))
                .overlay(alignment: .bottomTrailing) {
                    // `.scaleEffect` on an IDENTICALLY-sized copy of the
                    // real glyph, not a separately-requested larger point
                    // size — SF Symbols aren't a pure scalar of the same
                    // path across sizes (optical sizing changes stroke
                    // proportions), so two different discrete font sizes
                    // don't trace/align cleanly, which is what made the
                    // previous attempt look like a rough blob rather than
                    // a precise thin halo. Scaling the exact same
                    // rendered shape guarantees the hole is a uniformly
                    // enlarged copy of the real glyph's true path.
                    Image(systemName: "hifispeaker.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.black)
                        .scaleEffect(1.25)
                        .offset(x: 2, y: 2)
                        .blendMode(.destinationOut)
                }
                .compositingGroup()

            Image(systemName: "hifispeaker.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(isOpen ? Color.black.opacity(0.94) : Color.white)
                .offset(x: 2, y: 2)
        }
    }

    /// Mirrors `lightsOnCount`'s own "N On"/"All Off" pill-value shape,
    /// just keyed on "Playing" — the more meaningful state to surface for
    /// a media player than plain on/off, and what the reference itself
    /// shows ("1 Playing").
    private var speakersPillValue: String {
        summaryMediaPlayersPlayingCount > 0
            ? "\(summaryMediaPlayersPlayingCount) Playing"
            : "All Off"
    }

    /// The first security accessory's collapsed status ("Armed"/
    /// "Disarmed"/"Arming"/"Triggered", via `alarmStatusLabel`) — matches
    /// the tile subtitle's own wording. Multiple alarm panels aren't a
    /// case this app's own HA setup has, so unlike `lightsOnCount` this
    /// doesn't attempt to summarize more than one.
    private var securityPillValue: String {
        guard let first = summarySecurityAccessories.first else { return "" }
        return alarmStatusLabel(model.state(for: first).alarmMode)
    }

    @ViewBuilder
    private func statusPillView(for kind: StatusPillKind, tracksOpeningPillFrame: Bool = true) -> some View {
        let isOpen = openChipKind == kind
        let pill = pillContent(for: kind, isOpen: isOpen)

        Group {
            if kind.opensChipDetail {
                Button {
                    openChip(kind)
                } label: {
                    pill
                }
                .buttonStyle(TileBodyButtonStyle())
                .disabled(isEditingOverview || isOpen)
            } else {
                pill
            }
        }
            .background {
                accessorySurface(shape: Capsule(), isOn: isOpen)
            }
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .global)
            } action: { newFrame in
                guard kind.opensChipDetail,
                      tracksOpeningPillFrame,
                      newFrame.width > 0,
                      newFrame.height > 0,
                      !pillFramesReady.contains(kind) else { return }
                pillFramesReady.insert(kind)
            }
            .contentShape(.dragPreview, Capsule())
            .reorderDrag(enabled: isEditingOverview) {
                draggingPillId = kind.rawValue
                return NSItemProvider(object: kind.rawValue as NSString)
            }
            .reorderDrop(enabled: isEditingOverview, of: [UTType.text]) {
                StatusPillDropDelegate(
                    itemId: kind.rawValue,
                    draggingId: $draggingPillId,
                    order: pillOrderBinding,
                    isEditing: isEditingOverview
                )
            }
            .modifier(JiggleModifier(isEnabled: isEditingOverview, amplitude: 2.0))
            .accessibilityAddTraits(kind.opensChipDetail ? .isButton : [])
    }

    private static func loadStoredPillOrder() -> [String] {
        UserDefaults.standard.stringArray(forKey: pillOrderDefaultsKey) ?? []
    }

    private func persistPillOrder() {
        UserDefaults.standard.set(statusPillOrder, forKey: Self.pillOrderDefaultsKey)
    }

    private static func loadStoredLargeTiles() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: largeTilesDefaultsKey) ?? [])
    }

    private func persistLargeTiles() {
        UserDefaults.standard.set(Array(largeTiles), forKey: Self.largeTilesDefaultsKey)
    }

    private static func loadStoredExcludedClimateSensorIDs() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: excludedClimateSensorIDsDefaultsKey) ?? [])
    }

    private func persistExcludedClimateSensorIDs() {
        UserDefaults.standard.set(
            Array(excludedClimateSensorIDs),
            forKey: Self.excludedClimateSensorIDsDefaultsKey
        )
    }

    private static func loadStoredExcludedFromSummaryAccessoryIDs() -> Set<String> {
        Set(
            UserDefaults.standard.stringArray(
                forKey: excludedFromSummaryAccessoryIDsDefaultsKey
            ) ?? []
        )
    }

    private func persistExcludedFromSummaryAccessoryIDs() {
        UserDefaults.standard.set(
            Array(excludedFromSummaryAccessoryIDs),
            forKey: Self.excludedFromSummaryAccessoryIDsDefaultsKey
        )
    }

    private static func loadStoredHiddenFromHomeAccessoryIDs() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: hiddenFromHomeAccessoryIDsDefaultsKey) ?? [])
    }

    private func persistHiddenFromHomeAccessoryIDs() {
        UserDefaults.standard.set(
            Array(hiddenFromHomeAccessoryIDs),
            forKey: Self.hiddenFromHomeAccessoryIDsDefaultsKey
        )
    }

    private static func loadStoredFavoriteAccessoryIDs() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: favoriteAccessoryIDsDefaultsKey) ?? [])
    }

    private func persistFavoriteAccessoryIDs() {
        UserDefaults.standard.set(
            Array(favoriteAccessoryIDs),
            forKey: Self.favoriteAccessoryIDsDefaultsKey
        )
    }

    /// Uses the actual fan accessory's own icon (its HA-assigned symbol) —
    /// the same one shown on its tile in the entity list — rather than the
    /// custom `ClimatePinwheel` glyph, so the pill reads as "this app's
    /// fan," not an unfamiliar abstract symbol. `isOpen` mirrors the
    /// active-tile text-color convention (black on the white
    /// `accessorySurface` background applied when this pill is the one
    /// currently in detail view).
    private func climateStatusPill(isOpen: Bool) -> some View {
        HStack(spacing: 8) {
            MDIIcon(
                iconSlug: summaryClimateFans.first?.symbol ?? "fan",
                size: 18,
                fallbackSymbol: "fanblades.fill"
            )
            .foregroundStyle(Palette.glyphBlue)
            .frame(width: 18, height: 18)

            VStack(alignment: .leading, spacing: 0) {
                Text("Climate")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(isOpen ? Color.black.opacity(0.94) : Color.white.opacity(0.94))
                Text(localClimatePillValue ?? "")
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(isOpen ? Color.black.opacity(0.5) : Color.white.opacity(0.58))
                    .contentTransition(.numericText())
            }
        }
        .padding(.horizontal, 12)
        .frame(height: Layout.statusPillHeight)
        .fixedSize(horizontal: true, vertical: false)
    }

    /// `isOpen` swaps the title/value text from white to black — every pill
    /// needs this, not just Climate's own `climateStatusPill`, since the
    /// pill's background (`accessorySurface` in `statusPillView`) turns
    /// solid white while its chip detail is open, same as an "on" tile
    /// elsewhere in the app. Without it, opening any pill besides Climate
    /// left its text white-on-white and effectively invisible.
    private func statusPill(
        title: String,
        value: String,
        isOpen: Bool = false,
        @ViewBuilder icon: () -> some View
    ) -> some View {
        HStack(spacing: 8) {
            icon()
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 0) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(isOpen ? Color.black.opacity(0.94) : Color.white.opacity(0.94))

                Text(value)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(isOpen ? Color.black.opacity(0.5) : Color.white.opacity(0.58))
                    .contentTransition(.numericText())
            }
        }
        .padding(.horizontal, 12)
        .frame(height: Layout.statusPillHeight)
        .fixedSize(horizontal: true, vertical: false)
    }

    /// The "+"/"•••" toolbar pill. On iOS 26 the two buttons in this group
    /// share one glass capsule automatically, and the menus morph out of it
    /// with the system's liquid-glass transition — identical to Apple Home,
    /// which uses this same toolbar machinery. Swaps to a single orange
    /// "Done" button while tiles are in jiggle/reorder edit mode, matching
    /// Apple Home's own edit-mode toolbar.
    @ToolbarContentBuilder
    private var headerToolbarContent: some ToolbarContent {
        if isEditingOverview {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    impact(.soft)
                    withAnimation(.easeOut(duration: 0.18)) {
                        isEditingOverview = false
                        draggingAccessoryId = nil
                        draggingPillId = nil
                    }
                } label: {
                    Image(systemName: "checkmark")
                        .font(.system(size: 13, weight: .bold))
                        .frame(width: 30, height: 30)
                }
                // Real Liquid Glass (refractive, specular), tinted orange —
                // not a flat circle sitting inside a glass toolbar.
                .buttonStyle(.glassProminent)
                .tint(.orange)
                .buttonBorderShape(.circle)
                .accessibilityLabel("Done editing")
            }
        } else {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    Button {
                        impact(.soft)
                        // TODO: wire up to Home Assistant area creation.
                    } label: {
                        Label("Add Room", systemImage: "square.split.bottomrightquarter")
                    }

                    Button {
                        impact(.soft)
                        // TODO: wire up to Home Assistant entity/device pairing.
                    } label: {
                        Label("Add Accessory", systemImage: "lightbulb")
                    }

                    Button {
                        impact(.soft)
                        // TODO: wire up to Home Assistant automation creation.
                    } label: {
                        Label("Add Automation", systemImage: "bolt.badge.clock")
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(width: 22, height: 22)
                }
                .accessibilityLabel("Add")
                .controlSize(.mini)

                Menu {
                    // Both conditioned on the same thing — an "Issues" row
                    // with nothing separating it from the items below would
                    // look like it belongs to the same group, and a bare
                    // divider with no issues to report above it would just
                    // be a stray line to nothing. One is redundant without
                    // the other, so they share this single guard.
                    if model.unavailableCount > 0 {
                        Button {
                            impact(.soft)
                            showingIssuesSheet = true
                        } label: {
                            Label(
                                model.unavailableCount == 1 ? "1 Issue" : "\(model.unavailableCount) Issues",
                                systemImage: "exclamationmark.circle"
                            )
                        }

                        Divider()
                    }

                    Button {
                        impact(.soft)
                        // TODO: present a Home Assistant settings screen —
                        // this is also where connection status/reconnect
                        // now belongs (removed from the status pill row;
                        // was `model.reconnect()` behind a "Home" pill).
                    } label: {
                        Label("Home Settings", systemImage: "gearshape")
                    }

                    Button {
                        impact(.soft)
                        withAnimation(.easeInOut(duration: 0.2)) {
                            isEditingOverview = true
                        }
                    } label: {
                        Label("Edit Home View", systemImage: "square.grid.2x2")
                    }

                    Button {
                        impact(.soft)
                        // TODO: enter zone/section reorder mode.
                    } label: {
                        Label("Reorder Sections", systemImage: "arrow.up.arrow.down")
                    }

                    // Zone names, straight from Home Assistant — matches
                    // real Apple Home, which lists every room here below
                    // its own divider so tapping one can jump straight to
                    // its section. No icon per row, same as the reference.
                    if !model.zones.isEmpty {
                        Divider()

                        ForEach(model.zones) { zone in
                            Button {
                                impact(.soft)
                                // TODO: scroll the dashboard to this zone's section.
                            } label: {
                                Text(zone.name)
                            }
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(width: 22, height: 22)
                }
                .accessibilityLabel("More")
                .controlSize(.mini)
            }
        }
    }

    /// Applies this zone's saved custom order (if any) to its accessories,
    /// appending any accessory HA has surfaced since the order was last
    /// saved, and silently dropping any that no longer exist.
    /// Every accessory with "Include in Favorites" on in
    /// `accessorySettingsSheet`, across every room — order follows
    /// `model.zones`' own room order since there's no separate favorites
    /// reorder UI yet.
    private var favoriteAccessories: [SmartAccessory] {
        model.zones.flatMap(\.accessories).filter { favoriteAccessoryIDs.contains($0.id) }
    }

    /// The dashboard's own Favorites row, above the room-grouped grid.
    /// Uses `accessoryTile` directly (the same tile/detail-morph every
    /// other tile on this screen uses) with a `.constant` order binding —
    /// reordering only exists per-room today, so a favorite tile here
    /// isn't draggable, same as the read-only tile lists in the Lights/
    /// Security chip sheets.
    @ViewBuilder
    private var favoritesSection: some View {
        let favorites = favoriteAccessories
        if !favorites.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text("Favorites")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)
                    .opacity(overviewDeclutterOpacity)

                HomeGridLayout(
                    columns: 2,
                    spacing: Layout.gridRowGap,
                    rowHeight: Layout.tileHeight
                ) {
                    ForEach(favorites) { accessory in
                        accessoryTile(accessory, order: .constant(favorites.map(\.id)))
                    }
                }
            }
        }
    }

    private func orderedAccessories(for zone: HAZone) -> [SmartAccessory] {
        guard let savedOrder = accessoryOrder[zone.id] else {
            return zone.accessories
        }

        let byId = Dictionary(uniqueKeysWithValues: zone.accessories.map { ($0.id, $0) })
        var ordered = savedOrder.compactMap { byId[$0] }
        let orderedIds = Set(savedOrder)
        ordered.append(contentsOf: zone.accessories.filter { !orderedIds.contains($0.id) })
        return ordered
    }

    /// A live, per-zone ordering binding for drag-to-reorder: reads/writes
    /// `accessoryOrder[zone.id]`, seeded from the zone's current order the
    /// first time it's touched.
    private func orderBinding(for zone: HAZone) -> Binding<[String]> {
        Binding(
            get: { accessoryOrder[zone.id] ?? zone.accessories.map(\.id) },
            set: { accessoryOrder[zone.id] = $0 }
        )
    }

    private static func loadStoredAccessoryOrder() -> [String: [String]] {
        guard let data = UserDefaults.standard.data(forKey: accessoryOrderDefaultsKey),
              let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private func persistAccessoryOrder() {
        guard let data = try? JSONEncoder().encode(accessoryOrder) else { return }
        UserDefaults.standard.set(data, forKey: Self.accessoryOrderDefaultsKey)
    }

    private func accessorySection(
        title: String,
        accessories: [SmartAccessory],
        order: Binding<[String]>
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.title3.weight(.bold))
                .foregroundStyle(.white)
                .opacity(overviewDeclutterOpacity)

            // HomeGridLayout (not LazyVGrid) so a large tile can span 2 rows
            // via `.gridRowSpan(2)` and the grid packs everything else
            // around it, instead of leaving a dead gap.
            HomeGridLayout(
                columns: 2,
                spacing: Layout.gridRowGap,
                rowHeight: Layout.tileHeight
            ) {
                ForEach(accessories) { accessory in
                    accessoryTile(accessory, order: order)
                }
            }
            // The reorder spring lives here, keyed on the resolved order, so
            // a drag-triggered move animates every tile sliding into its new
            // slot in one smooth spring — matching Apple Home's edit-mode
            // reorder feel.
            .animation(.spring(response: 0.42, dampingFraction: 0.82), value: accessories)
        }
    }

    private func accessoryTile(
        _ accessory: SmartAccessory,
        order: Binding<[String]>,
        labelOpacity: Double? = nil
    ) -> some View {
        let state = model.state(for: accessory)
        let isOn = accessoryTileIsOn(state, kind: accessory.kind)
        let isUnavailable = accessoryIsUnavailable(state)
        let isSelected = selectedAccessory?.id == accessory.id
            || departingDetails.contains { $0.accessory.id == accessory.id }
        let isLarge = tileIsLarge(accessory)
        let isShowingResize = tileShowingResize == accessory.id
        let effectiveHeight = isLarge
            ? Layout.tileHeight * 2 + Layout.gridRowGap
            : Layout.tileHeight
        let shape = RoundedRectangle(
            cornerRadius: Layout.tileCorner,
            style: .continuous
        )

        return ZStack {
            // Whole-card tap target (open detail / toggle the resize badge
            // while editing) as a real `Button`, so it too defers correctly
            // to the ScrollView's own gesture arbitration — see
            // TileBodyButtonStyle. `tileBulb` below is a SIBLING, not
            // nested inside this button: nesting one SwiftUI `Button`
            // inside another's label doesn't reliably let both respond, so
            // the icon needs its own independent button layered on top.
            // Its hit region has the bulb's circle punched out (see
            // TileCardHitShape) so the two buttons never contest the same
            // pixel — see that type's doc comment for why the overlap
            // itself was causing dropped taps.
            Button {
                guard !isUnavailable else { return }
                if isEditingOverview {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        tileShowingResize = isShowingResize ? nil : accessory.id
                    }
                    return
                }
                openDetail(accessory)
            } label: {
                // One persistent hierarchy for both sizes — small has the
                // label offset to sit right of the bulb; large moves it to
                // the bottom-left, Apple Home's own resize layout — so
                // nothing is torn down/rebuilt across a resize, it just
                // re-aligns and animates under the resize button's spring.
                ZStack {
                    // Turns white when armed, exactly like every other
                    // "on" tile — `ContinuousTileLabel` already flips its
                    // own text to black on a white background (see its
                    // `isOn` branch), so there's no white-on-white risk
                    // here the way there was in the open pill's plain
                    // always-white row text (fixed separately, in
                    // `alarmModePill`, by keeping ITS surface always dark).
                    accessorySurface(shape: shape, isOn: isOn)

                    // `.frame(alignment:)` doesn't animate — `Alignment` isn't
                    // a vector type, so switching `.leading` -> `.bottomLeading`
                    // snaps to the new anchor on the transaction's very first
                    // frame. Driving the replacement geometry from plain `let`s
                    // inside a `GeometryReader` closure (as a first pass here
                    // did) fixed the icon, but for long/truncated names the
                    // label still popped — the exact "part of the name glides,
                    // then the rest appears out of nowhere" failure the
                    // tile<->detail morph had before `ContinuousAccessoryLabel`
                    // made `progress` its own `animatableData`, forcing a
                    // per-frame re-evaluation. `ContinuousTileLabel` applies
                    // that same fix here.
                    GeometryReader { geo in
                        AlarmPulsingOpacity(isActive: alarmIsTransitioning(accessory, state)) { pulse in
                            ContinuousTileLabel(
                                progress: isLarge ? 1 : 0,
                                accessory: accessory,
                                title: state.name ?? accessory.fallbackName,
                                subtitle: accessorySubtitle(state, kind: accessory.kind),
                                isOn: isOn,
                                isUnavailable: isUnavailable,
                                containerSize: geo.size,
                                subtitlePulseOpacity: pulse
                            )
                        }
                    }
                    // `overviewDeclutterOpacity` fades tile labels out while
                    // a detail is opening, since it reads the same shared
                    // `detailBackdropProgress` this tile's own Climate-hosted
                    // instance also drives — with no override, this tile
                    // would go fully transparent the moment Climate itself
                    // finished opening. `labelOpacity` lets a caller that's
                    // rendering the tile as foreground content (not
                    // backgrounded behind someone else's detail) opt out.
                    .opacity(labelOpacity ?? overviewDeclutterOpacity)
                }
                .contentShape(
                    TileCardHitShape(
                        cornerRadius: Layout.tileCorner,
                        smallHeight: Layout.tileHeight,
                        largeHeight: Layout.tileHeight * 2 + Layout.gridRowGap,
                        bulbSize: Layout.tileIconSize,
                        horizontalInset: Layout.tileHorizontalInset
                    )
                )
            }
            .buttonStyle(TileBodyButtonStyle())
            .disabled(isUnavailable)

            // Same reasoning as the label block above: explicit position,
            // not alignment-switching, so the icon's move (small: vertically
            // centered; large: pinned near the top) stays coupled to the
            // card's own animating height instead of snapping ahead of it.
            GeometryReader { geo in
                let p: CGFloat = isLarge ? 1 : 0
                let iconRadius = Layout.tileIconSize / 2
                let iconX = Layout.tileHorizontalInset + iconRadius
                let iconY = interpolate(
                    from: geo.size.height / 2,
                    to: Layout.tileHorizontalInset + iconRadius,
                    progress: p
                )

                tileBulb(
                    accessory,
                    isOn: isOn,
                    isUnavailable: isUnavailable,
                    illumination: bulbIllumination[accessory.id] ?? (isOn ? 1 : 0),
                    glow: bulbGlow[accessory.id] ?? 0
                )
                .position(x: iconX, y: iconY)
            }
        }
        .frame(height: effectiveHeight)
        .gridRowSpan(isLarge ? 2 : 1)
        .contentShape(shape)
        .background {
            GeometryReader { tileProxy in
                Color.clear.preference(
                    key: AccessoryFramePreferenceKey.self,
                    value: [
                        accessory.id: tileProxy.frame(in: .global)
                    ]
                )
            }
        }
        .opacity(isSelected ? 0 : 1)
        // `.opacity(0)` prunes the whole tile from hit-testing, so while a
        // departing detail is still shrinking back into this (hidden) tile,
        // a fast retap would fall through to whatever is behind it — inside
        // Climate that's the background dismiss-catcher, which read the tap
        // as "close Climate." This clear overlay keeps the tile's spot
        // tappable during exactly that window, and routes the tap to a
        // reopen (`openDetail` already supersedes any mid-close departing
        // card — see its `departingDetails.removeAll()`).
        .overlay {
            if isSelected && selectedAccessory == nil {
                Color.clear
                    .contentShape(shape)
                    .onTapGesture {
                        openDetail(accessory)
                    }
            }
        }
        .contentShape(.dragPreview, shape)
        .contextMenu {
            if !isEditingOverview {
                Button {
                    impact(.soft)
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isEditingOverview = true
                    }
                } label: {
                    Label("Edit Home View", systemImage: "square.grid.2x2")
                }

                Divider()

                Button {
                    impact(.soft)
                    setAccessoryInHomeView(accessory.id, isIncluded: false)
                } label: {
                    Label("Remove from Home View", systemImage: "minus.circle")
                }

                Button {
                    impact(.soft)
                    toggleAccessorySummaryInclusion(accessory.id)
                } label: {
                    Label(
                        excludedFromSummaryAccessoryIDs.contains(accessory.id)
                            ? "Include in Summaries"
                            : "Exclude from Summaries",
                        systemImage: "house"
                    )
                }

                Button {
                    impact(.soft)
                    accessorySettingsTarget = accessory
                } label: {
                    Label("Accessory Settings", systemImage: "gearshape")
                }
            }
        }
        .reorderDrag(enabled: isEditingOverview) {
            draggingAccessoryId = accessory.id
            return NSItemProvider(object: accessory.id as NSString)
        }
        .reorderDrop(enabled: isEditingOverview, of: [UTType.text]) {
            AccessoryDropDelegate(
                itemId: accessory.id,
                draggingId: $draggingAccessoryId,
                order: order,
                isEditing: isEditingOverview
            )
        }
        .modifier(
            JiggleModifier(
                isEnabled: isEditingOverview,
                amplitude: 2.0,
                stableOverlayAlignment: .topTrailing
            ) {
                if isEditingOverview && isShowingResize {
                    resizeButton(for: accessory)
                        .padding(.trailing, -16)
                        .padding(.top, -16)
                        .transition(.scale.combined(with: .opacity))
                }
            }
        )
        .onChange(of: state.state) { previousState, newState in
            let wasOn = previousState == "on"
            let isNowOn = newState == "on"

            guard previousState != nil, wasOn != isNowOn else {
                seedBulbIllumination(
                    for: accessory,
                    isOn: isNowOn,
                    force: previousState == nil
                )
                return
            }
            animateBulbIllumination(for: accessory, isOn: isNowOn)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(state.name ?? accessory.fallbackName)
        .accessibilityValue(accessorySubtitle(state, kind: accessory.kind))
        .accessibilityHint(
            isUnavailable
                ? "No response"
                : accessory.kind == .mediaPlayer
                    ? "Opens media controls"
                    : "Opens brightness control"
        )
        .accessibilityAddTraits(isUnavailable ? [] : .isButton)
        .accessibilityAction {
            guard !isUnavailable, !isEditingOverview else { return }
            openDetail(accessory)
        }
        .accessibilityAction(named: "Toggle") {
            guard !isUnavailable else { return }
            animateAndToggle(accessory)
        }
    }

    private func setAccessoryInHomeView(
        _ accessoryID: String,
        isIncluded: Bool
    ) {
        if isIncluded {
            hiddenFromHomeAccessoryIDs.remove(accessoryID)
        } else {
            hiddenFromHomeAccessoryIDs.insert(accessoryID)
            favoriteAccessoryIDs.remove(accessoryID)
        }
    }

    private func toggleAccessorySummaryInclusion(_ accessoryID: String) {
        if excludedFromSummaryAccessoryIDs.contains(accessoryID) {
            excludedFromSummaryAccessoryIDs.remove(accessoryID)
        } else {
            excludedFromSummaryAccessoryIDs.insert(accessoryID)
        }
    }

    /// An "off" tile is a flat `dimmerOffSurface` fill, no material — the
    /// previous `.ultraThinMaterial` + a light tint underneath it read as a
    /// frosted, lighter-than-intended card next to Apple Home's own flat,
    /// darker off-tile treatment. Confirmed by first trying this on the
    /// security tile alone as a side-by-side comparison before applying it
    /// here, to every tile. "On" is unchanged — this was specifically an
    /// off-state mismatch, not an on-state one.
    @ViewBuilder
    private func accessorySurface<S: InsettableShape>(
        shape: S,
        isOn: Bool
    ) -> some View {
        if isOn {
            ZStack {
                shape
                    .fill(.ultraThinMaterial)

                shape
                    .fill(Palette.activeTileSurface)
            }
        } else {
            shape
                .fill(Palette.dimmerOffSurface)
        }
    }

    /// Badge shown in a tile's top-right corner while editing and selected,
    /// toggling it between its normal 1-row size and a 2-row "large" size.
    private func resizeButton(for accessory: SmartAccessory) -> some View {
        Button {
            impact(.light)
            // Lower damping gives the slight overshoot — the icon "jumps up"
            // and settles, the label slides down — like Apple Home's resize.
            withAnimation(.spring(response: 0.42, dampingFraction: 0.66)) {
                if largeTiles.contains(accessory.id) {
                    largeTiles.remove(accessory.id)
                } else {
                    largeTiles.insert(accessory.id)
                }
            }
        } label: {
            Image(
                systemName: largeTiles.contains(accessory.id)
                    ? "arrow.down.right.and.arrow.up.left"
                    : "arrow.up.left.and.arrow.down.right"
            )
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 30, height: 30)
            .shadow(color: Color.black.opacity(0.30), radius: 4, x: 0, y: 1)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Circle())
        .padding(7)
        .contentShape(Rectangle())
    }

    private func iconAccentColor(for kind: SmartAccessory.Kind) -> Color {
        switch kind {
        case .fan: Palette.activeIconBlue
        case .security: Palette.activeIconTeal
        case .mediaPlayer: Color.white.opacity(0.16)
        default: Palette.activeIconAmber
        }
    }

    private func iconGlyphTint(for kind: SmartAccessory.Kind) -> Color {
        switch kind {
        case .fan: Palette.glyphBlue
        case .security: Palette.glyphTeal
        case .mediaPlayer: Color.white.opacity(0.90)
        default: Palette.glyphAmber
        }
    }

    /// Lazily creates shared spin state only for accessories that can use it.
    /// This keeps every light tile out of the fan animation object graph while
    /// retaining one stable phase across all renderers of an actual fan.
    private func fanSpinPhase(for accessory: SmartAccessory) -> FanSpinPhase? {
        guard accessory.kind == .fan else { return nil }
        return fanSpinPhases.phase(for: accessory.id)
    }

    private func tileBulb(
        _ accessory: SmartAccessory,
        isOn: Bool,
        isUnavailable: Bool,
        illumination: Double,
        glow: Double
    ) -> some View {
        let whiteOpacity = isOn
            ? max(0.58, min(max(illumination, 0), 1))
            : min(max(illumination, 0), 1)

        // No quick-toggle for a security accessory — there's no generic
        // "on/off" HA service for `alarm_control_panel`, and disarming may
        // require a code the tile can't collect. Tapping the icon here
        // still opens the same detail as tapping the rest of the tile
        // body, it just doesn't also fire a toggle.
        let isDisabled = isUnavailable || isEditingOverview || accessory.kind == .security

        return Button {
            animateAndToggle(accessory)
        } label: {
            ZStack {
                Circle()
                    .fill(isOn ? iconAccentColor(for: accessory.kind) : Palette.offIconSurface)

                Circle()
                    .fill(Color.white.opacity(0.32 * glow))
                    .scaleEffect(CGFloat(0.64 + 0.30 * glow))
                    .blur(radius: 7)
                    .opacity(isOn ? glow : 0)

                ZStack {
                    MDIIcon(iconSlug: accessory.symbol, size: Layout.tileSymbolSize)
                        .foregroundStyle(
                            isUnavailable ? Color.white : iconGlyphTint(for: accessory.kind)
                        )
                        .opacity(isUnavailable ? 1 : 1 - whiteOpacity)

                    MDIIcon(iconSlug: accessory.symbol, size: Layout.tileSymbolSize)
                        .foregroundStyle(Color.white)
                        .opacity(isUnavailable ? 0 : whiteOpacity)
                }
                .fanSpinIfNeeded(
                    isSpinning: isOn && !isUnavailable,
                    phase: fanSpinPhase(for: accessory)
                )
                .shadow(
                    color: Color.white.opacity(isOn ? 0.56 * glow : 0),
                    radius: 7
                )

                if isUnavailable {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .offset(x: 16, y: 15)
                        .accessibilityHidden(true)
                }
            }
            .frame(width: Layout.tileIconSize, height: Layout.tileIconSize)
            .contentShape(Circle())
        }
        .buttonStyle(TileIconButtonStyle())
        .disabled(isDisabled)
        .accessibilityHidden(true)
    }

    private func accessorySubtitle(_ state: LightUIState, kind: SmartAccessory.Kind) -> String {
        guard let rawState = state.state else { return "Loading" }
        if accessoryIsUnavailable(state) {
            return "No Response"
        }
        if kind == .security {
            return alarmStatusLabel(state.alarmMode)
        }
        if kind == .mediaPlayer {
            return mediaStatusLabel(rawState)
        }
        guard rawState == "on" else { return "Off" }
        if state.supportsBrightness, let brightness = state.brightnessPercent {
            return "\(brightness)%"
        }
        return "On"
    }

    private func accessoryTileIsOn(_ state: LightUIState, kind: SmartAccessory.Kind) -> Bool {
        // Apple Home keeps media-player tiles on the dark accessory surface
        // even while playing; their status communicates activity instead of
        // borrowing the bright on-state used for lights and fans.
        kind == .mediaPlayer ? false : state.state == "on"
    }

    private func mediaStatusLabel(_ state: String?) -> String {
        switch state {
        case "playing": "Playing"
        case "paused": "Paused"
        case "buffering": "Buffering"
        case "idle": "Not Playing"
        case "on": "On"
        case "off": "Off"
        default: "Not Playing"
        }
    }

    private func tileIsLarge(_ accessory: SmartAccessory) -> Bool {
        largeTiles.contains(accessory.id)
    }

    /// Label for one of `alarmModePill`'s fixed Home/Away/Night/Off rows,
    /// and for the keypad header's "Enter code to arm Night" line — always
    /// the specific mode name, never the live/collapsed status.
    private func alarmModeLabel(_ mode: String?) -> String {
        switch mode {
        case "armed_home": "Home"
        case "armed_away": "Away"
        case "armed_night": "Night"
        default: "Off"
        }
    }

    /// The live *status* text for an `alarm_control_panel` accessory —
    /// collapses the specific arm mode into "On"/"Off" (matching every
    /// other accessory kind's own subtitle convention; which mode is
    /// active is already shown by the highlighted row in `alarmModePill`)
    /// and reads "Arming" while HA counts down through its entry/exit
    /// delay — rendered with `AlarmPulsingOpacity`'s breathing fade (see
    /// call sites) rather than an animated ellipsis. "On"/"Off" specifically
    /// (not "Armed"/"Disarmed") because the shared tile↔detail morph sizes
    /// its subtitle from a snapshot measured for whatever word happens to
    /// be showing — "Disarmed" being dramatically wider than anything
    /// every other kind's subtitle ever needed ("On"/"Off"/a percentage)
    /// is what surfaced a real but very fiddly-to-fully-eliminate
    /// handoff-precision bug in that shared system; staying within the
    /// word lengths it was actually built for sidesteps it entirely rather
    /// than chasing pixel-perfection in the morph itself. Used for the
    /// tile subtitle (`accessorySubtitle`) and the detail screen's own
    /// status text — NOT for `alarmModePill`'s row labels or the keypad
    /// header, which need the specific mode name and use `alarmModeLabel`
    /// instead.
    private func alarmStatusLabel(_ mode: String?) -> String {
        switch mode {
        case "armed_home", "armed_away", "armed_night": "On"
        case "arming", "pending": "Arming"
        case "triggered": "Triggered"
        default: "Off"
        }
    }

    /// Whether a security accessory's status text should be pulsing right
    /// now — `false` for every non-security kind. Feeds `AlarmPulsingOpacity`'s
    /// `isActive` at each subtitle call site.
    private func alarmIsTransitioning(_ accessory: SmartAccessory, _ state: LightUIState) -> Bool {
        accessory.kind == .security && (state.alarmMode == "arming" || state.alarmMode == "pending")
    }

    /// `alarmModePill`'s sliding selection capsule's own fill — muted
    /// neutral for the idle "Off" row (never colored, even while
    /// selected), amber while mid pending/arming toward an armed mode,
    /// settling into the shield icon's own teal once actually armed. The
    /// mode/state change between amber and teal isn't hand-animated here;
    /// it rides the same `withAnimation` spring the live state update
    /// already arrives wrapped in, which is what makes it a smooth
    /// crossfade rather than a hard cut.
    private func alarmSelectionFillColor(mode: String, isTransitioning: Bool) -> Color {
        if mode == "disarmed" {
            return Color.white.opacity(0.14)
        }
        return isTransitioning ? Palette.activeIconAmber : Palette.activeIconTeal
    }

    private func accessoryIsUnavailable(_ state: LightUIState) -> Bool {
        state.state == "unavailable" || state.state == "unknown"
    }

    /// Watched by an `.onChange` so the open detail screen reflects a
    /// change made *outside* the app (Apple Home, a physical switch)
    /// instead of only catching up the next time it's reopened — `nil`
    /// while no detail screen is open, so the watcher is inert then.
    private var selectedAccessoryState: LightUIState? {
        selectedAccessory.map { model.state(for: $0) }
    }

    /// `draftBrightness`/`detailBulbIllumination` are local "draft" state
    /// so dragging the dimmer pill feels immediate rather than round-tripping
    /// through the model on every frame — but that means an external change
    /// arriving in `model.states` while the detail screen is already open
    /// never reaches them on its own. If our own local action caused this
    /// update, `draftBrightness` was already set to match *before* the model
    /// write landed, so the on/off comparison below is already equal and
    /// this becomes a no-op — it only actually animates for a genuine
    /// external change.
    private func syncDetailFromRemoteChange(_ newState: LightUIState?) {
        guard let selectedAccessory, let newState else { return }
        if selectedAccessory.kind == .mediaPlayer {
            guard !isDraggingMediaVolume, let volume = newState.mediaVolume else { return }
            draftMediaVolume = volume
            return
        }
        let remoteIsOn = newState.state == "on"
        let localIsOn = draftBrightness > 0.005
        guard remoteIsOn != localIsOn else { return }

        let nextBrightness = remoteIsOn
            ? max(Double(newState.brightnessPercent ?? 100) / 100, 0.35)
            : 0
        withAnimation(.spring(duration: 0.28, bounce: 0.18)) {
            draftBrightness = nextBrightness
        }
        animateDetailBulb(isOn: remoteIsOn)
    }

    private func openDetail(_ accessory: SmartAccessory) {
        guard !accessoryIsUnavailable(model.state(for: accessory)) else {
            return
        }
        // Climate deliberately stays open underneath — tapping a fan tile
        // from inside Climate should stack the accessory detail on top of
        // it (z-order below), not close Climate out from under the user.
        // Closing the accessory later then reveals Climate again, exactly
        // as they left it, instead of dumping them back at the dashboard.

        guard selectedAccessory == nil,
              let frame = tileFrames[accessory.id],
              frame.width > 0,
              frame.height > 0 else {
            return
        }

        let state = model.state(for: accessory)
        let initialBrightness = state.state == "on"
            ? Double(state.brightnessPercent ?? 100) / 100
            : 0

        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            detailTransitionGeneration += 1
            sourceFrame = frame
            sourceLabelFrames = tileLabelFrames[accessory.id]
                ?? AccessoryLabelFrames()
            draftBrightness = initialBrightness
            draftMediaVolume = state.mediaVolume ?? 0
            isDraggingMediaVolume = false
            draftColor = state.color
            detailBulbTransitionGeneration += 1
            detailBulbIllumination = initialBrightness > 0.005 ? 1 : 0
            detailBulbGlow = 0
            dimmerOverscroll = 0
            selectedColorPreset = nil
            showingColorPicker = false
            accessorySettingsTarget = nil
            morphProgress = 0
            // Opening a new detail supersedes ANY tile still mid-close, not
            // just a reopen of the same one — otherwise the previous tile's
            // departing overlay keeps running its own independent close
            // animation (now visible in the foreground, not masked by the
            // backdrop blur the way it used to be) instead of receding into
            // the dashboard immediately like every other unselected tile.
            // Since this is inside a `disablesAnimations` transaction, the
            // superseded tile's overlay simply vanishes and its real grid
            // tile reappears in the same instant — a clean handoff, not a
            // pop, because both are hidden/shown in the same disabled frame.
            departingDetails.removeAll()
            selectedAccessory = accessory
        }
        // `CasaGlowHaptics.impact` itself dispatches the actual engine call
        // asynchronously, so firing it here — like every other tap handler
        // in this file — no longer risks stalling this transaction on a
        // cold/idled-out haptic engine restart.
        CasaGlowHaptics.shared.impact(.rigid)
        let openingGeneration = detailTransitionGeneration

        Task { @MainActor in
            await Task.yield()
            guard selectedAccessory?.id == accessory.id,
                  detailTransitionGeneration == openingGeneration else { return }
            withAnimation(CasaGlowMotion.detailEnter) {
                morphProgress = 1
            }
        }
    }

    private func closeDetail() {
        guard let accessory = selectedAccessory else { return }
        // While a chip is open, `tileFrames`/`tileLabelFrames` only ever
        // reflect that chip's own copy of a tile (the dashboard's copy has
        // its writes zeroed out via `.transformPreference` — see the
        // dashboard content group), so `openChipKind` right now reliably
        // tells us which surface this detail's `sourceFrame` actually came
        // from.
        let sourceChipKind = openChipKind
        let departing = DepartingDetail(
            accessory: accessory,
            sourceFrame: sourceFrame,
            sourceLabelFrames: sourceLabelFrames,
            sourceScrollOffset: sourceChipKind != nil ? chipScrollOffset : dashboardScrollOffset,
            sourceChipKind: sourceChipKind,
            brightness: draftBrightness,
            bulbIllumination: detailBulbIllumination,
            bulbGlow: detailBulbGlow,
            progress: 1
        )

        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            detailTransitionGeneration += 1
            departingDetails.append(departing)
            selectedAccessory = nil
            morphProgress = 0
        }

        Task { @MainActor in
            await Task.yield()
            guard let index = departingDetails.firstIndex(where: {
                $0.id == departing.id
            }) else { return }

            withAnimation(
                CasaGlowMotion.detailExit,
                completionCriteria: .removed
            ) {
                departingDetails[index].progress = 0
            } completion: {
                var completionTransaction = Transaction()
                completionTransaction.disablesAnimations = true
                withTransaction(completionTransaction) {
                    departingDetails.removeAll { $0.id == departing.id }
                }
            }
        }
    }

    /// Opens `kind`'s full-screen chip detail — the generic replacement for
    /// what used to be Climate-only `openClimate()`. Any kind with
    /// `opensChipDetail == true` gets the exact same title-collapse,
    /// pill-lift, background-scale, and entrance treatment through this one
    /// entry point; there's nothing left to hand-wire per chip.
    private func openChip(_ kind: StatusPillKind) {
        guard pillFramesReady.contains(kind) else { return }

        // A different chip is already open — switch directly to this one
        // instead of closing and reopening. `switchChip` deliberately never
        // touches `chipMorphProgress`, so the overlay stays mounted exactly
        // as-is and only its content swaps.
        if let currentKind = openChipKind {
            guard currentKind != kind else { return }
            switchChip(to: kind)
            return
        }

        if selectedAccessory != nil { closeDetail() }

        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            chipTransitionGeneration += 1
            chipMorphProgress = 0
            departingChip = nil
            // A dashboard tile closed just before this can still be
            // mid-departure (its shrink-back overlay renders above the
            // chip's own zIndex, same reasoning as `openDetail`'s identical
            // clear) — without this, tapping a chip right after closing an
            // ordinary tile left that tile's ghost floating over the chip's
            // content until its own animation happened to finish on its
            // own.
            departingDetails.removeAll()
            openChipKind = kind
            // Fresh baseline every open — `chipContent`'s ScrollView is
            // torn down and rebuilt each time (it's gated on `openChipKind`
            // further up), so its first-read content-inset quirk needs
            // re-capturing rather than reusing a stale value.
            chipScrollBaseline = nil
            chipScrollOffset = 0
            // Concrete x seed BEFORE the chip's own pill-row copy first
            // renders — the freshly-mounted `ScrollView` takes its
            // initial position from this binding, and only a
            // programmatically-configured point survives in it (see
            // `pillRowScrollPosition`'s doc comment).
            pillRowScrollPosition.scrollTo(x: pillRowOffsetX)
        }
        CasaGlowHaptics.shared.impact(.rigid)
        let openingGeneration = chipTransitionGeneration
        if kind == .security {
            Task { await model.refreshSecurityActivity() }
        }

        Task { @MainActor in
            await Task.yield()
            guard openChipKind == kind,
                  chipTransitionGeneration == openingGeneration else { return }
            withAnimation(CasaGlowMotion.detailEnter) {
                chipMorphProgress = 1
            }
        }
    }

    /// Switches directly from one open chip to another — no close/open
    /// morph, no ZStack teardown. The root `if let openChipKind {
    /// chipMorphOverlay(kind: openChipKind, ...) }` branch stays mounted
    /// the whole time; changing `openChipKind`'s associated value just
    /// re-renders that same subtree with the new kind, so
    /// `chipTopContent`/`chipEntityContent` swap in place. Leaving
    /// `chipMorphProgress` untouched (still at 1 from the chip that was
    /// already open) is what makes the swap instant instead of replaying
    /// the slide/fade entrance.
    private func switchChip(to kind: StatusPillKind) {
        if selectedAccessory != nil { closeDetail() }

        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            chipTransitionGeneration += 1
            departingDetails.removeAll()
            openChipKind = kind
            // Fresh scroll/title state for the newly-shown content — its
            // scroll position and title width have nothing to do with
            // whatever the previous chip's were.
            chipScrollBaseline = nil
            chipScrollOffset = 0
            chipTitleRestSize = .zero
        }
        CasaGlowHaptics.shared.impact(.rigid)
        if kind == .security {
            Task { await model.refreshSecurityActivity() }
        }
    }

    /// Closes whichever chip is currently open — the generic replacement
    /// for what used to be Climate-only `closeClimate()`.
    private func closeChip() {
        guard let kind = openChipKind else { return }
        // Belt-and-braces against any remaining path that might call this
        // while an accessory is stacked on top of the chip — `openChip`
        // already closes a live detail before opening (see above), so
        // guarding the reverse here keeps the two symmetric: a chip is
        // never closed out from under a detail that's still showing.
        // `departingDetails.isEmpty` closes the fast-retap hole: while a
        // detail is still shrinking back into its tile, that tile renders
        // at `.opacity(0)` (it's hidden so the departing card can land in
        // its spot) — and a zero-opacity view is skipped by hit-testing
        // entirely, so a quick tap on the tile falls through to the chip's
        // background dismiss-catcher instead of the tile's own Button.
        // Without this guard, that stray fall-through closed the chip and
        // dumped the user back at the dashboard; with it, the tap is a
        // no-op and the very next tap (tile visible again) reopens the
        // detail as intended.
        guard selectedAccessory == nil, departingDetails.isEmpty else { return }
        let departing = DepartingChip(kind: kind, progress: 1)

        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            chipTransitionGeneration += 1
            departingChip = departing
            openChipKind = nil
            chipMorphProgress = 0
            // The user may have scrolled the chip's own copy while it was
            // open; the inline copy never moved under it (a user drag
            // nils the shared position rather than driving the other
            // instance — see `pillRowScrollPosition`'s doc comment).
            // Snap the inline copy — and the departing ghost, which
            // mounts right after this — to the final offset before the
            // crossfade so neither jumps back to its own stale position.
            pillRowScrollPosition.scrollTo(x: pillRowOffsetX)
        }

        Task { @MainActor in
            await Task.yield()
            guard departingChip != nil else { return }
            withAnimation(
                CasaGlowMotion.detailExit,
                completionCriteria: .removed
            ) {
                departingChip?.progress = 0
            } completion: {
                var completionTransaction = Transaction()
                completionTransaction.disablesAnimations = true
                withTransaction(completionTransaction) {
                    departingChip = nil
                }
            }
        }
    }

    private func morphOverlay(
        for accessory: SmartAccessory,
        size: CGSize,
        safeArea: EdgeInsets,
        presentedProgress: CGFloat? = nil
    ) -> some View {
        let state = model.state(for: accessory)
        let isOn = draftBrightness > 0.005
        let rawProgress = presentedProgress ?? morphProgress
        let progress = min(max(rawProgress, 0), 1)
        let controlsOpacity = ramp(progress, from: 0.90, to: 0.985)
        let destination = detailDestinationFrame(
            for: accessory,
            in: size,
            safeArea: safeArea
        )
        let currentFrame = sourceFrame.interpolated(to: destination, progress: progress)
        let currentCorner = interpolate(
            from: Layout.tileCorner,
            to: Layout.dimmerCorner,
            progress: progress
        )

        return ZStack {
            if accessory.kind == .mediaPlayer {
                mediaPlayerSurface(
                    accessory: accessory,
                    state: state,
                    frame: currentFrame,
                    cornerRadius: currentCorner,
                    progress: progress,
                    destinationFrame: destination,
                    isInteractive: true
                )
            } else if accessory.kind == .security {
                // The pill itself IS the Home/Away/Night/Off control for
                // security — not `morphingSurface`'s brightness-fill card
                // plus a separate row of buttons underneath it. Same
                // `currentFrame`/`currentCorner` growth as every other
                // kind's pill, different content inside.
                alarmModePill(
                    accessory: accessory,
                    state: state,
                    frame: currentFrame,
                    cornerRadius: currentCorner,
                    progress: progress
                )
            } else {
                morphingSurface(
                    accessory: accessory,
                    state: state,
                    isOn: isOn,
                    frame: currentFrame,
                    renderedBrightness: draftBrightness,
                    renderedOverscroll: dimmerOverscroll,
                    cornerRadius: currentCorner,
                    progress: progress
                )
            }

            // Every kind gets the same matched-geometry icon, security
            // included — omitting it for security left no icon animating
            // between the tile and the open detail at all, so the tile's
            // own (separately hidden while `isSelected`) icon and this
            // overlay's departing copy were both invisible during the
            // close transition, then popped back in out of sync once
            // `isSelected` cleared. `onToggle` already no-ops for security
            // (see `toggleDetailPower`), so reusing this unmodified is
            // safe — tapping the icon just does nothing, same as before.
            ContinuousAccessoryBulb(
                progress: rawProgress,
                accessory: accessory,
                state: state,
                isOn: isOn,
                isLarge: tileIsLarge(accessory),
                morphSourceFrame: sourceFrame,
                destinationFrame: destination,
                renderedBrightness: draftBrightness,
                renderedOverscroll: dimmerOverscroll,
                renderedBulbIllumination: detailBulbIllumination,
                renderedBulbGlow: detailBulbGlow,
                containerSize: size,
                fanSpinPhase: fanSpinPhase(for: accessory),
                bulbIllumination: bulbIllumination,
                bulbGlow: bulbGlow,
                onToggle: { toggleDetailPower(accessory, state: state, isOn: isOn) }
            )
            .opacity(
                accessory.kind == .security
                    ? 1 - alarmPillContentOpacity(progress: rawProgress)
                    : accessory.kind == .mediaPlayer
                        ? 1 - ramp(progress, from: 0.52, to: 0.76)
                        : 1
            )

            AlarmPulsingOpacity(isActive: alarmIsTransitioning(accessory, state)) { pulse in
                ContinuousAccessoryLabel(
                    progress: rawProgress,
                    title: state.name ?? accessory.fallbackName,
                    subtitle: accessory.kind == .security
                        ? alarmStatusLabel(state.alarmMode)
                        : accessory.kind == .mediaPlayer
                            ? mediaStatusLabel(state.state)
                        : !state.supportsBrightness
                            ? (isOn ? "On" : "Off")
                            : isOn
                                ? "\(Int((draftBrightness * 100).rounded()))%"
                                : "Off",
                    sourceFrame: sourceFrame,
                    sourceLabelFrames: sourceLabelFrames,
                    containerSize: size,
                    sourceIsLarge: tileIsLarge(accessory),
                    sourceIsOn: accessoryTileIsOn(state, kind: accessory.kind),
                    subtitlePulseOpacity: pulse
                )
            }

            if accessory.kind != .security,
               accessory.kind != .mediaPlayer,
               state.supportsColor || state.supportsColorTemperature {
                detailColorControls(
                    accessory: accessory,
                    state: state,
                    size: size,
                    safeArea: safeArea,
                    opacity: controlsOpacity
                )
            }

            detailSettingsButton(
                size: size,
                safeArea: safeArea,
                opacity: controlsOpacity
            )
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityAction(.escape) {
            closeDetail()
        }
    }

    private func departingMorphOverlay(
        _ departing: DepartingDetail,
        size: CGSize,
        safeArea: EdgeInsets
    ) -> some View {
        let accessory = departing.accessory
        let state = model.state(for: accessory)
        let progress = min(max(departing.progress, 0), 1)
        // `sourceFrame` was captured in root/screen coordinates. Once the
        // source surface becomes interactive again, compensate it by the
        // exact content-offset delta — the dashboard's own scroll for a
        // dashboard-opened detail, or the open chip's for one opened from
        // inside a chip (which regains hit-testing the instant
        // `selectedAccessory` clears, before this departing card finishes
        // animating away; see `chipMorphOverlay`). This is synchronous with
        // each ScrollView's own geometry callback and avoids waiting for
        // preference frames to make another layout pass.
        let scrollDelta = departing.sourceChipKind != nil
            ? chipScrollOffset - departing.sourceScrollOffset
            : dashboardScrollOffset - departing.sourceScrollOffset
        let liveSourceFrame = departing.sourceFrame.offsetBy(
            dx: 0,
            dy: -scrollDelta
        )
        let liveSourceLabelFrames = AccessoryLabelFrames(
            title: departing.sourceLabelFrames.title.offsetBy(
                dx: 0,
                dy: -scrollDelta
            ),
            subtitle: departing.sourceLabelFrames.subtitle.offsetBy(
                dx: 0,
                dy: -scrollDelta
            )
        )
        let controlsOpacity = ramp(progress, from: 0.90, to: 0.985)
        let destination = detailDestinationFrame(
            for: accessory,
            in: size,
            safeArea: safeArea
        )
        let currentFrame = liveSourceFrame.interpolated(
            to: destination,
            progress: progress
        )
        let currentCorner = interpolate(
            from: Layout.tileCorner,
            to: Layout.dimmerCorner,
            progress: progress
        )

        return ZStack {
            if accessory.kind == .mediaPlayer {
                mediaPlayerSurface(
                    accessory: accessory,
                    state: state,
                    frame: currentFrame,
                    cornerRadius: currentCorner,
                    progress: progress,
                    destinationFrame: destination,
                    isInteractive: false
                )
            } else if accessory.kind == .security {
                alarmModePill(
                    accessory: accessory,
                    state: state,
                    frame: currentFrame,
                    cornerRadius: currentCorner,
                    progress: progress
                )
            } else {
                morphingSurface(
                    accessory: accessory,
                    state: state,
                    isOn: departing.brightness > 0.005,
                    frame: currentFrame,
                    renderedBrightness: departing.brightness,
                    renderedOverscroll: 0,
                    cornerRadius: currentCorner,
                    progress: progress
                )
            }

            // Same reasoning as `morphOverlay` — every kind gets the same
            // matched-geometry icon here too, so the departing copy and
            // the tile's own restored icon stay in sync through the whole
            // close animation instead of both being invisible then
            // popping back in together.
            ContinuousAccessoryBulb(
                progress: departing.progress,
                accessory: accessory,
                state: state,
                isOn: departing.brightness > 0.005,
                isLarge: tileIsLarge(accessory),
                morphSourceFrame: liveSourceFrame,
                destinationFrame: destination,
                renderedBrightness: departing.brightness,
                renderedOverscroll: 0,
                renderedBulbIllumination: departing.bulbIllumination,
                renderedBulbGlow: departing.bulbGlow,
                containerSize: size,
                fanSpinPhase: fanSpinPhase(for: accessory),
                bulbIllumination: bulbIllumination,
                bulbGlow: bulbGlow,
                onToggle: {}
            )
            .opacity(
                accessory.kind == .security
                    ? 1 - alarmPillContentOpacity(progress: departing.progress)
                    : accessory.kind == .mediaPlayer
                        ? 1 - ramp(progress, from: 0.52, to: 0.76)
                        : 1
            )

            AlarmPulsingOpacity(isActive: alarmIsTransitioning(accessory, state)) { pulse in
                ContinuousAccessoryLabel(
                    progress: departing.progress,
                    title: state.name ?? accessory.fallbackName,
                    subtitle: accessory.kind == .security
                        ? alarmStatusLabel(state.alarmMode)
                        : accessory.kind == .mediaPlayer
                            ? mediaStatusLabel(state.state)
                        : !state.supportsBrightness
                            ? (departing.brightness > 0.005 ? "On" : "Off")
                            : departing.brightness > 0.005
                                ? "\(Int((departing.brightness * 100).rounded()))%"
                                : "Off",
                    sourceFrame: liveSourceFrame,
                    sourceLabelFrames: liveSourceLabelFrames,
                    containerSize: size,
                    sourceIsLarge: tileIsLarge(accessory),
                    sourceIsOn: accessoryTileIsOn(state, kind: accessory.kind),
                    subtitlePulseOpacity: pulse
                )
            }

            if accessory.kind != .security,
               accessory.kind != .mediaPlayer,
               state.supportsColor || state.supportsColorTemperature {
                detailColorControls(
                    accessory: accessory,
                    state: state,
                    size: size,
                    safeArea: safeArea,
                    opacity: controlsOpacity
                )
            }

            detailSettingsButton(
                size: size,
                safeArea: safeArea,
                opacity: controlsOpacity
            )
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .accessibilityHidden(true)
    }

    private func chipMorphOverlay(
        kind: StatusPillKind,
        size: CGSize,
        safeArea: EdgeInsets,
        presentedProgress: CGFloat? = nil
    ) -> some View {
        let rawProgress = presentedProgress ?? chipMorphProgress
        let progress = min(max(rawProgress, 0), 1)

        return chipContent(kind: kind, size: size, safeArea: safeArea, progress: progress)
            // `selectedAccessory == nil` matters as much as `progress > 0.92`
            // here — `chipContent` ends in a full-screen tap catcher
            // (`onTapGesture { closeChip() }`, since chips have no close
            // button). With an accessory detail stacked on top of the chip,
            // leaving this hit-testable let every tap outside the detail
            // card fall through to the chip's OWN catcher instead of the
            // scrim underneath — so dismissing the detail silently closed
            // the chip instead, the detail itself never actually dismissed,
            // and the next tap (now reaching the scrim, chip gone) closed
            // the detail as a bare tile-shaped card floating over the empty
            // dashboard. Disabling the chip's hit-testing while an accessory
            // is live routes those taps to the scrim's own dispatcher, which
            // already closes whichever is topmost correctly.
            .allowsHitTesting(selectedAccessory == nil && progress > 0.92)
            // Fades away while an accessory detail is stacked on top —
            // otherwise the chip's own title/pills/content stay fully
            // sharp and visible underneath the accessory's small
            // pill-shaped brightness card instead of receding the way the
            // dashboard itself does behind any other detail. Opacity only,
            // deliberately no `.blur()` here: animating blur radius on a
            // subtree that includes Climate's sensor row's custom-drawn
            // dials forces repeated offscreen rasterization, and that dial
            // content was coming back blank or wrongly scaled once the
            // radius returned to 0 — the "big gap" / "dials disappear or
            // render huge" bug reported after an open→close→scroll cycle.
            .opacity(1 - Double(accessoryBackdropProgress))
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .accessibilityElement(children: .contain)
            .accessibilityAction(.escape) {
                guard selectedAccessory == nil else { return }
                closeChip()
            }
    }

    private func departingChipMorphOverlay(
        _ departing: DepartingChip,
        size: CGSize,
        safeArea: EdgeInsets
    ) -> some View {
        let progress = min(max(departing.progress, 0), 1)

        return chipContent(kind: departing.kind, size: size, safeArea: safeArea, progress: progress)
            // No `.blur()` here either — see the matching note in
            // `chipMorphOverlay`.
            .opacity(1 - Double(accessoryBackdropProgress))
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .accessibilityHidden(true)
            // A ghost — this renders its own copy of every entity tile via
            // `chipContent` → `chipEntityContent` while the chip closes,
            // and (unlike the live overlay) is never the copy anything
            // should read a source frame from. Zero it out unconditionally
            // rather than gating on `openChipKind` (which is already nil
            // by the time this departing copy exists).
            .transformPreference(AccessoryFramePreferenceKey.self) { $0 = [:] }
            .transformPreference(AccessoryLabelFramePreferenceKey.self) { $0 = [:] }
    }

    // MARK: - Chip content (generic: title, top content, entity list)

    /// Real Apple Home never grows a card for this transition (confirmed by
    /// frame-by-frame pixel comparison against a source recording) — the
    /// tapped pill stays put and just recolors, and this content fades
    /// directly onto the dashboard behind it, which is separately blurred
    /// and scaled down by the shared `detailBackdropProgress` group. So
    /// unlike the tile-detail system's `morphOverlay`, there's no card
    /// surface or frame interpolation here at all — just two independent
    /// fades: the title crossfades in place (no slide), the body content
    /// (top content + entity list) fades in with a slide-up, starting
    /// immediately rather than waiting on a card to finish growing.
    ///
    /// The title/pill header itself is NOT fixed — a source recording
    /// showed the title collapsing into a small centered title exactly like
    /// "CasaGlow" does on the dashboard (`floatingTitle`), with the pill row
    /// riding along, settling into a sticky header with it once collapsed
    /// while the content scrolls underneath. This mirrors that exact
    /// mechanism: the scroll content below only reserves invisible space
    /// for the header (like the dashboard's own invisible title
    /// placeholder), and `chipFloatingHeader` draws the real,
    /// continuously-collapsing title + pill row on top of it.
    ///
    /// Generic across every `StatusPillKind` with `opensChipDetail == true`
    /// — this function owns the ANIMATION (collapse, lift, fade, slide,
    /// dismiss routing, ghost cleanup), not the CONTENT. What actually
    /// renders inside comes from `chipTopContent(for:)`/
    /// `chipEntityContent(for:)`, so a new interactive chip only needs a
    /// case in those two functions, never a change here.
    private func chipContent(kind: StatusPillKind, size: CGSize, safeArea: EdgeInsets, progress: CGFloat) -> some View {
        let titleOpacity = ramp(progress, from: 0, to: 0.25)
        let bodyOpacity = ramp(progress, from: 0, to: 0.65)
        // Apple Home's own two treatments for this content are different,
        // not one shared fade+slide: the top content (e.g. Climate's
        // temp/humidity/fan bar) only fades in place, while the entity list
        // underneath it slides up from off the bottom of the screen as it
        // fades. A fixed offset only looked like a mid-screen nudge — the
        // entity list's own rest position is already partway down the
        // screen, so its start position needs to clear the FULL screen
        // height below that (not just a fixed distance) to actually
        // originate from beyond the bottom edge rather than the middle.
        let entitySlideOffset = (1 - bodyOpacity) * size.height
        let collapse = chipHeaderCollapseProgress

        return ZStack(alignment: .topLeading) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    // Invisible — reserves layout space and reports its own
                    // intrinsic size (`chipTitleRestSize`) for
                    // `chipFloatingHeader` to center from, exactly
                    // mirroring `dashboardHeader`'s own invisible "CasaGlow"
                    // placeholder. Must measure this kind's own title, not
                    // reuse `titleRestSize` — that's "CasaGlow"'s width, and
                    // centering a shorter string on a point computed from a
                    // longer one's width shifts it visibly off.
                    Text(kind.title)
                        .font(.system(size: largeTitleFontSize, weight: .bold))
                        .opacity(0)
                        .accessibilityHidden(true)
                        .onGeometryChange(for: CGSize.self) { proxy in
                            proxy.size
                        } action: { newValue in
                            if newValue != .zero {
                                chipTitleRestSize = newValue
                            }
                        }
                        .padding(.bottom, pillRowTopGap)
                    Color.clear.frame(height: Layout.statusPillHeight)

                    VStack(alignment: .leading, spacing: 24) {
                        chipTopContent(for: kind)
                            .opacity(bodyOpacity)

                        chipEntityContent(for: kind)
                            .opacity(bodyOpacity)
                            .offset(y: entitySlideOffset)
                    }
                    .padding(.top, 24)
                }
                .padding(.horizontal, Layout.pageInset)
                .padding(.top, safeArea.top + titleTopOffset(safeAreaTop: safeArea.top))
                .padding(.bottom, 32)
                .frame(maxWidth: .infinity, minHeight: size.height, alignment: .topLeading)
                // Dismiss-tap catcher lives BEHIND this content, not as a
                // modifier on the ancestor ZStack that also hosts entity
                // tile `Button`s — a full-screen `onTapGesture` on a
                // container that CONTAINS interactive descendants is
                // arbitrated (SwiftUI decides which gesture wins), not
                // spatially routed, and that arbitration is what let a
                // retapped tile intermittently lose to this catcher and
                // close the chip instead of reopening the tile's detail.
                // As a background sibling, taps over a tile hit the tile
                // (topmost at that point) and only taps that land nowhere
                // else reach this layer at all — no race.
                .background {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture {
                            closeChip()
                        }
                }
            }
            .scrollIndicators(.hidden)
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.contentOffset.y + geometry.contentInsets.top
            } action: { _, newValue in
                // 1:1 with the finger, same as `dashboardScrollOffset` —
                // any implicit animation here makes the collapsing header
                // visibly lag behind the actual scroll position.
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    if chipScrollBaseline == nil {
                        chipScrollBaseline = newValue
                    }
                    chipScrollOffset = newValue - (chipScrollBaseline ?? newValue)
                }
            }

            chipCollapsedBar(safeAreaTop: safeArea.top, collapse: collapse)
                .opacity(titleOpacity)

            chipFloatingHeader(kind: kind, size: size, safeArea: safeArea, collapse: collapse)
                .opacity(titleOpacity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        // Root-level overlay outside the `NavigationStack`; without this
        // SwiftUI adds its own top safe-area inset on top of the explicit
        // `safeArea.top + titleTopOffset(...)` header padding, double-counting
        // it and pushing the whole view down by a safe-area's worth.
        .ignoresSafeArea()
        // No close button — matches real Apple Home, which dismisses on a tap
        // anywhere outside an interactive element (a pill or entity tile).
        // The actual tap catcher lives as a background sibling behind the
        // scroll content above, not here — see the comment at its
        // `.background`.
    }

    /// The chip's own top content, fading in place (no slide) — Climate's
    /// temp/humidity/fan sensor row today. A kind with nothing to show here
    /// (or one that hasn't opted into `opensChipDetail` yet) gets
    /// `EmptyView()`.
    @ViewBuilder
    private func chipTopContent(for kind: StatusPillKind) -> some View {
        switch kind {
        case .climate:
            climateSensorRow
        case .lights:
            EmptyView()
        case .security:
            securityTopContent
        case .speakersAndTVs:
            EmptyView()
        }
    }

    /// The chip's own entity list, sliding up from off the bottom of the
    /// screen as it fades in — Climate's room-grouped fan tiles, Lights'
    /// room-grouped bulbs. A kind with nothing to show here (or one that
    /// hasn't opted into `opensChipDetail` yet) gets `EmptyView()`.
    @ViewBuilder
    private func chipEntityContent(for kind: StatusPillKind) -> some View {
        switch kind {
        case .climate:
            if !climateFanGroups.isEmpty {
                climateEntityList
            } else if climateSensorItems.isEmpty {
                climateEmptyState
            }
        case .lights:
            if !lightsRoomGroups.isEmpty {
                lightsEntityList
            } else {
                lightsEmptyState
            }
        case .security:
            if !securityRoomGroups.isEmpty {
                securityEntityList
            } else {
                securityEmptyState
            }
        case .speakersAndTVs:
            if !speakersRoomGroups.isEmpty {
                speakersEntityList
            } else {
                speakersEmptyState
            }
        }
    }

    /// A soft fade panel that appears as Climate's own content scrolls, so
    /// content underneath melts into the background instead of hitting a
    /// hard edge as it passes behind the sticky title/pill header. Climate's
    /// own twin of the dashboard's `collapsedTitleBar` — kept as a separate
    /// small function (rather than parameterizing and sharing that one)
    /// since the two are visually identical but driven by independent
    /// scroll/progress state, and duplicating ~15 lines here is lower risk
    /// than threading a new parameter through the dashboard's own working
    /// call site.
    private func chipCollapsedBar(safeAreaTop: CGFloat, collapse: CGFloat) -> some View {
        let topColor = Palette.backgroundGradientColors.first ?? .black

        return ZStack {
            Rectangle()
                .fill(.ultraThinMaterial)

            LinearGradient(
                colors: [topColor, topColor.opacity(0)],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .mask(
            LinearGradient(
                stops: [
                    .init(color: .black, location: 0),
                    .init(color: .black, location: 0.35),
                    .init(color: .clear, location: 1)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        )
        .frame(
            height: safeAreaTop + collapsedBarContentHeight + collapsedFadeExtraSpread
        )
        .frame(maxWidth: .infinity)
        .opacity(collapse)
        .ignoresSafeArea(edges: .top)
        .allowsHitTesting(false)
    }

    /// The "Climate" title and the real, interactive pill row, continuously
    /// translated (and the title scaled) between resting below where the
    /// title sits and a small, centered, sticky position — exactly mirroring
    /// `floatingTitle`'s own rest-to-collapsed interpolation, extended to
    /// also carry the pill row along beneath it. Unlike `floatingTitle`,
    /// this view lives inside a subtree that `.ignoresSafeArea()`s, so its
    /// coordinate space is screen-absolute rather than already safe-area-
    /// relative — every position here explicitly includes `safeArea.top`
    /// where `floatingTitle` gets that for free.
    private func chipFloatingHeader(kind: StatusPillKind, size: CGSize, safeArea: EdgeInsets, collapse: CGFloat) -> some View {
        let collapsedTitleHeight = collapsedTitleFontSize * 1.2
        let collapsedCenterY = safeArea.top
            + (measuredNavBarHeight > 0 ? measuredNavBarHeight / 2 : collapsedBarContentHeight / 2)
        let collapsedTitleCenter = CGPoint(x: size.width / 2, y: collapsedCenterY)
        let restTitleCenter = CGPoint(
            x: Layout.pageInset + chipTitleRestSize.width / 2,
            y: safeArea.top + titleTopOffset(safeAreaTop: safeArea.top) + chipTitleRestSize.height / 2
        )
        let titleCenter = CGPoint(
            x: interpolate(from: restTitleCenter.x, to: collapsedTitleCenter.x, progress: collapse),
            y: interpolate(from: restTitleCenter.y, to: collapsedTitleCenter.y, progress: collapse)
        )
        let fontSize = interpolate(from: largeTitleFontSize, to: collapsedTitleFontSize, progress: collapse)

        let restPillTop = restTitleCenter.y + chipTitleRestSize.height / 2 + pillRowTopGap
        let collapsedPillTop = collapsedTitleCenter.y + collapsedTitleHeight / 2 + pillRowTopGap
        let pillTop = interpolate(from: restPillTop, to: collapsedPillTop, progress: collapse)

        // `collapse` clamps out negative scroll (`min(max(...,0),1)` in
        // `chipHeaderCollapseProgress`), which is correct for the
        // collapse itself — the title shouldn't grow past its rest size —
        // but it also silently ate the rubber-band: pulling down past the
        // top of the list is a source recording showed this same header
        // translating down with the rest of the content, springing back on
        // release, exactly like the sensor/fan content already does for
        // free as real scroll content. This restores that by translating
        // the header down by however far `chipScrollOffset` has gone
        // negative — zero the rest of the time, since it only activates
        // below the rest position.
        let overscrollTranslation = max(-chipScrollOffset, 0)

        return ZStack(alignment: .topLeading) {
            Text(kind.title)
                .font(.system(size: fontSize, weight: .bold))
                .foregroundStyle(.white)
                .position(x: titleCenter.x, y: titleCenter.y + overscrollTranslation)

            homeStatusBar(tracksOpeningPillFrame: false)
                .padding(.horizontal, Layout.pageInset)
                .padding(.top, pillTop + overscrollTranslation)
                .frame(width: size.width, alignment: .topLeading)
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .allowsHitTesting(true)
    }

    // MARK: - Sensor row (dial for ranged readings, bare glyph for fan)

    private struct ClimateSensorItem: Identifiable {
        let id: String
        let symbol: String
        let title: String
        let value: String
        let isDial: Bool
        /// Marker-dot position along the dial's 0–100 arc (see
        /// `ClimateDial.fraction`) — the max reading over that kind's
        /// sensors, normalized against 100.
        var dialFraction: Double = 1
        /// Non-nil for temperature/humidity — taps open
        /// `sensorDetailSheet`, listing every individual sensor that feeds
        /// this item's aggregated range. `nil` for the fan item, which has
        /// nothing equivalent to open (its own entities are already the
        /// chip's entity list right below, not a separate sub-list).
        var kind: ClimateSensorReading.Kind?
    }

    /// `model.climateSensors` with anything toggled off via "Include in
    /// Home Summaries" (`sensorSettingsSheet`) removed — every aggregate
    /// below (range text, dial fraction, pill value) is built from this,
    /// never the model's own unfiltered list, so an excluded sensor's
    /// individual tile still shows in `sensorDetailSheet` but stops
    /// affecting the summary.
    private var includedClimateSensors: [ClimateSensorReading] {
        model.climateSensors.filter { !excludedClimateSensorIDs.contains($0.id) }
    }

    private func formattedDegreeRange(_ range: ClosedRange<Double>) -> String {
        let lo = Int(range.lowerBound.rounded())
        let hi = Int(range.upperBound.rounded())
        return lo == hi ? "\(lo)°" : "\(lo)°–\(hi)°"
    }

    private func formattedPercentRange(_ range: ClosedRange<Double>) -> String {
        let lo = Int(range.lowerBound.rounded())
        let hi = Int(range.upperBound.rounded())
        return lo == hi ? "\(lo)%" : "\(lo)–\(hi)%"
    }

    private var localTemperatureRangeText: String? {
        let values = includedClimateSensors.filter { $0.kind == .temperature }.map(\.value)
        guard let lo = values.min(), let hi = values.max() else { return nil }
        return formattedDegreeRange(lo...hi)
    }

    private var localHumidityRangeText: String? {
        let values = includedClimateSensors.filter { $0.kind == .humidity }.map(\.value)
        guard let lo = values.min(), let hi = values.max() else { return nil }
        return formattedPercentRange(lo...hi)
    }

    /// The dashboard/Climate pill's own summary value — mirrors
    /// `model.climatePillValue`'s exact fallback order (temperature, then
    /// humidity, then fan), just built from the exclusion-aware locals
    /// instead of the model's unfiltered aggregate.
    private var localClimatePillValue: String? {
        localTemperatureRangeText ?? localHumidityRangeText ?? localFanSummaryText
    }

    private var localFanSummaryText: String? {
        guard !summaryClimateFans.isEmpty else { return nil }
        let onCount = summaryClimateFans.filter {
            model.state(for: $0).state == "on"
        }.count
        guard summaryClimateFans.count > 1 else {
            return onCount > 0 ? "On" : "Off"
        }
        return "\(onCount) on"
    }

    private var localFanSummaryTitle: String {
        summaryClimateFans.count == 1 ? "Fan" : "Fans"
    }

    private var climateSensorItems: [ClimateSensorItem] {
        var items: [ClimateSensorItem] = []
        if let text = localTemperatureRangeText {
            let maxTemperature = includedClimateSensors
                .filter { $0.kind == .temperature }
                .map(\.value)
                .max() ?? 0
            items.append(ClimateSensorItem(
                id: "temperature",
                symbol: "thermometer.medium",
                title: "Temperature",
                value: text,
                isDial: true,
                dialFraction: maxTemperature / 100,
                kind: .temperature
            ))
        }
        if let text = localHumidityRangeText {
            let maxHumidity = includedClimateSensors
                .filter { $0.kind == .humidity }
                .map(\.value)
                .max() ?? 0
            items.append(ClimateSensorItem(
                id: "humidity",
                symbol: "humidity.fill",
                title: "Humidity",
                value: text,
                isDial: true,
                dialFraction: maxHumidity / 100,
                kind: .humidity
            ))
        }
        if let text = localFanSummaryText {
            items.append(
                ClimateSensorItem(
                    id: "fan",
                    symbol: "fanblades.fill",
                    title: localFanSummaryTitle,
                    value: text,
                    isDial: false
                )
            )
        }
        return items
    }

    @ViewBuilder
    private var climateSensorRow: some View {
        if !climateSensorItems.isEmpty {
            // Horizontal ScrollView, not a plain HStack: with three items
            // plus long range values ("15°–28°") the row can exceed the
            // screen width, and a bare HStack responds by compressing every
            // column until the labels wrap vertically mid-word. Scrolling
            // sideways is how the pill row above already handles the same
            // overflow.
            ScrollView(.horizontal) {
                HStack(alignment: .center, spacing: 24) {
                    ForEach(climateSensorItems) { item in
                        climateSensorColumn(item)
                    }
                }
            }
            .scrollIndicators(.hidden)
            // Edge bleed: the row's ancestor VStack applies
            // `.padding(.horizontal, Layout.pageInset)` to everything, which
            // would clip this ScrollView's content at the inset — cutting
            // the last visible gauge off at a hard edge. Cancelling that
            // inset out and re-adding it as content margins keeps the first
            // column aligned with the page inset at rest while letting the
            // row scroll and clip at the actual screen edges, same as the
            // pill row above.
            .padding(.horizontal, -Layout.pageInset)
            .contentMargins(.horizontal, Layout.pageInset, for: .scrollContent)
            .accessibilityElement(children: .contain)
        }
    }

    /// Icon + label/value stack side by side, not stacked vertically — the
    /// icon sits to the left, roughly centered against the two lines of
    /// text to its right. No card/glass background at all, the one visual
    /// departure from the rest of the app's card language, matching Apple
    /// Home's own flat treatment of this specific row.
    private func climateSensorColumn(_ item: ClimateSensorItem) -> some View {
        let content = HStack(spacing: 10) {
            if item.isDial {
                ClimateDial(symbol: item.symbol, fraction: item.dialFraction)
            } else {
                // Reuses the actual fan accessory's own icon (its
                // HA-assigned symbol) rather than a generic SF Symbol, so
                // this matches the same fan icon shown below in the entity
                // list instead of looking like a different device.
                MDIIcon(
                    iconSlug: model.climateFans.first?.symbol ?? "fan",
                    size: 20,
                    fallbackSymbol: "fanblades.fill"
                )
                .foregroundStyle(.white)
                .frame(width: 36, height: 36)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .fixedSize()
                Text(item.value)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .accessibilityElement(children: .combine)

        // Only temperature/humidity have a per-sensor breakdown to show —
        // the fan item (`kind == nil`) stays a plain, non-interactive
        // column exactly as before.
        return Group {
            if let kind = item.kind {
                Button {
                    sensorDetailKind = kind
                } label: {
                    content
                }
                .buttonStyle(.plain)
            } else {
                content
            }
        }
    }

    // MARK: - Entity list

    /// Only rooms with at least one fan — sensors never get their own row,
    /// they only ever contribute to `climateSensorRow` above, so a room with
    /// sensors but no fan has nothing left to show here.
    private var climateFanGroups: [ClimateRoomGroup] {
        model.climateRoomGroups.filter { !$0.fans.isEmpty }
    }

    private var climateEntityList: some View {
        ForEach(climateFanGroups) { group in
            VStack(alignment: .leading, spacing: 12) {
                Text(group.name)
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.white)

                // The dashboard's own `accessoryTile` — same tap, same
                // open-detail morph, same brightness screen it opens
                // everywhere else, not a lookalike reimplementation. Reorder
                // is inert here (`isEditingOverview` is dashboard-only, never
                // true while Climate is open), so a plain `.constant` order
                // binding is fine — nothing ever writes through it.
                HomeGridLayout(
                    columns: 2,
                    spacing: Layout.gridRowGap,
                    rowHeight: Layout.tileHeight
                ) {
                    ForEach(group.fans) { fan in
                        // `labelOpacity: 1` — this tile is Climate's own
                        // foreground content, not a backgrounded dashboard
                        // tile fading out behind someone else's detail, so it
                        // shouldn't inherit the dashboard's declutter fade.
                        accessoryTile(fan, order: .constant(group.fans.map(\.id)), labelOpacity: 1)
                    }
                }
            }
        }
    }

    // MARK: - Empty state

    private var climateEmptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "thermometer.medium")
                .font(.system(size: 40, weight: .semibold))
                .foregroundStyle(.white.opacity(0.4))
            Text("No climate data")
                .font(.headline)
                .foregroundStyle(.white)
            Text("Temperature/humidity sensors and fans from Home Assistant will appear here.")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.55))
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 60)
    }

    // MARK: - Sensor detail sheet ("which entities make up this reading")

    private struct SensorRoomGroup: Identifiable {
        let id: String
        let name: String
        let readings: [ClimateSensorReading]
    }

    /// Every `kind` sensor reading, room-grouped exactly like
    /// `model.climateRoomGroups` — readings with no resolved area land in
    /// a synthetic "Other Sensors" bucket rather than being dropped.
    private func sensorRoomGroups(for kind: ClimateSensorReading.Kind) -> [SensorRoomGroup] {
        let readings = model.climateSensors.filter { $0.kind == kind }
        var byRoom: [String: [ClimateSensorReading]] = [:]
        var unassigned: [ClimateSensorReading] = []

        for reading in readings {
            guard let room = reading.room else {
                unassigned.append(reading)
                continue
            }
            byRoom[room, default: []].append(reading)
        }

        var groups = byRoom.map { room, roomReadings in
            SensorRoomGroup(
                id: room,
                name: room,
                readings: roomReadings.sorted {
                    $0.fallbackName.localizedCaseInsensitiveCompare($1.fallbackName) == .orderedAscending
                }
            )
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        if !unassigned.isEmpty {
            groups.append(SensorRoomGroup(id: "__unassigned__", name: "Other Sensors", readings: unassigned))
        }
        return groups
    }

    /// Every individual sensor contributing to Temperature's or Humidity's
    /// aggregated range/pill value — tapping that column in
    /// `climateSensorRow` opens this. Same light/dark-adaptive sheet,
    /// grouped grid, and tile language as `issuesSheet`/`issuesTile`.
    private func sensorDetailSheet(for kind: ClimateSensorReading.Kind) -> some View {
        let title = kind == .temperature ? "Temperature" : "Humidity"
        let groups = sensorRoomGroups(for: kind)

        return NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    ForEach(groups) { group in
                        VStack(alignment: .leading, spacing: 12) {
                            Text(group.name)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.secondary)

                            HomeGridLayout(
                                columns: 2,
                                spacing: Layout.gridRowGap,
                                rowHeight: Layout.tileHeight
                            ) {
                                ForEach(group.readings) { reading in
                                    sensorDetailTile(for: reading)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, Layout.pageInset)
                .padding(.top, 12)
                .padding(.bottom, 32)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        sensorDetailKind = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .bold))
                            .frame(width: 30, height: 30)
                    }
                    .accessibilityLabel("Close")
                }
            }
            // Attached HERE, inside this sheet's own NavigationStack,
            // rather than as a sibling `.sheet` on the root view — two
            // `.sheet(item:)` modifiers on the SAME presenting view can't
            // both be active at once; the second just waits for the first
            // to dismiss instead of stacking on top of it, which read as
            // the settings sheet only appearing after closing this one.
            // Nesting it inside the view this ALREADY-open sheet presents
            // is what makes it stack properly, matching Apple Home's own
            // tile-inside-a-sheet-opens-another-sheet behavior.
            .sheet(item: $selectedSensorReading) { reading in
                sensorSettingsSheet(for: reading)
            }
        }
        .preferredColorScheme(systemColorScheme)
    }

    /// Same small-tile layout as `issuesTile` — icon circle on the left,
    /// name + this sensor's own single reading to its right — but with
    /// the same two-tap-targets split every dashboard `accessoryTile`
    /// uses: tapping the CARD opens `sensorSettingsSheet` (rename,
    /// battery/illuminance, room), tapping just the ICON quick-toggles
    /// "Include in Home Summaries" without leaving this screen, and the
    /// card's own background reflects that same state — bright white
    /// when included, matching the dashboard's own "on" tile treatment,
    /// grey when excluded. The icon Button is a SIBLING of the card
    /// Button, not nested inside its label — a Button nested inside
    /// another Button's label doesn't reliably let both respond (same
    /// reasoning `tileBulb`/`accessoryTile` document for the dashboard's
    /// own tiles), so the icon is drawn as its own overlay instead.
    private func sensorDetailTile(for reading: ClimateSensorReading) -> some View {
        let valueText = reading.kind == .temperature
            ? CasaGlowHomeModel.formattedSingleDegree(reading.value)
            : "\(Int(reading.value.rounded()))%"
        let isIncluded = !excludedClimateSensorIDs.contains(reading.id)

        return ZStack(alignment: .leading) {
            Button {
                selectedSensorReading = reading
            } label: {
                HStack(spacing: Layout.tileContentGap) {
                    Color.clear
                        .frame(width: Layout.tileIconSize, height: Layout.tileIconSize)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(reading.fallbackName)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(isIncluded ? Color.black.opacity(0.94) : Color.secondary)
                            .lineLimit(1)
                        Text(valueText)
                            .font(.system(size: 13))
                            .foregroundStyle(isIncluded ? Color.black.opacity(0.5) : Color.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 0)
                }
                .padding(.horizontal, Layout.tileHorizontalInset)
                .frame(height: Layout.tileHeight)
                .background(
                    isIncluded ? Color.white : Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: Layout.tileCorner, style: .continuous)
                )
            }
            .buttonStyle(.plain)

            Button {
                if isIncluded {
                    excludedClimateSensorIDs.insert(reading.id)
                } else {
                    excludedClimateSensorIDs.remove(reading.id)
                }
            } label: {
                ZStack {
                    Circle()
                        .fill(isIncluded ? Color(.systemGray5) : Color(.systemGray4))
                        .frame(width: Layout.tileIconSize, height: Layout.tileIconSize)

                    MDIIcon(iconSlug: reading.symbol, size: Layout.tileSymbolSize)
                        .foregroundStyle(isIncluded ? Color.black.opacity(0.94) : Color(.systemGray2))
                        .frame(width: Layout.tileIconSize, height: Layout.tileIconSize)
                }
            }
            .buttonStyle(.plain)
            .padding(.leading, Layout.tileHorizontalInset)
            .accessibilityLabel(isIncluded ? "Included in Home Summaries" : "Excluded from Home Summaries")
        }
        .accessibilityElement(children: .combine)
    }

    /// One sensor's own settings — rename (real, synced to HA via
    /// `renameClimateSensor`) and "Include in Home Summaries" (purely
    /// local, toggles membership in `excludedClimateSensorIDs`). Skips
    /// Apple Home's own Bridge/Manufacturer/firmware sections entirely —
    /// those describe hardware HA doesn't expose and this app has no
    /// equivalent data for. Same light/dark-adaptive sheet family as
    /// `issuesSheet`/`sensorDetailSheet`.
    private func sensorSettingsSheet(for reading: ClimateSensorReading) -> some View {
        // Always the LIVE reading by id, not the possibly-stale snapshot
        // passed in when the sheet was first opened — this function
        // re-runs on every render `model.climateSensors` changes while
        // the sheet stays open.
        let live = model.climateSensors.first(where: { $0.id == reading.id }) ?? reading
        let valueText = live.kind == .temperature
            ? CasaGlowHomeModel.formattedSingleDegree(live.value)
            : "\(Int(live.value.rounded()))%"
        let subtitle = live.room.map { "\(valueText) in \($0)" } ?? valueText
        let isIncluded = !excludedClimateSensorIDs.contains(live.id)

        return NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    // Header — icon, name, "value in Room", no card
                    // background — matches the reference exactly, and
                    // there's deliberately no `.navigationTitle` here
                    // either, since Apple's own screen has no separate
                    // nav-bar title text, just the floating X.
                    HStack(spacing: 14) {
                        MDIIcon(iconSlug: live.symbol, size: 28)
                            .foregroundStyle(.primary)
                            .frame(width: 36, height: 36)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(live.fallbackName)
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundStyle(.primary)
                            Text(subtitle)
                                .font(.system(size: 15))
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }

                    // Editable name — a floating rounded card with an
                    // inline clear button, not a `Form`/`Section` row.
                    HStack(spacing: 14) {
                        MDIIcon(iconSlug: live.symbol, size: 22)
                            .foregroundStyle(.primary)
                            .frame(width: 28, height: 28)
                        TextField("Name", text: $sensorNameDraft)
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundStyle(.primary)
                            .onSubmit {
                                commitSensorRename(live.id)
                            }
                        if !sensorNameDraft.isEmpty {
                            Button {
                                sensorNameDraft = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 20))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 16)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))

                    VStack(alignment: .leading, spacing: 12) {
                        Text("Status")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.secondary)

                        // One card, multiple rows separated by a thin
                        // divider — matches the reference's own Status
                        // card (Battery Level / Illuminance as two rows in one
                        // card, not two separate cards). Each row here
                        // comes from a SIBLING entity sharing this
                        // sensor's HA device (`auxiliaryReadings`), same
                        // as how Apple's own bridge bundles a device's
                        // several characteristics onto one accessory.
                        // CasaGlow's own "Include in Home Summaries"
                        // setting always shows last, since every sensor
                        // has it regardless of what HA itself reports.
                        VStack(spacing: 0) {
                            ForEach(model.auxiliaryReadings(forDeviceOf: live.id), id: \.label) { extra in
                                HStack {
                                    Text(extra.label)
                                        .font(.system(size: 17))
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    Text(extra.value)
                                        .font(.system(size: 17))
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 18)
                                .padding(.vertical, 14)

                                Rectangle()
                                    .fill(Color(.separator))
                                    .frame(height: 1)
                                    .padding(.leading, 18)
                            }

                            Toggle(isOn: Binding(
                                get: { isIncluded },
                                set: { newValue in
                                    if newValue {
                                        excludedClimateSensorIDs.remove(live.id)
                                    } else {
                                        excludedClimateSensorIDs.insert(live.id)
                                    }
                                }
                            )) {
                                Text("Include in Home Summaries")
                                    .font(.system(size: 17))
                                    .foregroundStyle(.primary)
                            }
                            .padding(.horizontal, 18)
                            .padding(.vertical, 14)
                        }
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    }

                    // Room — tappable, opens `roomPickerSheet`'s scrollable
                    // wheel (matching Apple's own Room screen, not a
                    // context menu) to reassign the sensor's HA area via
                    // `reassignClimateSensorRoom`.
                    Button {
                        roomPickerDraft = live.room
                        showingRoomPicker = true
                    } label: {
                        HStack {
                            Text("Room")
                                .font(.system(size: 17))
                                .foregroundStyle(.primary)
                            Spacer()
                            Text(live.room ?? "None")
                                .font(.system(size: 17))
                                .foregroundStyle(.orange)
                        }
                        .padding(.horizontal, 18)
                        .padding(.vertical, 14)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    deviceInfoCard(for: live.id)
                }
                .padding(.horizontal, Layout.pageInset)
                .padding(.top, 12)
                .padding(.bottom, 32)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        commitSensorRename(live.id)
                        selectedSensorReading = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .bold))
                            .frame(width: 30, height: 30)
                    }
                    .accessibilityLabel("Close")
                }
            }
            .onDisappear {
                commitSensorRename(live.id)
            }
            // Nested here (inside this sheet's own NavigationStack), not
            // as a root-level sibling `.sheet` — same stacking reasoning
            // as `sensorSettingsSheet`'s own attachment point inside
            // `sensorDetailSheet`.
            .sheet(isPresented: $showingRoomPicker) {
                roomPickerSheet { option in
                    Task {
                        await model.reassignClimateSensorRoom(
                            live.id,
                            toAreaId: option.id,
                            areaName: option.name
                        )
                    }
                }
            }
        }
        .task(id: reading.id) {
            sensorNameDraft = live.fallbackName
        }
        .preferredColorScheme(systemColorScheme)
    }

    private struct RoomOption: Identifiable, Equatable {
        let id: String
        let name: String
    }

    /// All zones the picker can offer: `model.zones` (accessory-driven,
    /// real HA areas that already have something in them) plus any area
    /// created via "Create New" this session — see `extraRoomOptions`.
    private var roomPickerOptions: [RoomOption] {
        let known = model.zones.map { RoomOption(id: $0.id, name: $0.name) }
        let knownIds = Set(known.map(\.id))
        return known + extraRoomOptions.filter { !knownIds.contains($0.id) }
    }

    /// A real scrollable wheel picker (matching Apple Home's own Room
    /// screen) rather than a context menu — presented as its own small
    /// sheet stacked on top of whichever settings sheet opened it.
    /// "Create New" is a static row pinned below the wheel (not part of
    /// the scrolling list), same as the reference — tapping it prompts
    /// for a name and creates a real HA area via `createArea`. Takes the
    /// reassignment as an `onSelect` closure rather than a
    /// `ClimateSensorReading` so `sensorSettingsSheet` and
    /// `accessorySettingsSheet` can share one picker instead of each
    /// reimplementing the wheel/Create-New/alert plumbing.
    private func roomPickerSheet(onSelect: @escaping (RoomOption) -> Void) -> some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Room", selection: $roomPickerDraft) {
                    ForEach(roomPickerOptions) { option in
                        Text(option.name).tag(Optional(option.name))
                    }
                }
                .pickerStyle(.wheel)
                .labelsHidden()

                Divider()

                Button {
                    newRoomNameDraft = ""
                    showingCreateRoomAlert = true
                } label: {
                    Text("Create New")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                }
            }
            .navigationTitle("Room")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        if let option = roomPickerOptions.first(where: { $0.name == roomPickerDraft }) {
                            onSelect(option)
                        }
                        showingRoomPicker = false
                    }
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        showingRoomPicker = false
                    }
                }
            }
            .alert("New Room", isPresented: $showingCreateRoomAlert) {
                TextField("Name", text: $newRoomNameDraft)
                Button("Cancel", role: .cancel) {}
                Button("Create") {
                    let name = newRoomNameDraft
                    Task {
                        guard let created = await model.createArea(named: name) else { return }
                        extraRoomOptions.append(RoomOption(id: created.id, name: created.name))
                        roomPickerDraft = created.name
                    }
                }
            }
        }
        .presentationDetents([.height(380)])
        .preferredColorScheme(systemColorScheme)
    }

    private func commitSensorRename(_ id: String) {
        let trimmed = sensorNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        Task {
            await model.renameClimateSensor(id, to: trimmed)
        }
    }

    private func commitAccessoryRename(_ id: String) {
        let trimmed = accessoryNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        Task {
            await model.renameAccessory(id, to: trimmed)
        }
    }

    /// Called only from an explicit system `Menu` action. Tapping a value
    /// first presents the native Copy command; the clipboard changes only
    /// after the user chooses it, and copying intentionally has no haptic.
    private func copyToClipboard(_ value: String) {
        UIPasteboard.general.string = value
    }

    private func integrationDisplayName(_ domain: String) -> String {
        switch domain.lowercased() {
        case "hue": "Philips Hue"
        case "homekit_controller": "HomeKit Device"
        case "mqtt": "MQTT"
        case "zha": "ZHA"
        case "zwave_js": "Z-Wave JS"
        case "deconz": "deCONZ"
        // `switch_as_x` is a real HA integration in its own right — it
        // wraps an existing `switch.*` entity (very commonly a Tuya smart
        // plug) and republishes it as another domain (light, fan, lock,
        // valve...) so it behaves right in the UI. The wrapped entity's
        // registry `platform` genuinely IS `switch_as_x`, not the
        // underlying device's own integration, which is why this shows
        // here instead of "Tuya" even though the Manufacturer row above
        // (sourced from the device registry, not the entity registry)
        // correctly still says Tuya — this isn't a misattribution, it's
        // two different HA registries answering two different questions.
        case "switch_as_x": "Switch as X"
        default:
            domain
                .split(separator: "_")
                .map { $0.prefix(1).uppercased() + $0.dropFirst() }
                .joined(separator: " ")
        }
    }

    private func integrationBrandURL(_ domain: String) -> URL? {
        // HA's public brands CDN namespaces integration assets under `_`.
        // Deriving this from the registry platform keeps CasaGlow on the
        // same integration artwork Home Assistant maintains.
        URL(string: "https://brands.home-assistant.io/_/\(domain)/icon.png")
    }

    private func integrationBrandIcon(_ domain: String) -> some View {
        AsyncImage(url: integrationBrandURL(domain)) { phase in
            switch phase {
            case .success(let image):
                image
                    .resizable()
                    .scaledToFit()
            case .empty:
                ProgressView()
                    .controlSize(.small)
                    .tint(.secondary)
            case .failure:
                Image(systemName: "puzzlepiece.extension.fill")
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(.secondary)
            @unknown default:
                Image(systemName: "puzzlepiece.extension.fill")
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 24, height: 24)
        .accessibilityHidden(true)
    }

    private func copyMenuRow(label: String, value: String) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 17))
                .foregroundStyle(.primary)
            Spacer()
            Text(value)
                .font(.system(size: 17))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .contentShape(Rectangle())
        .overlay {
            CopyEditMenuPresenter(value: value)
        }
        .accessibilityLabel("\(label), \(value)")
        .accessibilityHint("Shows the Copy action")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: "Copy") {
            copyToClipboard(value)
        }
    }

    /// HA's own device-registry info for whatever device `entityId`
    /// belongs to — manufacturer, model, firmware/hardware version, each
    /// copyable through an explicit native menu. Shared between
    /// `sensorSettingsSheet` and
    /// `accessorySettingsSheet`'s own device-info section: same data
    /// (`model.deviceInfo`), same row styling, so "the same for other
    /// entities" doesn't mean two different implementations of it.
    /// Deliberately has no "Serial Number" row or manufacturer logo —
    /// see `DeviceInfo`'s own doc comment for why HA doesn't actually
    /// have that data to show.
    @ViewBuilder
    private func deviceInfoCard(for entityId: String, integrationEntityId: String? = nil) -> some View {
        let info = model.deviceInfo(forDeviceOf: entityId)
        // A caller can name a DIFFERENT entity to source the Integration
        // row from — `accessorySettingsSheet` passes the paired
        // `remote.*` entity for a media player, since an aggregator
        // integration (Music Assistant) can wrap another integration's
        // player entirely: the wrapped media_player's own registry
        // `platform` genuinely is the aggregator, which is accurate but
        // unhelpful next to a remote entity that's still registered
        // directly under the real underlying integration.
        let integrationDomain = model.integrationDomain(forEntityId: integrationEntityId ?? entityId)
        let rows: [(label: String, value: String)] = [
            info?.manufacturer.map { ("Manufacturer", $0) },
            info?.model.map { ("Model", $0) },
            info?.softwareVersion.map { ("Firmware", $0) },
            info?.hardwareVersion.map { ("Hardware", $0) }
        ].compactMap { $0 }

        if !rows.isEmpty || integrationDomain != nil {
            VStack(alignment: .leading, spacing: 12) {
                Text("Manufacturer")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.secondary)

                VStack(spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        copyMenuRow(label: row.label, value: row.value)

                        if index < rows.count - 1 || integrationDomain != nil {
                            Rectangle()
                                .fill(Color(.separator))
                                .frame(height: 1)
                                .padding(.leading, 18)
                        }
                    }

                    if let integrationDomain {
                        HStack(spacing: 12) {
                            Text("Integration")
                                .font(.system(size: 17))
                                .foregroundStyle(.primary)
                            Spacer()
                            integrationBrandIcon(integrationDomain)
                            Text(integrationDisplayName(integrationDomain))
                                .font(.system(size: 17))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 18)
                        .padding(.vertical, 12)
                        .accessibilityElement(children: .combine)
                    }
                }
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            }
        }
    }

    // MARK: - Lights chip content

    private struct LightsRoomGroup: Identifiable {
        let id: String
        let name: String
        let lights: [SmartAccessory]
    }

    /// Every zone's light/media-light accessories, room-grouped exactly
    /// like `climateFanGroups` — only rooms with at least one light show up
    /// here.
    private var lightsRoomGroups: [LightsRoomGroup] {
        model.zones.compactMap { zone in
            let lights = zone.accessories.filter { $0.kind == .light || $0.kind == .mediaLight }
            guard !lights.isEmpty else { return nil }
            return LightsRoomGroup(id: zone.id, name: zone.name, lights: lights)
        }
    }

    private var lightsEntityList: some View {
        ForEach(lightsRoomGroups) { group in
            VStack(alignment: .leading, spacing: 12) {
                Text(group.name)
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.white)

                // The dashboard's own `accessoryTile` — same tap, same
                // open-detail morph, same brightness screen it opens
                // everywhere else, not a lookalike reimplementation. Reorder
                // is inert here (`isEditingOverview` is dashboard-only,
                // never true while the Lights chip is open), so a plain
                // `.constant` order binding is fine — nothing ever writes
                // through it.
                HomeGridLayout(
                    columns: 2,
                    spacing: Layout.gridRowGap,
                    rowHeight: Layout.tileHeight
                ) {
                    ForEach(group.lights) { light in
                        // `labelOpacity: 1` — this tile is the chip's own
                        // foreground content, not a backgrounded dashboard
                        // tile fading out behind someone else's detail, so
                        // it shouldn't inherit the dashboard's declutter
                        // fade.
                        accessoryTile(light, order: .constant(group.lights.map(\.id)), labelOpacity: 1)
                    }
                }
            }
        }
    }

    private var lightsEmptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "lightbulb")
                .font(.system(size: 40, weight: .semibold))
                .foregroundStyle(.white.opacity(0.4))
            Text("No lights")
                .font(.headline)
                .foregroundStyle(.white)
            Text("Lights from Home Assistant will appear here.")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.55))
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 60)
    }

    // MARK: - Speakers & TVs chip

    private struct SpeakersRoomGroup: Identifiable {
        let id: String
        let name: String
        let players: [SmartAccessory]
    }

    /// Every zone's `.mediaPlayer` accessories, room-grouped exactly like
    /// `lightsRoomGroups` — only rooms with at least one speaker/TV show
    /// up here.
    private var speakersRoomGroups: [SpeakersRoomGroup] {
        model.zones.compactMap { zone in
            let players = zone.accessories.filter { $0.kind == .mediaPlayer }
            guard !players.isEmpty else { return nil }
            return SpeakersRoomGroup(id: zone.id, name: zone.name, players: players)
        }
    }

    private var speakersEntityList: some View {
        ForEach(speakersRoomGroups) { group in
            VStack(alignment: .leading, spacing: 12) {
                Text(group.name)
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.white)

                HomeGridLayout(
                    columns: 2,
                    spacing: Layout.gridRowGap,
                    rowHeight: Layout.tileHeight
                ) {
                    ForEach(group.players) { player in
                        accessoryTile(player, order: .constant(group.players.map(\.id)), labelOpacity: 1)
                    }
                }
            }
        }
    }

    private var speakersEmptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "tv.and.hifispeaker")
                .font(.system(size: 40, weight: .semibold))
                .foregroundStyle(.white.opacity(0.4))
            Text("No speakers or TVs")
                .font(.headline)
                .foregroundStyle(.white)
            Text("Speakers and TVs from Home Assistant will appear here.")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.55))
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 60)
    }

    // MARK: - Security chip

    private struct SecurityRoomGroup: Identifiable {
        let id: String
        let name: String
        let accessories: [SmartAccessory]
    }

    /// Every zone's `.security` accessories, room-grouped exactly like
    /// `lightsRoomGroups` — only rooms with at least one alarm panel show
    /// up here.
    private var securityRoomGroups: [SecurityRoomGroup] {
        model.zones.compactMap { zone in
            let accessories = zone.accessories.filter { $0.kind == .security }
            guard !accessories.isEmpty else { return nil }
            return SecurityRoomGroup(id: zone.id, name: zone.name, accessories: accessories)
        }
    }

    private var securityEntityList: some View {
        ForEach(securityRoomGroups) { group in
            VStack(alignment: .leading, spacing: 12) {
                Text(group.name)
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.white)

                HomeGridLayout(
                    columns: 2,
                    spacing: Layout.gridRowGap,
                    rowHeight: Layout.tileHeight
                ) {
                    ForEach(group.accessories) { accessory in
                        accessoryTile(accessory, order: .constant(group.accessories.map(\.id)), labelOpacity: 1)
                    }
                }
            }
        }
    }

    private var securityEmptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "shield")
                .font(.system(size: 40, weight: .semibold))
                .foregroundStyle(.white.opacity(0.4))
            Text("No security accessories")
                .font(.headline)
                .foregroundStyle(.white)
            Text("Alarm panels from Home Assistant will appear here.")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.55))
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 60)
    }

    private struct SecurityStatItem: Identifiable {
        let id: String
        let symbol: String
        let title: String
        let value: String
    }

    private var securityStatItems: [SecurityStatItem] {
        [
            SecurityStatItem(
                id: "activity",
                symbol: "house.fill",
                title: "Activity",
                value: securityActivityValueText
            ),
            SecurityStatItem(
                id: "system",
                symbol: "checkmark.shield.fill",
                title: "Security System",
                value: securityPillValue
            )
        ]
    }

    /// The alarm panel's own collapsed status and today's logbook activity
    /// count — same exact size, layout, and flat (no card background)
    /// treatment as `climateSensorRow`/`climateSensorColumn`, not the
    /// backgrounded quick-stat cards an earlier version used. Both columns
    /// are real controls: Activity presents the timeline, while Security
    /// System enters the existing alarm tile's detail morph.
    private var securityTopContent: some View {
        ScrollView(.horizontal) {
            HStack(alignment: .center, spacing: 24) {
                ForEach(securityStatItems) { item in
                    securityStatColumn(item)
                }
            }
        }
        .scrollIndicators(.hidden)
        .padding(.horizontal, -Layout.pageInset)
        .contentMargins(.horizontal, Layout.pageInset, for: .scrollContent)
        .accessibilityElement(children: .contain)
    }

    private var securityActivityValueText: String {
        guard let count = model.securityEventsTodayCount else { return "Loading…" }
        switch count {
        case 0: return "No Events Today"
        case 1: return "1 Event Today"
        default: return "\(count) Events Today"
        }
    }

    private func securityStatColumn(_ item: SecurityStatItem) -> some View {
        Button {
            switch item.id {
            case "activity":
                showingSecurityActivity = true
            case "system":
                guard let panel = model.securityAccessories.first else { return }
                openDetail(panel)
            default:
                break
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: item.symbol)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)

                VStack(alignment: .leading, spacing: 1) {
                    Text(item.title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .fixedSize()
                    Text(item.value)
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(item.id == "system" && model.securityAccessories.isEmpty)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(
            item.id == "activity"
                ? "Shows security activity"
                : "Opens security system controls"
        )
    }

    private struct SecurityActivityDayGroup: Identifiable {
        let id: Date
        let title: String
        let events: [SecurityActivityEvent]
    }

    private var securityActivityDayGroups: [SecurityActivityDayGroup] {
        let calendar = Calendar.current
        let groups = Dictionary(grouping: model.securityActivityEvents) {
            calendar.startOfDay(for: $0.when)
        }
        return groups.keys.sorted(by: >).map { day in
            let title: String
            if calendar.isDateInToday(day) {
                title = "Today"
            } else if calendar.isDateInYesterday(day) {
                title = "Yesterday"
            } else {
                title = day.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())
            }
            return SecurityActivityDayGroup(
                id: day,
                title: title,
                events: groups[day, default: []].sorted { $0.when > $1.when }
            )
        }
    }

    private var securityActivitySheet: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 28) {
                    if model.isLoadingSecurityActivity && model.securityActivityEvents.isEmpty {
                        ProgressView()
                            .controlSize(.large)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 100)
                    } else if securityActivityDayGroups.isEmpty {
                        securityActivityEmptyState
                    } else {
                        ForEach(securityActivityDayGroups) { group in
                            VStack(alignment: .leading, spacing: 12) {
                                Text(group.title)
                                    .font(.system(size: 17, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 18)

                                VStack(spacing: 0) {
                                    ForEach(Array(group.events.enumerated()), id: \.element.id) { index, event in
                                        securityActivityRow(event)
                                        if index < group.events.count - 1 {
                                            Divider()
                                                .padding(.leading, 66)
                                        }
                                    }
                                }
                                .background(
                                    Color(.secondarySystemGroupedBackground),
                                    in: RoundedRectangle(cornerRadius: 28, style: .continuous)
                                )
                            }
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 16)
                .padding(.bottom, 44)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Activity")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        showingSecurityActivity = false
                    } label: {
                        Image(systemName: "checkmark")
                            .font(.system(size: 15, weight: .bold))
                            .frame(width: 32, height: 32)
                    }
                    .buttonStyle(.glassProminent)
                    .tint(.orange)
                    .buttonBorderShape(.circle)
                    .accessibilityLabel("Done")
                }
            }
        }
        .preferredColorScheme(systemColorScheme)
        .presentationDetents([.large])
        .presentationDragIndicator(.hidden)
        .presentationCornerRadius(32)
        .task {
            await model.refreshSecurityActivity()
        }
    }

    private var securityActivityEmptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "checkmark.shield")
                .font(.system(size: 38, weight: .semibold))
                .foregroundStyle(.secondary)
            Text("No Activity")
                .font(.title3.weight(.semibold))
            Text("Security events from Home Assistant will appear here.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 30)
        .padding(.top, 90)
    }

    private func securityActivityRow(_ event: SecurityActivityEvent) -> some View {
        HStack(alignment: .top, spacing: 14) {
            MDIIcon(iconSlug: event.symbol, size: 26)
                .foregroundStyle(event.isAlerting ? Palette.activeIconTeal : Color.secondary)
                .frame(width: 38, height: 44)

            VStack(alignment: .leading, spacing: 3) {
                Text(event.name)
                    .font(.system(size: 18, weight: .regular))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Text(event.detail)
                    .font(.system(size: 16, weight: .regular))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 8)

            Text(event.when.formatted(date: .omitted, time: .shortened))
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 17)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Issues sheet

    private struct UnavailableRoomGroup: Identifiable {
        let id: String
        let name: String
        let accessories: [SmartAccessory]
    }

    private var unavailableRoomGroups: [UnavailableRoomGroup] {
        model.zones.compactMap { zone in
            let unavailable = zone.accessories.filter {
                accessoryIsUnavailable(model.state(for: $0))
            }
            guard !unavailable.isEmpty else { return nil }
            return UnavailableRoomGroup(id: zone.id, name: zone.name, accessories: unavailable)
        }
    }

    /// Every unavailable accessory, grouped by room — presented from the
    /// "•••" menu's "N Issues" row. Deliberately opts OUT of the app's
    /// otherwise-universal `.preferredColorScheme(.dark)` (set on the root
    /// body) via `systemColorScheme` below, so it follows the system's
    /// actual light/dark setting instead — every color here is
    /// a semantic system one for that reason, not a hardcoded white/black
    /// the way the rest of this dark-themed app usually is.
    private var issuesSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    ForEach(unavailableRoomGroups) { group in
                        VStack(alignment: .leading, spacing: 12) {
                            Text(group.name)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.secondary)

                            // Same grid the dashboard/Climate/Lights entity
                            // lists use — a room with more than one
                            // unavailable accessory tiles them 2-up instead
                            // of stacking single-column rows. `issuesTile`
                            // below, not `accessoryTile` — same geometry
                            // constants (so it fits the grid identically)
                            // but its own deliberately grey/muted palette,
                            // scoped to this screen only.
                            HomeGridLayout(
                                columns: 2,
                                spacing: Layout.gridRowGap,
                                rowHeight: Layout.tileHeight
                            ) {
                                ForEach(group.accessories) { accessory in
                                    issuesTile(for: accessory)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, Layout.pageInset)
                .padding(.top, 12)
                .padding(.bottom, 32)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle(
                model.unavailableCount == 1 ? "1 Issue" : "\(model.unavailableCount) Issues"
            )
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    // No custom background/shape here — an unstyled system
                    // button in a toolbar gets the native liquid-glass
                    // treatment for free, same as the color-picker sheet's
                    // own close button; a custom `.background` opts out of
                    // that and just looks like a flat grey circle instead.
                    Button {
                        showingIssuesSheet = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .bold))
                            .frame(width: 30, height: 30)
                    }
                    .accessibilityLabel("Close")
                }
            }
        }
        .preferredColorScheme(systemColorScheme)
    }

    /// A deliberately grey/muted twin of `accessoryTile`'s small-tile
    /// layout (icon circle on the left, name + subtitle to its right,
    /// single `Layout.tileHeight`-tall row) — same size constants so it
    /// fits `HomeGridLayout` identically, but its own explicit grey
    /// palette rather than `accessoryTile`'s full-color one. An earlier
    /// attempt at this stacked the icon above the label in a `VStack`,
    /// which didn't fit `Layout.tileHeight` and spilled outside the card;
    /// this mirrors `accessoryTile`'s actual (horizontal) arrangement to
    /// avoid that.
    private func issuesTile(for accessory: SmartAccessory) -> some View {
        let state = model.state(for: accessory)

        return HStack(spacing: Layout.tileContentGap) {
            ZStack(alignment: .bottomTrailing) {
                Circle()
                    .fill(Color(.systemGray4))
                    .frame(width: Layout.tileIconSize, height: Layout.tileIconSize)

                // White, exactly like `tileBulb`'s own unavailable icon —
                // the "greyed out" read on this tile comes from the grey
                // circle behind it and the grey name/subtitle text, not
                // from dimming the icon itself.
                MDIIcon(iconSlug: accessory.symbol, size: Layout.tileSymbolSize)
                    .foregroundStyle(Color.white)
                    .frame(width: Layout.tileIconSize, height: Layout.tileIconSize)

                // The exact same badge `tileBulb` uses for an unavailable
                // accessory — a bare white triangle glyph, no circle
                // backing.
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .offset(x: 2, y: 2)
                    .accessibilityHidden(true)
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(state.name ?? accessory.fallbackName)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text("No Response")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, Layout.tileHorizontalInset)
        .frame(height: Layout.tileHeight)
        .frame(maxWidth: .infinity)
        .background(
            // The correct one-level-up-from-page pairing for a grouped
            // list card (the previous `tertiarySystemGroupedBackground`
            // is meant for a THIRD nesting level, and read as barely
            // distinct from the page itself here).
            RoundedRectangle(cornerRadius: Layout.tileCorner, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        )
    }

    private func dimmerFrame(in size: CGSize, safeArea _: EdgeInsets) -> CGRect {
        let width = min(120, max(108, size.width * 0.299))
        let colorControlsY = size.height - 149
        let top: CGFloat = 202
        let height = min(343, max(292, colorControlsY - top - 84))

        return CGRect(
            x: (size.width - width) / 2,
            y: top,
            width: width,
            height: height
        )
    }

    private func detailDestinationFrame(
        for accessory: SmartAccessory,
        in size: CGSize,
        safeArea: EdgeInsets
    ) -> CGRect {
        accessory.kind == .mediaPlayer
            ? mediaPlayerFrame(
                in: size,
                safeArea: safeArea,
                state: model.state(for: accessory)
            )
            : dimmerFrame(in: size, safeArea: safeArea)
    }

    private func mediaPlayerFrame(
        in size: CGSize,
        safeArea: EdgeInsets,
        state: LightUIState
    ) -> CGRect {
        let horizontalInset: CGFloat = 22
        // This overlay already occupies the full screen coordinate space.
        // Adding `safeArea.top` here a second time pushed the player visibly
        // below center. Keep the same absolute detail origin as the dimmer.
        let availableTop = max(202, size.height * 0.235)
        let bottom = max(safeArea.bottom + 54, 70)
        let availableHeight = max(size.height - availableTop - bottom, 320)
        let hasArtwork = mediaArtworkURL(state.mediaArtworkPath) != nil
        let canSetVolume = state.supportsMediaFeature(LightUIState.MediaFeature.volumeSet)
        let preferredHeight = hasArtwork
            ? availableHeight
            : min(canSetVolume ? 370 : 326, availableHeight)
        let top = availableTop + max((availableHeight - preferredHeight) / 2, 0)

        return CGRect(
            x: horizontalInset,
            y: top,
            width: size.width - horizontalInset * 2,
            height: preferredHeight
        )
    }

    private func mediaPlayerSurface(
        accessory: SmartAccessory,
        state: LightUIState,
        frame: CGRect,
        cornerRadius: CGFloat,
        progress: CGFloat,
        destinationFrame: CGRect,
        isInteractive: Bool
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let contentOpacity = ramp(progress, from: 0.76, to: 0.96)

        return ZStack(alignment: .topLeading) {
            shape
                .fill(Palette.dimmerOffSurface)
                .frame(width: frame.width, height: frame.height)
                .position(x: frame.midX, y: frame.midY)

            mediaPlayerContent(accessory: accessory, state: state)
                .frame(
                    width: destinationFrame.width,
                    height: destinationFrame.height
                )
                .position(x: destinationFrame.midX, y: destinationFrame.midY)
                .opacity(contentOpacity)
                .scaleEffect(0.985 + 0.015 * contentOpacity)
                .allowsHitTesting(isInteractive && contentOpacity > 0.94)
        }
    }

    private func mediaPlayerContent(
        accessory: SmartAccessory,
        state: LightUIState
    ) -> some View {
        let artworkURL = mediaArtworkURL(state.mediaArtworkPath)
        let hasArtwork = artworkURL != nil
        let isPlaying = state.state == "playing"
        // Gates the "Not Playing" title text and the transport buttons'
        // dimmed/disabled look — a device that's actually off shouldn't
        // read as available and responsive the same way an on-but-idle
        // one does, even though both currently show the same "Not
        // Playing" fallback text. Prefers the paired `remote.*` entity's
        // own on/off over the media_player's own `state` when one
        // exists: a media_player wrapped by an aggregator (Music
        // Assistant, for a real case) can sit on "idle" regardless of
        // whether the underlying device is actually powered on, while
        // its paired remote entity — untouched by that wrapping — still
        // reports real "off".
        let powerState = state.mediaRemoteEntityId.flatMap { model.states[$0]?.state } ?? state.state
        let isDeviceOff = powerState == "off" || powerState == "standby" || powerState == "unavailable"
        let canPrevious = state.supportsMediaFeature(LightUIState.MediaFeature.previousTrack)
        let canNext = state.supportsMediaFeature(LightUIState.MediaFeature.nextTrack)
        let canPlayPause = state.supportsMediaFeature(LightUIState.MediaFeature.play)
            || state.supportsMediaFeature(LightUIState.MediaFeature.pause)
        let canMute = state.supportsMediaFeature(LightUIState.MediaFeature.volumeMute)
        let canSetVolume = state.supportsMediaFeature(LightUIState.MediaFeature.volumeSet)
        let canSelectSource = state.supportsMediaFeature(LightUIState.MediaFeature.selectSource)
            && !state.mediaSources.isEmpty
        let canLaunchApps = canSelectSource && state.mediaRemoteEntityId != nil
        // An inline power button next to Next — for a remote-having
        // player that ISN'T Apple TV (Apple TV gets its own power
        // button inside the remote sheet that `appletvremote.gen1.fill`
        // above already opens, so it doesn't need a second one here
        // too). Driven by the paired `remote.*` entity's own registry
        // platform, not the media_player's — two earlier attempts
        // guessed at a domain string ("androidtv", then relied on
        // `MediaPlayerEntityFeature.TURN_ON`/`TURN_OFF`) and neither
        // matched a real Android TV Remote-integration device, whose
        // media_player doesn't reliably report that bit even though
        // `remote.turn_on`/`turn_off` on `remote.loft_tv` (this specific
        // device's paired remote) works fine — see `mediaTogglePower`.
        let remoteIntegrationDomain = state.mediaRemoteEntityId.flatMap { model.integrationDomain(forEntityId: $0) }
        let canTogglePower = state.mediaRemoteEntityId != nil && remoteIntegrationDomain != "apple_tv"
        let deviceControls = model.mediaDeviceControls(for: accessory)
        // This menu represents Sonos' device-level EQ and listening modes,
        // not generic media-player features. `deviceControls` is populated
        // only from Sonos sibling entities (including through the Music
        // Assistant presentation bridge), so it is the authoritative gate.
        let hasSonosAudioControls = !deviceControls.isEmpty

        return GeometryReader { geometry in
            // Album art is normally square, while TV artwork is often wide.
            // A container-derived square gives `scaledToFit` enough room to
            // show either shape completely without a fixed-height crop.
            let artworkHeight = min(
                geometry.size.width,
                max(geometry.size.height - (canSetVolume ? 174 : 132), 210)
            )

            ZStack(alignment: .topLeading) {
                if let artworkURL {
                    MediaArtworkAtmosphere(
                        url: artworkURL,
                        artworkHeight: artworkHeight
                    )
                    .frame(width: geometry.size.width, height: geometry.size.height)
                }

                VStack(alignment: .leading, spacing: 14) {
                    if hasArtwork {
                        Color.clear
                            .frame(height: artworkHeight)
                            .accessibilityHidden(true)
                    } else {
                        mediaNowPlayingCard()
                            .frame(maxWidth: .infinity)
                            .frame(height: 188)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(state.mediaTitle ?? state.mediaAppName ?? mediaStatusLabel(state.state))
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(.white.opacity(isDeviceOff ? 0.4 : 0.96))
                            .lineLimit(1)

                        if let secondary = mediaSecondaryLine(state) {
                            Text(secondary)
                                .font(.system(size: 15, weight: .regular))
                                .foregroundStyle(.white.opacity(0.58))
                                .lineLimit(1)
                        }
                    }

                    HStack(spacing: 0) {
                        if state.mediaRemoteEntityId != nil {
                            mediaControlButton(
                                systemName: "appletvremote.gen1.fill",
                                size: 25,
                                enabled: true
                            ) {
                                mediaRemoteAccessory = accessory
                            }
                            .accessibilityLabel("Remote control")
                        } else if hasSonosAudioControls && canSelectSource {
                            mediaSourceMenu(accessory: accessory, state: state)
                        } else {
                            Color.clear
                                .frame(width: 48, height: 44)
                                .accessibilityHidden(true)
                        }

                        Spacer(minLength: 8)

                        HStack(spacing: 17) {
                            if canPrevious {
                                mediaControlButton(
                                    systemName: "backward.fill",
                                    enabled: !isDeviceOff
                                ) {
                                    Task { await model.mediaPrevious(accessory) }
                                }
                                .accessibilityLabel("Previous")
                            }

                            if canPlayPause {
                                mediaControlButton(
                                    systemName: isPlaying ? "pause.fill" : "play.fill",
                                    size: 30,
                                    enabled: !isDeviceOff
                                ) {
                                    Task { await model.mediaPlayPause(accessory) }
                                }
                                .accessibilityLabel(isPlaying ? "Pause" : "Play")
                            }

                            if canNext {
                                mediaControlButton(
                                    systemName: "forward.fill",
                                    enabled: !isDeviceOff
                                ) {
                                    Task { await model.mediaNext(accessory) }
                                }
                                .accessibilityLabel("Next")
                            }
                        }

                        Spacer(minLength: 8)

                        // Power takes the right-side single-icon slot
                        // (same slot `canLaunchApps`/`hasSonosAudioControls`
                        // otherwise use) rather than joining the transport
                        // cluster itself — a 4th icon crammed in next to
                        // Previous/Play/Next threw off that cluster's
                        // spacing and left it bunched against a big empty
                        // gap where this slot's placeholder used to be.
                        // This still reads as "next to Next," just with
                        // this row's own established gap between them
                        // instead of flush against it.
                        if canLaunchApps {
                            mediaSourceMenu(accessory: accessory, state: state)
                        } else if hasSonosAudioControls {
                            mediaOptionsMenu(
                                accessory: accessory,
                                state: state,
                                controls: deviceControls
                            )
                        } else if canTogglePower {
                            mediaControlButton(
                                systemName: "power",
                                enabled: true
                            ) {
                                Task { await model.mediaTogglePower(accessory) }
                            }
                            .accessibilityLabel("Power")
                        } else {
                            Color.clear
                                .frame(width: 48, height: 44)
                                .accessibilityHidden(true)
                        }
                    }

                    if canSetVolume, state.mediaVolume != nil {
                        HStack(spacing: 12) {
                            Button {
                                guard canMute else { return }
                                Task { await model.toggleMediaMute(accessory) }
                            } label: {
                                Image(systemName: state.mediaIsMuted ? "speaker.slash.fill" : "speaker.fill")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(.white.opacity(canMute ? 0.54 : 0.26))
                                    .frame(width: 20, height: 30)
                            }
                            .buttonStyle(.plain)
                            .disabled(!canMute)
                            .accessibilityLabel(state.mediaIsMuted ? "Unmute" : "Mute")

                            Slider(
                                value: $draftMediaVolume,
                                in: 0...1,
                                onEditingChanged: { editing in
                                    isDraggingMediaVolume = editing
                                    guard !editing else { return }
                                    Task {
                                        await model.setMediaVolume(
                                            draftMediaVolume,
                                            for: accessory
                                        )
                                    }
                                }
                            )
                            .tint(.white.opacity(0.82))

                            Image(systemName: "speaker.wave.3.fill")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(.white.opacity(0.54))
                        }
                        .opacity(isDeviceOff ? 0.4 : 1)
                        .disabled(isDeviceOff)
                    }

                }
                .padding(.horizontal, 20)
                .padding(.top, hasArtwork ? 0 : 20)
                .padding(.bottom, 18)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 30, style: .continuous))
    }

    private func mediaNowPlayingCard() -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Color.white.opacity(0.10))

            Image(systemName: "play.tv.fill")
                .font(.system(size: 46, weight: .medium))
                .foregroundStyle(.white.opacity(0.42))
        }
    }

    private func mediaOptionsMenu(
        accessory: SmartAccessory,
        state: LightUIState,
        controls: [MediaDeviceControl]
    ) -> some View {
        let quickModeOrder = ["night sound", "speech enhancement", "loudness", "crossfade"]
        let quickModes = quickModeOrder.compactMap { title in
            controls.first { control in
                control.title.lowercased() == title && {
                    if case .toggle = control.kind { return true }
                    return false
                }()
            }
        }

        return Menu {
            ForEach(quickModes) { control in
                if case let .toggle(isOn) = control.kind {
                    Button {
                        Task {
                            await model.setMediaToggleControl(
                                !isOn,
                                control: control,
                                for: accessory
                            )
                        }
                    } label: {
                        Label(
                            control.title,
                            systemImage: isOn ? "checkmark.circle.fill" : control.symbol
                        )
                    }
                }
            }

            if !quickModes.isEmpty {
                Divider()
            }

            Button {
                presentMediaControls(accessory, controls: controls)
            } label: {
                Label("Audio Settings…", systemImage: "slider.horizontal.3")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 24, weight: .bold))
                .foregroundStyle(.white.opacity(0.82))
                .frame(width: 48, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityLabel("Audio options")
    }

    private func presentMediaControls(
        _ accessory: SmartAccessory,
        controls: [MediaDeviceControl]
    ) {
        impact(.light)
        mediaControlDrafts = Dictionary(
            uniqueKeysWithValues: controls.compactMap { control in
                guard case let .number(value, _, _, _) = control.kind else { return nil }
                return (control.id, value)
            }
        )
        mediaControlGroup = controls.contains(where: { $0.group == .equalizer })
            ? .equalizer
            : (controls.first?.group ?? .modes)
        mediaControlsAccessory = accessory
    }

    private func mediaSourceMenu(
        accessory: SmartAccessory,
        state: LightUIState
    ) -> some View {
        let isApplicationLauncher = state.mediaRemoteEntityId != nil

        return Menu {
            ForEach(state.mediaSources, id: \.self) { source in
                Button {
                    impact(.soft)
                    Task {
                        await model.selectMediaSource(source, for: accessory)
                    }
                } label: {
                    if source == state.mediaSource {
                        Label(source, systemImage: "checkmark")
                    } else {
                        Text(source)
                    }
                }
            }
        } label: {
            Image(
                systemName: isApplicationLauncher
                    ? "square.grid.2x2.fill"
                    : mediaSourceSymbol(for: state.mediaSource)
            )
                .font(.system(size: 25, weight: .semibold))
                .foregroundStyle(.white.opacity(0.82))
                .frame(width: 48, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityLabel(isApplicationLauncher ? "Apps" : "Playback source")
        .accessibilityValue(state.mediaSource ?? "")
    }

    private func mediaSourceSymbol(for source: String?) -> String {
        guard let source else { return "rectangle.stack.fill" }
        let name = source
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        if name.contains("airplay") { return "airplayaudio" }
        if name.contains("bluetooth") { return "dot.radiowaves.left.and.right" }
        if name.contains("iphone") || name.contains("phone") { return "iphone" }
        if name.contains("mac") || name.contains("computer") || name.contains("laptop") {
            return "laptopcomputer"
        }
        if name.contains("hdmi") || name.contains("line-in") || name.contains("line in")
            || name.contains("aux") || name.contains("input") {
            return "cable.connector"
        }
        if name.contains("tv") || name.contains("television") { return "tv.fill" }
        if name.contains("radio") { return "radio.fill" }
        if name.contains("podcast") || name.contains("audible") || name.contains("audiobook") {
            return "waveform"
        }
        if name.contains("spotify") || name.contains("music") || name.contains("tidal")
            || name.contains("deezer") || name.contains("pandora") || name.contains("soundcloud") {
            return "music.note"
        }
        if name.contains("local") || name.contains("speaker") || name.contains("sonos") {
            return "hifispeaker.2.fill"
        }

        return "rectangle.stack.fill"
    }

    private func mediaDeviceControlsSheet(for accessory: SmartAccessory) -> some View {
        let state = model.state(for: accessory)
        let controls = model.mediaDeviceControls(for: accessory)
        let availableGroups = MediaDeviceControl.Group.allCases.filter { group in
            controls.contains { $0.group == group }
        }
        let canShuffle = state.supportsMediaFeature(LightUIState.MediaFeature.shuffleSet)
            && state.mediaShuffle != nil
        let canRepeat = state.supportsMediaFeature(LightUIState.MediaFeature.repeatSet)
            && state.mediaRepeat != nil

        return NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 20) {
                    HStack(spacing: 13) {
                        Image(systemName: "hifispeaker.fill")
                            .font(.system(size: 22, weight: .semibold))
                            .foregroundStyle(.orange)
                            .frame(width: 48, height: 48)
                            .background(
                                Circle()
                                    .fill(Color.white.opacity(0.08))
                            )

                        VStack(alignment: .leading, spacing: 2) {
                            Text(accessory.fallbackName)
                                .font(.system(size: 19, weight: .semibold))
                            Text(state.mediaSource ?? mediaStatusLabel(state.state))
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                    }

                    if canShuffle || canRepeat {
                        mediaPlaybackModesSection(
                            accessory: accessory,
                            state: state,
                            canShuffle: canShuffle,
                            canRepeat: canRepeat
                        )
                    }

                    if availableGroups.count > 1 {
                        Picker("Audio controls", selection: $mediaControlGroup) {
                            ForEach(availableGroups, id: \.rawValue) { group in
                                Text(group.shortTitle).tag(group)
                            }
                        }
                        .pickerStyle(.segmented)
                        .accessibilityLabel("Audio control category")
                    }

                    if let activeGroup = availableGroups.contains(mediaControlGroup)
                        ? mediaControlGroup
                        : availableGroups.first {
                        mediaControlSection(
                            title: activeGroup.title,
                            controls: controls.filter { $0.group == activeGroup },
                            accessory: accessory
                        )
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 16)
            }
            .background(
                Color(red: 0.105, green: 0.105, blue: 0.115)
                    .ignoresSafeArea()
            )
            .navigationTitle("Audio")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        mediaControlsAccessory = nil
                    } label: {
                        Image(systemName: "checkmark")
                            .font(.system(size: 13, weight: .bold))
                            .frame(width: 30, height: 30)
                    }
                    .buttonStyle(.glassProminent)
                    .tint(.orange)
                    .buttonBorderShape(.circle)
                    .accessibilityLabel("Done")
                }
            }
        }
        .preferredColorScheme(.dark)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .onAppear {
            if !availableGroups.contains(mediaControlGroup),
               let first = availableGroups.first {
                mediaControlGroup = first
            }
        }
    }

    private func mediaPlaybackModesSection(
        accessory: SmartAccessory,
        state: LightUIState,
        canShuffle: Bool,
        canRepeat: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Playback")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.leading, 4)

            VStack(spacing: 0) {
                if canShuffle {
                    Toggle("Shuffle", isOn: Binding(
                        get: { state.mediaShuffle ?? false },
                        set: { enabled in Task { await model.setMediaShuffle(enabled, for: accessory) } }
                    ))
                    .padding(.horizontal, 14)
                    .frame(minHeight: 52)
                }

                if canRepeat {
                    if canShuffle {
                        Divider().padding(.leading, 14)
                    }
                    Picker("Repeat", selection: Binding(
                        get: { state.mediaRepeat ?? "off" },
                        set: { mode in Task { await model.setMediaRepeat(mode, for: accessory) } }
                    )) {
                        Text("Off").tag("off")
                        Text("All").tag("all")
                        Text("One").tag("one")
                    }
                    .pickerStyle(.menu)
                    .padding(.horizontal, 14)
                    .frame(minHeight: 52)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color.white.opacity(0.055))
                    .overlay {
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .stroke(Color.white.opacity(0.07), lineWidth: 0.75)
                    }
            )
        }
    }

    private func mediaControlSection(
        title: String,
        controls: [MediaDeviceControl],
        accessory: SmartAccessory
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.leading, 4)

            VStack(spacing: 0) {
                ForEach(Array(controls.enumerated()), id: \.element.id) { index, control in
                    mediaControlRow(control, accessory: accessory)
                    if index < controls.count - 1 {
                        Divider().padding(.leading, 50)
                    }
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color.white.opacity(0.055))
                    .overlay {
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .stroke(Color.white.opacity(0.07), lineWidth: 0.75)
                    }
            )
        }
    }

    @ViewBuilder
    private func mediaControlRow(
        _ control: MediaDeviceControl,
        accessory: SmartAccessory
    ) -> some View {
        switch control.kind {
        case let .number(value, minimum, maximum, step):
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Image(systemName: control.symbol)
                        .frame(width: 24)
                        .foregroundStyle(.orange)
                    Text(control.title)
                    Spacer()
                    Text(mediaControlValue(mediaControlDrafts[control.id] ?? value, step: step))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Slider(
                    value: Binding(
                        get: { mediaControlDrafts[control.id] ?? value },
                        set: { mediaControlDrafts[control.id] = $0 }
                    ),
                    in: minimum...maximum,
                    step: step,
                    onEditingChanged: { editing in
                        guard !editing else { return }
                        let committed = mediaControlDrafts[control.id] ?? value
                        Task {
                            await model.setMediaNumberControl(
                                committed,
                                control: control,
                                for: accessory
                            )
                        }
                    }
                )
                .tint(.orange)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

        case let .toggle(isOn):
            Toggle(isOn: Binding(
                get: { isOn },
                set: { enabled in
                    Task { await model.setMediaToggleControl(enabled, control: control, for: accessory) }
                }
            )) {
                Label(control.title, systemImage: control.symbol)
                    .labelStyle(.titleAndIcon)
            }
            .tint(.orange)
            .padding(.horizontal, 14)
            .frame(minHeight: 52)

        case let .selection(value, options):
            Picker(control.title, selection: Binding(
                get: { value },
                set: { option in
                    Task { await model.setMediaSelectionControl(option, control: control, for: accessory) }
                }
            )) {
                ForEach(options, id: \.self) { Text($0).tag($0) }
            }
            .pickerStyle(.menu)
            .padding(.horizontal, 14)
            .frame(minHeight: 52)
        }
    }

    private func mediaControlValue(_ value: Double, step: Double) -> String {
        step >= 1 ? String(Int(value.rounded())) : String(format: "%.1f", value)
    }

    private func mediaControlButton(
        systemName: String,
        size: CGFloat = 23,
        enabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            impact(.light)
            action()
        } label: {
            Image(systemName: systemName)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(.white.opacity(enabled ? 0.82 : 0.22))
                .frame(width: 48, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    private func mediaSecondaryLine(_ state: LightUIState) -> String? {
        let line = [state.mediaArtist, state.mediaAlbum]
            .compactMap { value in
                guard let value, !value.isEmpty else { return nil }
                return value
            }
            .joined(separator: " · ")
        return line.isEmpty ? nil : line
    }

    private func mediaArtworkURL(_ path: String?) -> URL? {
        guard let path, !path.isEmpty else { return nil }
        if let absolute = URL(string: path), absolute.scheme != nil {
            return absolute
        }
        return URL(string: CasaSecrets.haBaseURLString + path)
    }

    private func mediaRemoteSheet(for accessory: SmartAccessory) -> some View {
        NavigationStack {
            ZStack {
                Color(red: 0.11, green: 0.11, blue: 0.12)
                    .ignoresSafeArea()

                VStack(spacing: 28) {
                    ZStack {
                        Circle()
                            .fill(Color.white.opacity(0.075))
                            .frame(width: 246, height: 246)

                        remoteCommandButton("up", systemName: "chevron.up", for: accessory)
                            .offset(y: -82)
                        remoteCommandButton("down", systemName: "chevron.down", for: accessory)
                            .offset(y: 82)
                        remoteCommandButton("left", systemName: "chevron.left", for: accessory)
                            .offset(x: -82)
                        remoteCommandButton("right", systemName: "chevron.right", for: accessory)
                            .offset(x: 82)

                        Button {
                            impact(.rigid)
                            Task {
                                await model.sendMediaRemoteCommand("select", for: accessory)
                            }
                        } label: {
                            Circle()
                                .fill(Color.white.opacity(0.12))
                                .frame(width: 88, height: 88)
                                .overlay {
                                    Text("OK")
                                        .font(.system(size: 17, weight: .semibold))
                                        .foregroundStyle(.white.opacity(0.90))
                                }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Select")
                    }

                    HStack(spacing: 24) {
                        remoteCommandButton("menu", systemName: "chevron.backward", for: accessory)
                            .accessibilityLabel("Menu")
                        remoteCommandButton("home", systemName: "house.fill", for: accessory)
                            .accessibilityLabel("Home")
                        remoteCommandButton(
                            model.state(for: accessory).state == "playing" ? "pause" : "play",
                            systemName: model.state(for: accessory).state == "playing"
                                ? "pause.fill"
                                : "play.fill",
                            for: accessory
                        )
                        .accessibilityLabel(
                            model.state(for: accessory).state == "playing" ? "Pause" : "Play"
                        )
                    }

                    HStack(spacing: 24) {
                        remoteCommandButton("volume_down", systemName: "speaker.minus.fill", for: accessory)
                            .accessibilityLabel("Volume down")
                        remoteCommandButton("volume_up", systemName: "speaker.plus.fill", for: accessory)
                            .accessibilityLabel("Volume up")
                    }
                }
                .padding(.top, 12)
            }
            .navigationTitle(stateTitle(for: accessory))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    // This sheet only ever opens for an accessory with a
                    // paired `remote.*` entity (that's what the tile's
                    // remote-icon button that opens it is gated on), so
                    // `remote.turn_on`/`turn_off` — a base capability
                    // every `RemoteEntity` implements, not something
                    // optional a feature bit could be missing for — is
                    // always available here, no extra capability check
                    // needed.
                    Button {
                        impact(.rigid)
                        Task { await model.mediaTogglePower(accessory) }
                    } label: {
                        Image(systemName: "power")
                            .font(.system(size: 17, weight: .semibold))
                    }
                    .accessibilityLabel("Power")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        mediaRemoteAccessory = nil
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func remoteCommandButton(
        _ command: String,
        systemName: String,
        for accessory: SmartAccessory
    ) -> some View {
        Button {
            impact(.light)
            Task {
                await model.sendMediaRemoteCommand(command, for: accessory)
            }
        } label: {
            Image(systemName: systemName)
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(.white.opacity(0.88))
                .frame(width: 52, height: 52)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Circle())
    }

    private func stateTitle(for accessory: SmartAccessory) -> String {
        model.state(for: accessory).name ?? accessory.fallbackName
    }

    /// Same ramp `alarmModePill`'s own text content fades in/out on —
    /// shared with the `ContinuousAccessoryBulb` icon's opacity (inverted)
    /// so the two visually hand off to each other instead of overlapping.
    /// The icon bridges the tile↔detail transition (matched geometry, same
    /// as every other kind); the pill's row list owns the settled-open
    /// state, since there's no room for both at once inside the same
    /// small pill.
    ///
    /// Identical to `morphingSurface`'s `controlsOpacity` (the ramp
    /// light's `detailColorControls` swatches use) — reused verbatim
    /// rather than a bespoke alarm ramp. Several rounds of tuning this as
    /// its own independent, directionally-split ramp never actually got
    /// alarm's close as smooth as light's, because the real problem
    /// wasn't the thresholds: alarm's pill BACKGROUND was gated by this
    /// same value too (see `alarmModePill`'s old comment history), so
    /// tightening the ramp compressed the background crossfade, the row
    /// fade, and the icon handoff into the same short window all at
    /// once — three simultaneous fast opacity flips reading as a flash,
    /// not a smooth fade, no matter how that window was tuned. Light
    /// never needed a ramp for ITS background because `morphingSurface`'s
    /// base surface crossfades linearly across the FULL progress range —
    /// no legibility concern, so no threshold needed at all — and only
    /// gates its EXTRA controls (the color swatches) with this ramp.
    /// `alarmModePill` below now follows the same split.
    private func alarmPillContentOpacity(progress: CGFloat) -> Double {
        ramp(min(max(progress, 0), 1), from: 0.90, to: 0.985)
    }

    /// Security's own twin of `morphingSurface` — the pill itself IS the
    /// Home/Away/Night/Off control (text rows separated by thin dividers,
    /// the current mode highlighted with a rounded inset), not a fillable
    /// brightness surface with a separate row of controls underneath. Same
    /// `frame`/`cornerRadius` growth as `morphingSurface` gets passed
    /// (interpolated from the tile to `dimmerFrame`'s pill by the caller).
    /// `ContinuousAccessoryBulb` still renders on top of this (see
    /// `morphOverlay`/`departingMorphOverlay`) for the matched-geometry
    /// tile↔detail transition, but fades out via `alarmPillContentOpacity`
    /// as this pill's own rows fade in, so the icon never sits visibly
    /// inside the open list.
    private func alarmModePill(
        accessory: SmartAccessory,
        state: LightUIState,
        frame: CGRect,
        cornerRadius: CGFloat,
        progress: CGFloat
    ) -> some View {
        let modes = ["armed_home", "armed_away", "armed_night", "disarmed"]
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        // Rows fade in only over the last ~10% of opening (and out over
        // the first ~10% of closing) — same `controlsOpacity` window
        // light's own extra controls use, so there's never a stretch
        // where four rows of text are legible inside a visibly
        // still-shrinking pill (the original "Home Away Night Off"
        // garble this ramp exists to prevent).
        let contentOpacity = alarmPillContentOpacity(progress: progress)
        let isTransitioning = state.alarmMode == "pending" || state.alarmMode == "arming"
        // HA's own pending/arming states don't say which mode they're
        // headed toward, so the sliding indicator's target while
        // transitioning comes from the last mode we actually requested
        // (`alarmPendingTargets`) instead of `state.alarmMode` directly.
        let selectedMode = isTransitioning
            ? (alarmPendingTargets[accessory.id] ?? "disarmed")
            : (state.alarmMode ?? "disarmed")
        let isSettledArmed = !isTransitioning && state.alarmMode != nil && state.alarmMode != "disarmed"

        return VStack(spacing: 0) {
            ForEach(Array(modes.enumerated()), id: \.element) { index, mode in
                let isSelected = mode == selectedMode
                // Steady, fully-armed selection gets bold black-on-teal
                // text (matching the reference); every other state —
                // idle "Off", or mid-transition amber — keeps the same
                // white text the unselected rows use.
                let isArmedHere = isSelected && isSettledArmed

                Button {
                    requestAlarmState(accessory, target: mode)
                } label: {
                    Text(alarmModeLabel(mode))
                        .font(.system(size: 17, weight: isArmedHere ? .semibold : .medium))
                        .foregroundStyle(isArmedHere ? .black : .white)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background {
                            if isSelected {
                                AlarmPulsingOpacity(isActive: isTransitioning) { pulse in
                                    Capsule(style: .continuous)
                                        .fill(alarmSelectionFillColor(mode: mode, isTransitioning: isTransitioning))
                                        .opacity(pulse)
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 4)
                                .matchedGeometryEffect(
                                    id: "alarmSelection-\(accessory.id)",
                                    in: alarmSelectionNamespace
                                )
                            }
                        }
                }
                .buttonStyle(.plain)

                if index < modes.count - 1 {
                    // A short, centered line rather than stretching to
                    // near the pill's own width — matches the reference,
                    // which reads as a small divider mark, not a full-
                    // width rule.
                    Rectangle()
                        .fill(Color.white.opacity(0.15))
                        .frame(width: 40, height: 1)
                }
            }
        }
        .opacity(contentOpacity)
        .frame(width: frame.width, height: frame.height)
        .background {
            // Mirrors `morphingSurface`'s own isOnOffOnly background
            // exactly: a plain, unconditional linear crossfade across the
            // FULL `progress` range, not gated by `contentOpacity` — the
            // pill's own rows are always white text, and letting the
            // background go solid white while armed made them unreadable,
            // but that's a reason for the row-list's OWN opacity to ramp
            // separately, not for the background to share its timing. A
            // background tied to the row fade compressed both into the
            // same short window on close, reading as a flash rather than
            // a smooth handoff. Un-gating it means the true tile surface
            // is already fully in place well before the pill visually
            // reads as "closed," so there's nothing left to pop when the
            // ghost is removed, AND the crossfade itself is smooth the
            // whole way through, exactly like every other kind's tile.
            ZStack {
                accessorySurface(shape: shape, isOn: state.state == "on")
                    .opacity(1 - progress)
                accessorySurface(shape: shape, isOn: false)
                    .opacity(progress)
            }
        }
        .clipShape(shape)
        .shadow(
            color: Color.black.opacity(0.34 * Double(progress)),
            radius: 24 * progress,
            y: 14 * progress
        )
        .position(x: frame.midX, y: frame.midY)
        .allowsHitTesting(progress > 0.88)
    }

    // MARK: - Alarm keypad

    /// A code prompt for whichever arm/disarm action is waiting on one —
    /// see `requestAlarmState`/`pendingAlarmAction`. Its own top-level
    /// Z-stack layer (root body, zIndex 60), not nested inside the
    /// accessory detail's own overlay, since it can be triggered from
    /// `alarmModePill` but needs to sit above that detail and dismiss
    /// independently of it.
    /// Full screen, not a floating card over a dimmed backdrop — the
    /// previous version left the accessory detail and its own gradient
    /// visible (and dimmed) behind a translucent rounded card, which read
    /// as an inconsistent, slightly-off improvisation next to how every
    /// other full-screen surface in this app (Climate, the chip system)
    /// actually works: content sitting directly on the app's own
    /// `dashboardBackground` gradient, no separate floating card at all.
    /// Buttons are real Liquid Glass (`.glassEffect`, the same API
    /// `resizeButton`/`detailSettingsButton` already use elsewhere), not a
    /// A native sliding sheet, same presentation mechanics as `issuesSheet`
    /// (`.sheet(item:)`, `NavigationStack`, a toolbar close button) instead
    /// of a custom full-screen Z-stack overlay with its own hand-rolled
    /// fade transition and tap-outside-to-dismiss — sheets already give
    /// the real slide-up-from-bottom motion and swipe-to-dismiss for free.
    /// Also opts OUT of the app's otherwise-universal
    /// `.preferredColorScheme(.dark)` the same way `issuesSheet` does, so
    /// it follows the system's actual light/dark setting — every color
    /// here is a semantic system one for that reason.
    private func alarmKeypadSheet(for pending: PendingAlarmAction) -> some View {
        let accessoryName = model.state(for: pending.accessory).name ?? pending.accessory.fallbackName

        return NavigationStack {
            VStack(spacing: 36) {
                VStack(spacing: 8) {
                    Text(accessoryName)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text(alarmModeLabel(pending.target))
                        .font(.system(size: 28, weight: .bold))
                        .foregroundStyle(.primary)
                    Text(
                        alarmKeypadError
                            ? "Incorrect Passcode"
                            : (pending.target == "disarmed" ? "Enter code to disarm" : "Enter code to arm")
                    )
                    .font(.system(size: 14))
                    .foregroundStyle(alarmKeypadError ? .red : .secondary)
                }
                .padding(.top, 16)

                HStack(spacing: 12) {
                    ForEach(0..<alarmKeypadCode.count, id: \.self) { _ in
                        Circle()
                            .fill(Color.primary)
                            .frame(width: 10, height: 10)
                    }
                }
                .frame(minHeight: 10)
                .offset(x: alarmKeypadShakeOffset)

                // Submit lives in the grid itself, next to 0, sized the
                // same as every digit key — no separate button row.
                alarmKeypadGrid

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(Color(.systemGroupedBackground))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        cancelAlarmKeypad()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .bold))
                            .frame(width: 30, height: 30)
                    }
                    .accessibilityLabel("Cancel")
                }
            }
        }
        .preferredColorScheme(systemColorScheme)
    }

    private var alarmKeypadGrid: some View {
        let rows: [[String]] = [
            ["1", "2", "3"],
            ["4", "5", "6"],
            ["7", "8", "9"],
            ["submit", "0", "⌫"]
        ]

        return VStack(spacing: 20) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(spacing: 20) {
                    ForEach(row, id: \.self) { key in
                        alarmKeypadButton(key)
                    }
                }
            }
        }
    }

    /// Every key — digits, delete, submit — plays the same system sound
    /// (`1104`, "Tock") real Passcode/Lock Screen entry uses for each key
    /// press, via `AudioServicesPlaySystemSound`. There's no public API
    /// that plays "the passcode sound" by name; this is the same numeric
    /// `SystemSoundID` Apple's own passcode UI happens to use internally
    /// (confirmed against a public catalog of iOS system sound IDs — see
    /// `alarmKeypadTapSound`), not a custom asset bundled with the app.
    @ViewBuilder
    private func alarmKeypadButton(_ key: String) -> some View {
        if key == "submit" {
            // Identical to every digit/backspace key below in every visual
            // respect. `.disabled(...)` auto-dims a button regardless of
            // any opacity set explicitly — the empty-code guard lives
            // inside the action instead, so tapping it while empty is
            // just a no-op rather than something that changes how it looks.
            Button {
                guard !alarmKeypadCode.isEmpty else { return }
                playAlarmKeypadTapSound()
                submitAlarmKeypad()
            } label: {
                Image(systemName: "checkmark")
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(.primary)
                    .frame(width: 72, height: 72)
                    .background(Color(.secondarySystemGroupedBackground), in: Circle())
            }
            .buttonStyle(.plain)
        } else {
            Button {
                playAlarmKeypadTapSound()
                if key == "⌫" {
                    if !alarmKeypadCode.isEmpty {
                        alarmKeypadCode.removeLast()
                    }
                } else {
                    alarmKeypadError = false
                    alarmKeypadCode.append(key)
                }
            } label: {
                Text(key)
                    .font(.system(size: key == "⌫" ? 22 : 26, weight: .medium))
                    .foregroundStyle(.primary)
                    .frame(width: 72, height: 72)
                    .background(Color(.secondarySystemGroupedBackground), in: Circle())
            }
            .buttonStyle(.plain)
        }
    }

    /// `SystemSoundID` 1104 ("Tock.caf", category "KeyPressed" in Apple's
    /// own system sound catalog) — the exact sound iOS's real Lock Screen/
    /// passcode keypad plays per key. `AudioServicesPlaySystemSound` is
    /// fire-and-forget (no completion, no error to handle), matching every
    /// other haptic/sound call site in this file.
    private func playAlarmKeypadTapSound() {
        AudioServicesPlaySystemSound(1104)
    }

    @ViewBuilder
    /// The card surface only — the floating icon/thumb badge is rendered
    /// separately by `ContinuousAccessoryBulb`, a sibling in the overlay
    /// ZStack, not nested in here. See that struct's doc comment for why.
    private func morphingSurface(
        accessory: SmartAccessory,
        state: LightUIState,
        isOn: Bool,
        frame: CGRect,
        renderedBrightness: Double,
        renderedOverscroll: CGFloat,
        cornerRadius: CGFloat,
        progress: CGFloat
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let detailAppearance = Double(progress)
        let tileAppearance = Double(1 - progress)
        let tileIsOn = state.state == "on"
        let effectiveOverscroll = renderedOverscroll * progress
        let surfaceHeight = frame.height + abs(effectiveOverscroll)
        let surfaceOffsetY = effectiveOverscroll / 2
        let isOnOffOnly = !state.supportsBrightness
        // Fans don't report an `rgb_color` — `state.color` stays at its
        // neutral white default — so the speed fill uses the fan's own
        // accent instead, matching the icon rather than rendering white.
        let displayFillColor = accessory.kind == .fan
            ? Palette.activeIconBlue
            : state.color

        if isOnOffOnly {
            ZStack(alignment: .bottom) {
                accessorySurface(shape: shape, isOn: tileIsOn)
                    .opacity(tileAppearance)

                shape
                    .fill(Palette.dimmerOffSurface)
                    .opacity(detailAppearance)
            }
            .frame(width: frame.width, height: frame.height)
            .clipShape(shape)
            .shadow(
                color: Color.black.opacity(0.34 * Double(progress)),
                radius: 24 * progress,
                y: 14 * progress
            )
            .contentShape(shape)
            .onTapGesture {
                guard progress > 0.88 else { return }
                toggleDetailPower(accessory, state: state, isOn: isOn)
            }
            .position(x: frame.midX, y: frame.midY)
            .accessibilityRepresentation {
                Toggle(
                    isOn: Binding(
                        get: { isOn },
                        set: { _ in
                            toggleDetailPower(accessory, state: state, isOn: isOn)
                        }
                    )
                ) {
                    Text(state.name ?? accessory.fallbackName)
                }
            }
        } else {
            ZStack(alignment: .bottom) {
                accessorySurface(shape: shape, isOn: tileIsOn)
                    .opacity(tileAppearance)

                shape
                    .fill(Palette.dimmerOffSurface)
                    .opacity(detailAppearance)

                displayFillColor
                    .opacity(isOn ? 0.94 * detailAppearance : 0)
                    .frame(height: surfaceHeight * renderedBrightness)
                    .frame(maxWidth: .infinity)
            }
            .frame(width: frame.width, height: surfaceHeight)
            .clipShape(shape)
            .offset(y: surfaceOffsetY)
            .shadow(
                color: Color.black.opacity(0.34 * Double(progress)),
                radius: 24 * progress,
                y: 14 * progress
            )
            .contentShape(shape)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard progress > 0.94 else { return }

                        if value.translation == .zero {
                            dimmerDragStartBrightness = draftBrightness
                        }

                        let inset: CGFloat = 6
                        let usableHeight = max(frame.height - inset * 2, 1)
                        // Track brightness as a delta from where the gesture
                        // started, not the finger's absolute position — anchoring
                        // to absolute position would snap the value to wherever
                        // the touch began, which is jarring when starting a drag
                        // mid-pill (e.g. while already full or empty).
                        let rawBrightness = dimmerDragStartBrightness
                            - Double(value.translation.height) / Double(usableHeight)
                        let rawY = (1 - rawBrightness) * Double(usableHeight)
                        let localY = min(max(rawY, 0), Double(usableHeight))
                        let brightness = 1 - localY / Double(usableHeight)
                        let excess = rawY < 0
                            ? rawY
                            : rawY > Double(usableHeight) ? rawY - Double(usableHeight) : 0
                        let wasOn = draftBrightness > 0.005
                        let nextBrightness = min(max(brightness, 0), 1)
                        let overdrawLimit = min(
                            10.5,
                            max(6, frame.height * 0.02)
                        )

                        var transaction = Transaction()
                        transaction.disablesAnimations = true
                        withTransaction(transaction) {
                            draftBrightness = nextBrightness
                            dimmerOverscroll = rubberBand(
                                CGFloat(excess),
                                limit: overdrawLimit
                            )
                        }

                        let isNowOn = nextBrightness > 0.005
                        if wasOn != isNowOn {
                            animateDetailBulb(isOn: isNowOn)
                        }
                    }
                    .onEnded { value in
                        guard progress > 0.94 else { return }
                        withAnimation(.spring(duration: 0.32, bounce: 0.28)) {
                            dimmerOverscroll = 0
                        }

                        let tapThreshold: CGFloat = 8
                        let dragDistance = hypot(
                            value.translation.width,
                            value.translation.height
                        )

                        if dragDistance < tapThreshold {
                            let inset: CGFloat = 6
                            let usableHeight = max(frame.height - inset * 2, 1)
                            let rawY = value.location.y - inset
                            let localY = min(max(rawY, 0), usableHeight)
                            let brightness = 1 - Double(localY / usableHeight)
                            let wasOn = draftBrightness > 0.005
                            let nextBrightness = min(max(brightness, 0), 1)

                            draftBrightness = nextBrightness

                            let isNowOn = nextBrightness > 0.005
                            if wasOn != isNowOn {
                                animateDetailBulb(isOn: isNowOn)
                            }
                        }

                        impact(draftBrightness == 0 ? .rigid : .light)
                        Task {
                            await model.setBrightness(draftBrightness, for: accessory)
                        }
                    }
            )
            .position(x: frame.midX, y: frame.midY)
            .accessibilityRepresentation {
                Slider(
                    value: Binding(
                        get: { draftBrightness },
                        set: { newValue in
                            let wasOn = draftBrightness > 0.005
                            draftBrightness = newValue
                            let isNowOn = newValue > 0.005
                            if wasOn != isNowOn {
                                animateDetailBulb(isOn: isNowOn)
                            }
                            Task {
                                await model.setBrightness(newValue, for: accessory)
                            }
                        }
                    ),
                    in: 0...1,
                    step: 0.05
                ) {
                    Text("\(state.name ?? accessory.fallbackName) brightness")
                }
                .accessibilityValue(
                    "\(Int((draftBrightness * 100).rounded())) percent"
                )
                .accessibilityAction(named: isOn ? "Turn off" : "Turn on") {
                    toggleDetailPower(accessory, state: state, isOn: isOn)
                }
            }
        }
    }

    private func detailColorControls(
        accessory: SmartAccessory,
        state: LightUIState,
        size: CGSize,
        safeArea _: EdgeInsets,
        opacity: Double
    ) -> some View {
        let spacing = max(
            14,
            (size.width - 40 - 5 * Layout.colorControlSize) / 4
        )

        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: spacing) {
                ForEach(detailPresets(for: state)) { preset in
                    colorPresetButton(preset, accessory: accessory)
                }

                colorWheelButton(state: state)
            }
            .padding(.leading, 9)
            .padding(.trailing, 31)
            .frame(height: 80)
        }
        .scrollClipDisabled()
        .defaultScrollAnchor(.trailing)
        .id(accessory.id)
        .frame(width: size.width, height: 80)
        .position(
            x: size.width / 2,
            y: size.height - 149
        )
        .opacity(opacity)
        .scaleEffect(0.96 + 0.04 * opacity)
        .offset(y: (1 - opacity) * 8)
        .allowsHitTesting(opacity > 0.92)
    }

    private func colorWheelButton(state: LightUIState) -> some View {
        Button {
            beginColorEditing(state: state)
        } label: {
            if state.supportsColor {
                Circle()
                    .fill(
                        AngularGradient(
                            colors: [
                                .red, .yellow, .green, .cyan,
                                .blue, .purple, .pink, .red
                            ],
                            center: .center
                        )
                    )
                    .overlay {
                        Circle()
                            .fill(
                                RadialGradient(
                                    colors: [
                                        .white,
                                        .white.opacity(0.82),
                                        .white.opacity(0)
                                    ],
                                    center: .center,
                                    startRadius: 0,
                                    endRadius: Layout.colorControlSize * 0.47
                                )
                            )
                    }
                    .overlay {
                        Circle()
                            .strokeBorder(Color.white.opacity(0.26), lineWidth: 1)
                    }
                    .shadow(color: Color.purple.opacity(0.20), radius: 10, y: 4)
            } else {
                ZStack {
                    Circle()
                        .fill(
                            AngularGradient(
                                colors: [
                                    temperatureColor(
                                        kelvin: state.minColorTemperatureKelvin
                                    ),
                                    .white,
                                    temperatureColor(
                                        kelvin: state.maxColorTemperatureKelvin
                                    ),
                                    .white,
                                    temperatureColor(
                                        kelvin: state.minColorTemperatureKelvin
                                    )
                                ],
                                center: .center
                            )
                        )

                    Circle()
                        .fill(Color.black.opacity(0.62))
                        .padding(4)

                    Circle()
                        .fill(state.color)
                        .padding(7)
                }
                .shadow(color: state.color.opacity(0.18), radius: 8, y: 3)
            }
        }
        .frame(
            width: Layout.colorControlSize,
            height: Layout.colorControlSize
        )
        .buttonStyle(.plain)
        .accessibilityLabel(
            state.supportsColor ? "Choose custom color" : "Choose white temperature"
        )
    }

    private func detailPresets(for state: LightUIState) -> [ColorPreset] {
        if state.supportsColor {
            return coolColorPresets + warmColorPresets
        }

        return CasaGlowTemperatureScale.presets(
            minimumKelvin: state.minColorTemperatureKelvin,
            maximumKelvin: state.maxColorTemperatureKelvin
        ).reversed().map { preset in
            return ColorPreset(
                id: "temperature-\(preset.kelvin)",
                name: preset.name,
                color: preset.color,
                kelvin: preset.kelvin
            )
        }
    }

    private func beginColorEditing(state: LightUIState) {
        colorEditorOriginalColor = state.color
        colorEditorOriginalBrightness = draftBrightness
        colorEditorOriginalTemperatureKelvin = Double(
            state.colorTemperatureKelvin
                ?? (state.minColorTemperatureKelvin + state.maxColorTemperatureKelvin) / 2
        )
        colorEditorCommitted = false
        draftColor = state.color
        draftBrightness = min(max(draftBrightness, 0), 1)
        draftTemperatureKelvin = colorEditorOriginalTemperatureKelvin
        colorEditorUsesTemperature = !state.supportsColor && state.supportsColorTemperature
        selectedColorPreset = nil
        impact(.soft)
        showingColorPicker = true
    }

    private func colorPresetButton(
        _ preset: ColorPreset,
        accessory: SmartAccessory
    ) -> some View {
        Button {
            if let kelvin = preset.kelvin {
                applyTemperature(
                    kelvin,
                    presetID: preset.id,
                    to: accessory
                )
            } else {
                applyColor(
                    preset.color,
                    presetID: preset.id,
                    to: accessory
                )
            }
        } label: {
            ZStack {
                Circle()
                    .fill(preset.color)

                Circle()
                    .strokeBorder(
                        Color.white.opacity(
                            selectedColorPreset == preset.id ? 0.92 : 0.20
                        ),
                        lineWidth: selectedColorPreset == preset.id ? 3 : 1
                    )

                if selectedColorPreset == preset.id {
                    Image(systemName: "checkmark")
                        .font(.system(size: 13, weight: .black))
                        .foregroundStyle(Color.black.opacity(0.64))
                }
            }
            .frame(
                width: Layout.colorControlSize,
                height: Layout.colorControlSize
            )
            .shadow(color: preset.color.opacity(0.22), radius: 10, y: 4)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(preset.name)
        .accessibilityValue(
            selectedColorPreset == preset.id ? "Selected" : ""
        )
        .accessibilityAddTraits(
            selectedColorPreset == preset.id ? .isSelected : []
        )
    }

    private func detailSettingsButton(
        size: CGSize,
        safeArea _: EdgeInsets,
        opacity: Double
    ) -> some View {
        Button {
            impact(.soft)
            accessorySettingsTarget = selectedAccessory
        } label: {
            Image(systemName: "gearshape.fill")
                .font(.system(size: 21, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 52, height: 52)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular, in: Circle())
        .position(
            x: size.width - 46,
            y: size.height - 26
        )
        .opacity(opacity)
        .scaleEffect(0.92 + 0.08 * opacity)
        .allowsHitTesting(opacity > 0.92)
        .accessibilityLabel("Accessory settings")
    }

    private func colorPickerSheet(for accessory: SmartAccessory) -> some View {
        let state = model.state(for: accessory)

        return NavigationStack {
            CasaGlowColorWorkbench(
                color: $draftColor,
                brightness: $draftBrightness,
                colorTemperatureKelvin: $draftTemperatureKelvin,
                usesColorTemperature: $colorEditorUsesTemperature,
                capabilities: CasaGlowColorEditorCapabilities(
                    supportsFullColor: state.supportsColor,
                    supportsColorTemperature: state.supportsColorTemperature,
                    minimumKelvin: state.minColorTemperatureKelvin,
                    maximumKelvin: state.maxColorTemperatureKelvin
                ),
                onBrightnessChange: { value in
                    colorBrightnessUpdateTask?.cancel()
                    colorBrightnessUpdateTask = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(70))
                        guard !Task.isCancelled else { return }
                        await model.setBrightness(value, for: accessory)
                    }
                },
                onTemperatureChange: { kelvin in
                    colorTemperatureUpdateTask?.cancel()
                    colorTemperatureUpdateTask = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(90))
                        guard !Task.isCancelled else { return }
                        await model.setColorTemperature(
                            kelvin,
                            brightness: draftBrightness,
                            for: accessory
                        )
                    }
                }
            )
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        let shouldRestoreBrightness = abs(
                            draftBrightness - colorEditorOriginalBrightness
                        ) > 0.005
                        colorBrightnessUpdateTask?.cancel()
                        colorTemperatureUpdateTask?.cancel()
                        restoreColorEditorDraft()
                        colorEditorCommitted = true
                        showingColorPicker = false
                        if shouldRestoreBrightness {
                            Task {
                                await model.setBrightness(
                                    colorEditorOriginalBrightness,
                                    for: accessory
                                )
                                if state.supportsColorTemperature {
                                    await model.setColorTemperature(
                                        Int(colorEditorOriginalTemperatureKelvin.rounded()),
                                        brightness: colorEditorOriginalBrightness,
                                        for: accessory
                                    )
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .bold))
                            .frame(width: 30, height: 30)
                    }
                    .accessibilityLabel("Cancel color changes")
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        colorBrightnessUpdateTask?.cancel()
                        colorTemperatureUpdateTask?.cancel()
                        colorEditorCommitted = true
                        if colorEditorUsesTemperature {
                            applyTemperature(
                                Int(draftTemperatureKelvin.rounded()),
                                presetID: nil,
                                brightness: draftBrightness,
                                to: accessory
                            )
                        } else {
                            applyColor(
                                draftColor,
                                presetID: nil,
                                brightness: draftBrightness,
                                to: accessory
                            )
                        }
                        showingColorPicker = false
                    } label: {
                        Image(systemName: "checkmark")
                            .font(.system(size: 13, weight: .bold))
                            .frame(width: 30, height: 30)
                    }
                    .buttonStyle(.glassProminent)
                    .tint(.orange)
                    .buttonBorderShape(.circle)
                    .accessibilityLabel("Apply color changes")
                }
            }
        }
        .onDisappear {
            if !colorEditorCommitted {
                colorBrightnessUpdateTask?.cancel()
                colorTemperatureUpdateTask?.cancel()
                restoreColorEditorDraft()
                Task {
                    await model.setBrightness(
                        colorEditorOriginalBrightness,
                        for: accessory
                    )
                    if state.supportsColorTemperature {
                        await model.setColorTemperature(
                            Int(colorEditorOriginalTemperatureKelvin.rounded()),
                            brightness: colorEditorOriginalBrightness,
                            for: accessory
                        )
                    }
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.hidden)
        .presentationCornerRadius(32)
        .presentationBackground(.clear)
        .interactiveDismissDisabled()
    }

    private func restoreColorEditorDraft() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            draftColor = colorEditorOriginalColor
            draftBrightness = colorEditorOriginalBrightness
            draftTemperatureKelvin = colorEditorOriginalTemperatureKelvin
        }
    }

    private func accessoryStatusLabel(for kind: SmartAccessory.Kind) -> String {
        switch kind {
        case .mediaPlayer: "Playback"
        case .security: "State"
        case .fan, .light, .mediaLight, .room: "Power"
        }
    }

    /// The gear-icon settings sheet for any accessory tile — same
    /// floating-card visual language as `sensorSettingsSheet`, and
    /// reuses `deviceInfoCard` outright for the Manufacturer section, so
    /// "the same for other entities" means one real implementation, not
    /// a lookalike. Diverges from the Apple Home reference on purpose in
    /// three places the user called out: no Suggested Scenes (nothing in
    /// this app corresponds to it), Automations links into CasaGlow's own
    /// automations list instead of exposing toggle rows this sheet can't
    /// actually edit, and there's no Default Audio Output row — HA's
    /// media_player domain has no concept of output-device routing, only
    /// a `source`/`source_list` the Source row below already covers for
    /// players that report one.
    private func accessorySettingsSheet(
        for accessory: SmartAccessory
    ) -> some View {
        // Always the LIVE accessory by id, not the possibly-stale
        // snapshot passed in when the sheet was first opened — same
        // reasoning as `sensorSettingsSheet`'s own `live` lookup, since a
        // room reassignment only lands after `refreshZones()` republishes
        // `model.zones`.
        let live = model.zones.flatMap(\.accessories).first(where: { $0.id == accessory.id }) ?? accessory
        let state = model.state(for: live)
        let isFavorite = favoriteAccessoryIDs.contains(live.id)
        let isInHomeView = !hiddenFromHomeAccessoryIDs.contains(live.id)

        return NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    // Header — icon, name, status subtitle, no card
                    // background, matching `sensorSettingsSheet`'s own
                    // header exactly.
                    HStack(spacing: 14) {
                        MDIIcon(iconSlug: live.symbol, size: 28)
                            .foregroundStyle(.primary)
                            .frame(width: 36, height: 36)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(state.name ?? live.fallbackName)
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundStyle(.primary)
                            Text(accessorySubtitle(state, kind: live.kind))
                                .font(.system(size: 15))
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }

                    // Editable name — same floating card + inline clear
                    // button as `sensorSettingsSheet`.
                    HStack(spacing: 14) {
                        MDIIcon(iconSlug: live.symbol, size: 22)
                            .foregroundStyle(.primary)
                            .frame(width: 28, height: 28)
                        TextField("Name", text: $accessoryNameDraft)
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundStyle(.primary)
                            .onSubmit {
                                commitAccessoryRename(live.id)
                            }
                        if !accessoryNameDraft.isEmpty {
                            Button {
                                accessoryNameDraft = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 20))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 16)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))

                    // Room — tappable, opens the shared wheel picker.
                    Button {
                        roomPickerDraft = live.room
                        showingRoomPicker = true
                    } label: {
                        HStack {
                            Text("Room")
                                .font(.system(size: 17))
                                .foregroundStyle(.primary)
                            Spacer()
                            Text(live.room)
                                .font(.system(size: 17))
                                .foregroundStyle(.orange)
                        }
                        .padding(.horizontal, 18)
                        .padding(.vertical, 14)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    VStack(alignment: .leading, spacing: 8) {
                        VStack(spacing: 0) {
                            Toggle(isOn: Binding(
                                get: { isInHomeView },
                                set: { newValue in
                                    if newValue {
                                        setAccessoryInHomeView(
                                            live.id,
                                            isIncluded: true
                                        )
                                    } else {
                                        // The state change alone already
                                        // updates the dashboard grid
                                        // underneath instantly (one shared
                                        // `@State` set drives both), but
                                        // that's invisible while this sheet
                                        // AND the accessory's own full-
                                        // screen detail are still covering
                                        // it. Closing both automatically
                                        // drops the user straight back to
                                        // the dashboard, where the tile is
                                        // already gone — no manual
                                        // backing-out through two screens
                                        // to actually see it take effect.
                                        setAccessoryInHomeView(
                                            live.id,
                                            isIncluded: false
                                        )
                                        accessorySettingsTarget = nil
                                        closeDetail()
                                    }
                                }
                            )) {
                                Text("Add to Home View")
                                    .font(.system(size: 17))
                                    .foregroundStyle(.primary)
                            }
                            .padding(.horizontal, 18)
                            .padding(.vertical, 14)

                            Rectangle()
                                .fill(Color(.separator))
                                .frame(height: 1)
                                .padding(.leading, 18)

                            Toggle(isOn: Binding(
                                get: { isFavorite },
                                set: { newValue in
                                    if newValue {
                                        favoriteAccessoryIDs.insert(live.id)
                                    } else {
                                        favoriteAccessoryIDs.remove(live.id)
                                    }
                                }
                            )) {
                                Text("Include in Favorites")
                                    .font(.system(size: 17))
                                    .foregroundStyle(.primary)
                            }
                            .padding(.horizontal, 18)
                            .padding(.vertical, 14)
                        }
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))

                        Text("Tiles hidden from Home View won’t appear on the dashboard. Favorites appear together at the top.")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 18)
                    }

                    if live.kind == .light || live.kind == .mediaLight {
                        lightGroupingSettingsSection(for: live)
                    }

                    accessoryAutomationsCard(for: live)

                    accessoryStatusCard(for: live, state: state)

                    if live.kind == .mediaPlayer, !state.mediaSources.isEmpty {
                        accessorySourceRow(for: live, state: state)
                    }

                    if !live.isCasaGlowLightGroup {
                        deviceInfoCard(for: live.id, integrationEntityId: state.mediaRemoteEntityId)

                        Button {
                            withAnimation(.spring(duration: 0.28, bounce: 0.15)) {
                                showingRemoveAccessoryConfirm = true
                            }
                        } label: {
                            Text("Remove Accessory")
                                .font(.system(size: 17))
                                .foregroundStyle(.orange)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 16)
                                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .anchorPreference(key: RemoveAccessoryAnchorKey.self, value: .bounds) { $0 }
                    }
                }
                .padding(.horizontal, Layout.pageInset)
                .padding(.top, 12)
                .padding(.bottom, 32)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        commitAccessoryRename(live.id)
                        accessorySettingsTarget = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .bold))
                            .frame(width: 30, height: 30)
                    }
                    .accessibilityLabel("Close")
                }
            }
            .onDisappear {
                commitAccessoryRename(live.id)
            }
            // Nested here (inside this sheet's own NavigationStack), not
            // as a root-level sibling `.sheet` — same stacking reasoning
            // as `sensorSettingsSheet`'s own attachment point.
            .sheet(isPresented: $showingRoomPicker) {
                roomPickerSheet { option in
                    Task {
                        await model.reassignAccessoryRoom(live.id, toAreaId: option.id)
                    }
                }
            }
            .sheet(isPresented: $showingLightGrouping) {
                lightGroupingSheet(seed: live)
            }
            .sheet(isPresented: $showingRelatedAutomationsList) {
                NavigationStack {
                    CasaGlowAutomationsView(initialSearchText: relatedAutomationsSearchText)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") {
                                    showingRelatedAutomationsList = false
                                }
                            }
                        }
                }
                .preferredColorScheme(systemColorScheme)
            }
            // Resolves `RemoveAccessoryAnchorKey`'s anchor against THIS
            // `GeometryReader`'s own proxy — the anchor was captured on
            // the button below, however far down the scrolled content it
            // sits, but resolving it here always yields the button's
            // current position in this sheet's own coordinate space, no
            // scroll offset bookkeeping required.
            .overlayPreferenceValue(RemoveAccessoryAnchorKey.self) { anchor in
                GeometryReader { geo in
                    if showingRemoveAccessoryConfirm, let anchor {
                        let buttonFrame = geo[anchor]
                        ZStack {
                            // No dimming scrim — a real Liquid Glass
                            // popup reads as its own floating surface
                            // against the still-fully-visible sheet
                            // behind it, not a dimmed backdrop the way a
                            // sheet/alert darkens what's behind it. Still
                            // hit-testable everywhere for tap-outside-to-
                            // dismiss, just invisible.
                            Color.clear
                                .contentShape(Rectangle())
                                .ignoresSafeArea()
                                .onTapGesture {
                                    withAnimation(.easeOut(duration: 0.18)) {
                                        showingRemoveAccessoryConfirm = false
                                    }
                                }

                            // Sized to exactly the empty region above the
                            // button and bottom-aligned within it, so the
                            // card's bottom edge always lands flush against
                            // the button's top edge regardless of the
                            // card's own (text-dependent) height — no
                            // manual height estimate to get wrong.
                            VStack {
                                Spacer(minLength: 0)
                                removeAccessoryConfirmCard(for: live, state: state)
                                    .padding(.bottom, 10)
                            }
                            .frame(width: geo.size.width, height: max(buttonFrame.minY, 0), alignment: .bottom)
                        }
                        .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .bottom)))
                    }
                }
            }
        }
        .task(id: accessory.id) {
            accessoryNameDraft = state.name ?? live.fallbackName
            relatedAutomationsForSheet = await model.relatedAutomations(for: live.id)
        }
        .preferredColorScheme(systemColorScheme)
    }

    @ViewBuilder
    private func lightGroupingSettingsSection(for accessory: SmartAccessory) -> some View {
        let members = model.groupMembers(for: accessory)
        let candidates = model.lightGroupCandidates(for: accessory)

        VStack(alignment: .leading, spacing: 8) {
            Text("Group")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.leading, 18)

            if accessory.isCasaGlowLightGroup {
                VStack(spacing: 0) {
                    HStack {
                        Text("Accessories")
                            .font(.system(size: 17))
                            .foregroundStyle(.primary)
                        Spacer()
                        Text("\(members.count)")
                            .font(.system(size: 17))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)

                    Rectangle()
                        .fill(Color(.separator))
                        .frame(height: 1)
                        .padding(.leading, 18)

                    Button {
                        ungroupLightAccessories(accessory)
                    } label: {
                        Text("Ungroup Accessories")
                            .font(.system(size: 17))
                            .foregroundStyle(.orange)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 14)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .background(
                    Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                )

                Text("Ungroup these accessories to control each light separately again.")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 18)
            } else if candidates.count > 1 {
                Button {
                    lightGroupNameDraft = "\(accessory.room) Lights"
                    selectedLightGroupMemberIDs = [accessory.id]
                    showingLightGrouping = true
                } label: {
                    Text("Group with Other Accessories…")
                        .font(.system(size: 17))
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 16)
                        .background(
                            Color(.secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Text("Group this accessory with others to treat them like one accessory.")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 18)
            }
        }
    }

    private func lightGroupingSheet(seed: SmartAccessory) -> some View {
        let candidates = model.lightGroupCandidates(for: seed)
        let canCreate = selectedLightGroupMemberIDs.count >= 2
            && !lightGroupNameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Group Name")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.leading, 18)

                        HStack(spacing: 12) {
                            Image(systemName: "lightbulb.2.fill")
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundStyle(.orange)
                                .frame(width: 28)
                            TextField("Group Name", text: $lightGroupNameDraft)
                                .font(.system(size: 18, weight: .semibold))
                            if !lightGroupNameDraft.isEmpty {
                                Button {
                                    lightGroupNameDraft = ""
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 19))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 18)
                        .padding(.vertical, 15)
                        .background(
                            Color(.secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                        )
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Accessories")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.leading, 18)

                        VStack(spacing: 0) {
                            ForEach(Array(candidates.enumerated()), id: \.element.id) { index, candidate in
                                let isSeed = candidate.id == seed.id
                                let isSelected = selectedLightGroupMemberIDs.contains(candidate.id)
                                Button {
                                    guard !isSeed else { return }
                                    if isSelected {
                                        selectedLightGroupMemberIDs.remove(candidate.id)
                                    } else {
                                        selectedLightGroupMemberIDs.insert(candidate.id)
                                    }
                                    impact(.soft)
                                } label: {
                                    HStack(spacing: 13) {
                                        Circle()
                                            .fill(Color(.systemGray5))
                                            .frame(width: 42, height: 42)
                                            .overlay {
                                                MDIIcon(iconSlug: candidate.symbol, size: 21)
                                                    .foregroundStyle(.primary)
                                            }

                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(model.state(for: candidate).name ?? candidate.fallbackName)
                                                .font(.system(size: 17))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            Text(candidate.room)
                                                .font(.system(size: 13))
                                                .foregroundStyle(.secondary)
                                        }

                                        Spacer()

                                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                            .font(.system(size: 22, weight: .semibold))
                                            .foregroundStyle(isSelected ? Color.orange : Color.secondary)
                                    }
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 10)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityValue(isSelected ? "Selected" : "Not selected")

                                if index < candidates.count - 1 {
                                    Rectangle()
                                        .fill(Color(.separator))
                                        .frame(height: 1)
                                        .padding(.leading, 71)
                                }
                            }
                        }
                        .background(
                            Color(.secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                        )

                        Text("Selected lights will appear as one tile and share one set of controls.")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 18)
                    }
                }
                .padding(.horizontal, Layout.pageInset)
                .padding(.top, 12)
                .padding(.bottom, 32)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Group Accessories")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        showingLightGrouping = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .bold))
                            .frame(width: 30, height: 30)
                    }
                    .accessibilityLabel("Cancel")
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        createLightGroup(from: seed)
                    } label: {
                        Image(systemName: "checkmark")
                            .font(.system(size: 13, weight: .bold))
                            .frame(width: 30, height: 30)
                    }
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.circle)
                    .tint(.orange)
                    .disabled(!canCreate)
                    .accessibilityLabel("Create group")
                }
            }
        }
        .preferredColorScheme(systemColorScheme)
        .presentationDetents([.large])
        .presentationDragIndicator(.hidden)
        .presentationCornerRadius(32)
    }

    private func createLightGroup(from seed: SmartAccessory) {
        guard let zone = model.zones.first(where: { zone in
            zone.accessories.contains { $0.id == seed.id }
        }) else { return }
        let previousOrder = accessoryOrder[zone.id] ?? zone.accessories.map(\.id)
        let selected = selectedLightGroupMemberIDs
        guard let group = model.createLightGroup(
            named: lightGroupNameDraft,
            memberIDs: Array(selected),
            seededBy: seed
        ) else { return }

        let insertionIndex = previousOrder.firstIndex(where: { selected.contains($0) })
            ?? previousOrder.endIndex
        var nextOrder = previousOrder.filter { !selected.contains($0) }
        nextOrder.insert(group.id, at: min(insertionIndex, nextOrder.endIndex))
        accessoryOrder[zone.id] = nextOrder

        if !largeTiles.isDisjoint(with: selected) { largeTiles.insert(group.id) }
        if !favoriteAccessoryIDs.isDisjoint(with: selected) { favoriteAccessoryIDs.insert(group.id) }

        showingLightGrouping = false
        accessorySettingsTarget = nil
        closeDetail()
    }

    private func ungroupLightAccessories(_ accessory: SmartAccessory) {
        guard let group = model.groupDefinition(for: accessory.id) else { return }
        let currentOrder = accessoryOrder[group.zoneID]
            ?? model.zones.first(where: { $0.id == group.zoneID })?.accessories.map(\.id)
            ?? [group.id]
        let groupIndex = currentOrder.firstIndex(of: group.id) ?? currentOrder.endIndex
        var nextOrder = currentOrder.filter { $0 != group.id }
        nextOrder.insert(contentsOf: group.memberIDs, at: min(groupIndex, nextOrder.endIndex))
        accessoryOrder[group.zoneID] = nextOrder

        largeTiles.remove(group.id)
        favoriteAccessoryIDs.remove(group.id)
        hiddenFromHomeAccessoryIDs.remove(group.id)
        model.ungroupLightAccessories(accessory)
        // The settings sheet's shared onDisappear rename hook must not try
        // to send the now-dissolved synthetic group id to HA.
        accessoryNameDraft = ""
        accessorySettingsTarget = nil
        closeDetail()
    }

    /// The floating confirmation card itself — Apple Home's own remove
    /// confirmation, not a system `.confirmationDialog` (which always
    /// slides up as its own bottom sheet on iPhone).
    private func removeAccessoryConfirmCard(for accessory: SmartAccessory, state: LightUIState) -> some View {
        VStack(spacing: 14) {
            Text("Removing \(state.name ?? accessory.fallbackName) will remove it from Home Assistant’s entity registry. You can add it back from the integration it came from.")
                .font(.system(size: 15))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                showingRemoveAccessoryConfirm = false
                Task {
                    await model.removeAccessory(accessory.id)
                }
                accessorySettingsTarget = nil
                closeDetail()
            } label: {
                Text("Remove")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(Color(.systemGray5), in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(16)
        .frame(width: 230)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    /// Real automations referencing this accessory (directly or via its
    /// device) — each row "links" to CasaGlow's own Automations list
    /// filtered to that automation's name, since this app has no
    /// automation editor to open in place.
    @ViewBuilder
    private func accessoryAutomationsCard(for accessory: SmartAccessory) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Automations")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.secondary)

            if relatedAutomationsForSheet.isEmpty {
                Text("No automations use this accessory.")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(relatedAutomationsForSheet.enumerated()), id: \.element.id) { index, automation in
                        Button {
                            relatedAutomationsSearchText = automation.name
                            showingRelatedAutomationsList = true
                        } label: {
                            HStack {
                                Text(automation.name)
                                    .font(.system(size: 17))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 18)
                            .padding(.vertical, 14)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if index < relatedAutomationsForSheet.count - 1 {
                            Rectangle()
                                .fill(Color(.separator))
                                .frame(height: 1)
                                .padding(.leading, 18)
                        }
                    }
                }
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            }
        }
    }

    /// This accessory's own on/off (or playback) state, plus any sibling
    /// device readings (battery, illuminance) — same card/row treatment
    /// as `sensorSettingsSheet`'s Status card.
    private func accessoryStatusCard(for accessory: SmartAccessory, state: LightUIState) -> some View {
        let auxiliary = model.auxiliaryReadings(forDeviceOf: accessory.id)

        return VStack(alignment: .leading, spacing: 12) {
            Text("Status")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.secondary)

            VStack(spacing: 0) {
                HStack {
                    Text(accessoryStatusLabel(for: accessory.kind))
                        .font(.system(size: 17))
                        .foregroundStyle(.primary)
                    Spacer()
                    Text(accessorySubtitle(state, kind: accessory.kind))
                        .font(.system(size: 17))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)

                ForEach(auxiliary, id: \.label) { extra in
                    Rectangle()
                        .fill(Color(.separator))
                        .frame(height: 1)
                        .padding(.leading, 18)

                    HStack {
                        Text(extra.label)
                            .font(.system(size: 17))
                            .foregroundStyle(.primary)
                        Spacer()
                        Text(extra.value)
                            .font(.system(size: 17))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                }
            }
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
    }

    /// Media-player-only source picker — real, HA-backed (`source`/
    /// `source_list`), the same `selectMediaSource` call the tile's own
    /// playback-bar menu uses, just styled as a settings row here instead
    /// of an icon button.
    private func accessorySourceRow(for accessory: SmartAccessory, state: LightUIState) -> some View {
        Menu {
            ForEach(state.mediaSources, id: \.self) { source in
                Button {
                    Task {
                        await model.selectMediaSource(source, for: accessory)
                    }
                } label: {
                    if source == state.mediaSource {
                        Label(source, systemImage: "checkmark")
                    } else {
                        Text(source)
                    }
                }
            }
        } label: {
            HStack {
                Text("Source")
                    .font(.system(size: 17))
                    .foregroundStyle(.primary)
                Spacer()
                Text(state.mediaSource ?? "None")
                    .font(.system(size: 17))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
    }

    private func applyColor(
        _ color: Color,
        presetID: String?,
        brightness: Double? = nil,
        to accessory: SmartAccessory
    ) {
        let state = model.state(for: accessory)
        let requestedBrightness = brightness
            ?? (draftBrightness > 0.005
                ? draftBrightness
                : max(Double(state.brightnessPercent ?? 100) / 100, 0.35))
        let wasOn = draftBrightness > 0.005
        impact(.light)

        withAnimation(.spring(duration: 0.32, bounce: 0.08)) {
            draftColor = color
            selectedColorPreset = presetID
            draftBrightness = requestedBrightness
        }
        if wasOn != (requestedBrightness > 0.005) {
            animateDetailBulb(isOn: requestedBrightness > 0.005)
        }

        Task {
            await model.setColor(
                color,
                brightness: requestedBrightness,
                for: accessory
            )
        }
    }

    private func applyTemperature(
        _ kelvin: Int,
        presetID: String?,
        brightness: Double? = nil,
        to accessory: SmartAccessory
    ) {
        let state = model.state(for: accessory)
        let clampedKelvin = min(
            max(kelvin, state.minColorTemperatureKelvin),
            state.maxColorTemperatureKelvin
        )
        let requestedBrightness = brightness
            ?? (draftBrightness > 0.005
                ? draftBrightness
                : max(Double(state.brightnessPercent ?? 100) / 100, 0.35))
        let wasOn = draftBrightness > 0.005
        impact(.light)

        withAnimation(.spring(duration: 0.32, bounce: 0.08)) {
            draftTemperatureKelvin = Double(clampedKelvin)
            draftColor = temperatureColor(kelvin: clampedKelvin)
            colorEditorUsesTemperature = true
            selectedColorPreset = presetID
            draftBrightness = requestedBrightness
        }
        if wasOn != (requestedBrightness > 0.005) {
            animateDetailBulb(isOn: requestedBrightness > 0.005)
        }

        Task {
            await model.setColorTemperature(
                clampedKelvin,
                brightness: requestedBrightness,
                for: accessory
            )
        }
    }

    private func temperatureColor(kelvin: Int) -> Color {
        CasaGlowTemperatureScale.color(kelvin: Double(kelvin))
    }

    private func toggleDetailPower(
        _ accessory: SmartAccessory,
        state: LightUIState,
        isOn: Bool
    ) {
        // Security's pill is `alarmModePill`, not `morphingSurface` (see
        // `morphOverlay`), so this is never actually wired to a tap there —
        // kept as a guard anyway since `ContinuousAccessoryBulb`'s
        // `onToggle` still points here for every non-security kind and
        // nothing should reach this for security by another path either.
        guard accessory.kind != .security else { return }
        if accessory.kind == .mediaPlayer {
            animateAndToggle(accessory)
            return
        }
        animateAndToggle(accessory)
        let nextBrightness = isOn
            ? 0
            : max(Double(state.brightnessPercent ?? 100) / 100, 0.35)
        withAnimation(.spring(duration: 0.28, bounce: 0.18)) {
            draftBrightness = nextBrightness
        }
        animateDetailBulb(isOn: nextBrightness > 0.005)
    }

    private func detailBackdrop(color: Color) -> some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.018, green: 0.035, blue: 0.065),
                    Color(red: 0.025, green: 0.050, blue: 0.085),
                    Color.black
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            RadialGradient(
                colors: [color.opacity(0.22), Color.clear],
                center: .bottom,
                startRadius: 0,
                endRadius: 380
            )
        }
        .ignoresSafeArea()
    }

    private func seedBulbIllumination(
        for accessory: SmartAccessory,
        isOn: Bool,
        force: Bool = false
    ) {
        guard force || bulbIllumination[accessory.id] == nil else { return }

        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            bulbIllumination[accessory.id] = isOn ? 1 : 0
            bulbGlow[accessory.id] = 0
        }
    }

    private func animateBulbIllumination(
        for accessory: SmartAccessory,
        isOn: Bool
    ) {
        let nextGeneration = bulbTransitionGeneration[accessory.id, default: 0] + 1
        bulbTransitionGeneration[accessory.id] = nextGeneration

        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            bulbIllumination[accessory.id] = isOn ? 0.58 : 1
            bulbGlow[accessory.id] = 0
        }

        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(200))
            guard bulbTransitionGeneration[accessory.id] == nextGeneration,
                  model.state(for: accessory).state == (isOn ? "on" : "off") else {
                return
            }

            withAnimation(isOn ? .easeInOut(duration: 0.27) : .easeOut(duration: 0.49)) {
                bulbIllumination[accessory.id] = isOn ? 1 : 0
            }

            guard isOn else { return }
            try? await Task.sleep(for: .milliseconds(50))
            guard bulbTransitionGeneration[accessory.id] == nextGeneration,
                  model.state(for: accessory).state == "on" else {
                return
            }

            withAnimation(.easeOut(duration: 0.30)) {
                bulbGlow[accessory.id] = 1
            }

            try? await Task.sleep(for: .milliseconds(300))
            guard bulbTransitionGeneration[accessory.id] == nextGeneration,
                  model.state(for: accessory).state == "on" else {
                return
            }

            withAnimation(.easeInOut(duration: 0.58)) {
                bulbGlow[accessory.id] = 0
            }
        }
    }

    private func animateDetailBulb(isOn: Bool) {
        detailBulbTransitionGeneration += 1
        let generation = detailBulbTransitionGeneration

        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            detailBulbIllumination = isOn ? 0.58 : 1
            detailBulbGlow = 0
        }

        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(200))
            guard detailBulbTransitionGeneration == generation,
                  (draftBrightness > 0.005) == isOn else {
                return
            }

            withAnimation(isOn ? .easeInOut(duration: 0.27) : .easeOut(duration: 0.45)) {
                detailBulbIllumination = isOn ? 1 : 0
            }

            guard isOn else { return }
            try? await Task.sleep(for: .milliseconds(50))
            guard detailBulbTransitionGeneration == generation,
                  draftBrightness > 0.005 else {
                return
            }

            withAnimation(.easeOut(duration: 0.30)) {
                detailBulbGlow = 1
            }

            try? await Task.sleep(for: .milliseconds(300))
            guard detailBulbTransitionGeneration == generation,
                  draftBrightness > 0.005 else {
                return
            }

            withAnimation(.easeInOut(duration: 0.58)) {
                detailBulbGlow = 0
            }
        }
    }

    private func animateAndToggle(_ accessory: SmartAccessory) {
        // Single choke point for the generic on/off toggle — a security
        // accessory has no `alarm_control_panel.turn_on/off` service to
        // call, so this guards it here too, not just by disabling
        // `tileBulb`'s button, since VoiceOver's "Toggle" accessibility
        // action reaches this directly.
        guard accessory.kind != .security,
              !accessoryIsUnavailable(model.state(for: accessory)) else {
            return
        }
        CasaGlowHaptics.shared.impact(.rigid)
        Task {
            await model.toggle(accessory)
        }
    }

    /// Whether `target` needs a code from this accessory's own reported HA
    /// capabilities — arm and disarm are governed independently (see
    /// `LightUIState.alarmRequiresCodeToArm`/`ToDisarm`), matching a setup
    /// like Alarmo where arming is code-free but disarming never is.
    private func alarmActionRequiresCode(_ state: LightUIState, target: String) -> Bool {
        target == "disarmed" ? state.alarmRequiresCodeToDisarm : state.alarmRequiresCodeToArm
    }

    /// Entry point for the security detail's Home/Away/Night/Off buttons.
    /// Arms/disarms immediately when no code is needed, otherwise opens
    /// `alarmKeypadSheet` and waits — `submitAlarmKeypad()` is what
    /// actually calls `model.setAlarmState` once a code's been entered.
    private func requestAlarmState(_ accessory: SmartAccessory, target: String) {
        let state = model.state(for: accessory)
        guard target != state.alarmMode else { return }
        impact(.soft)
        if alarmActionRequiresCode(state, target: target) {
            alarmKeypadCode = ""
            alarmKeypadError = false
            withAnimation(CasaGlowMotion.detailEnter) {
                pendingAlarmAction = PendingAlarmAction(accessory: accessory, target: target)
            }
        } else {
            alarmPendingTargets[accessory.id] = target
            Task {
                await model.setAlarmState(accessory, target: target)
            }
        }
    }

    private func submitAlarmKeypad() {
        guard let pending = pendingAlarmAction, !alarmKeypadCode.isEmpty else { return }
        let code = alarmKeypadCode
        alarmPendingTargets[pending.accessory.id] = pending.target
        Task {
            let succeeded = await model.setAlarmState(pending.accessory, target: pending.target, code: code)
            // The sheet may already be gone (cancelled, or superseded by a
            // fresh request) by the time this resolves — don't act on a
            // stale response.
            guard pendingAlarmAction?.id == pending.id else { return }
            if succeeded {
                withAnimation(CasaGlowMotion.detailExit) {
                    pendingAlarmAction = nil
                }
            } else {
                alarmKeypadError = true
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                // Shake the dots WHILE they're still visible — clearing
                // the code first (as an earlier version did) emptied the
                // dot row before the shake had anything left to animate.
                await shakeAlarmKeypadDots()
                guard pendingAlarmAction?.id == pending.id else { return }
                alarmKeypadCode = ""
            }
        }
    }

    /// A handful of quick, alternating-direction offset steps rather than
    /// a `GeometryEffect`'s `animatableData` sine wave — plain, explicit
    /// per-step animations are far easier to confirm are actually
    /// rendering each step than trusting SwiftUI to interpolate smoothly
    /// through a custom `Animatable` value.
    private func shakeAlarmKeypadDots() async {
        let steps: [CGFloat] = [-12, 12, -9, 9, -5, 5, 0]
        for step in steps {
            withAnimation(.easeInOut(duration: 0.06)) {
                alarmKeypadShakeOffset = step
            }
            try? await Task.sleep(for: .milliseconds(60))
        }
    }

    private func cancelAlarmKeypad() {
        impact(.soft)
        withAnimation(CasaGlowMotion.detailExit) {
            pendingAlarmAction = nil
        }
    }

    private func rubberBand(
        _ distance: CGFloat,
        limit: CGFloat
    ) -> CGFloat {
        guard distance != 0 else { return 0 }
        let amount = abs(distance)
        let compressed = limit * (1 - 1 / (amount / limit + 1))
        return distance < 0 ? -compressed : compressed
    }

    private func ramp(
        _ value: CGFloat,
        from lower: CGFloat,
        to upper: CGFloat
    ) -> Double {
        guard upper > lower else { return value >= upper ? 1 : 0 }
        return Double(min(max((value - lower) / (upper - lower), 0), 1))
    }

    private func interpolate(
        from start: CGFloat,
        to end: CGFloat,
        progress: CGFloat
    ) -> CGFloat {
        lerp(from: start, to: end, progress: progress)
    }

    private func impact(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        CasaGlowHaptics.shared.impact(style)
    }
}

private extension CGRect {
    func interpolated(to other: CGRect, progress: CGFloat) -> CGRect {
        CGRect(
            x: lerp(from: minX, to: other.minX, progress: progress),
            y: lerp(from: minY, to: other.minY, progress: progress),
            width: lerp(from: width, to: other.width, progress: progress),
            height: lerp(from: height, to: other.height, progress: progress)
        )
    }
}

#Preview {
    CasaGlowDashboardView()
}
