import SwiftUI

struct JiggleModifier<StableOverlay: View>: ViewModifier {
    let isEnabled: Bool
    let amplitude: Double
    let stableOverlayAlignment: Alignment
    let stableOverlay: StableOverlay

    @State private var rotation: Double = 0

    init(
        isEnabled: Bool,
        amplitude: Double
    ) where StableOverlay == EmptyView {
        self.isEnabled = isEnabled
        self.amplitude = amplitude
        stableOverlayAlignment = .center
        stableOverlay = EmptyView()
    }

    init(
        isEnabled: Bool,
        amplitude: Double,
        stableOverlayAlignment: Alignment,
        @ViewBuilder stableOverlay: () -> StableOverlay
    ) {
        self.isEnabled = isEnabled
        self.amplitude = amplitude
        self.stableOverlayAlignment = stableOverlayAlignment
        self.stableOverlay = stableOverlay()
    }

    func body(content: Content) -> some View {
        content
            .overlay(alignment: stableOverlayAlignment) {
                stableOverlay
                    .rotationEffect(.degrees(-rotation), anchor: .center)
            }
            .rotationEffect(.degrees(rotation), anchor: .center)
            .onChange(of: isEnabled) { _, nowEnabled in
                if nowEnabled { beginWobble() } else { endWobble() }
            }
            .onAppear {
                if isEnabled { beginWobble() }
            }
    }

    private func beginWobble() {
        // Pick a phase only when wobbling actually starts. Assigning a random
        // value to @State from every disabled tile's initial onAppear forced a
        // needless second render of the entire first grid.
        let phaseOffset = Double.random(in: 0...0.24)
        rotation = -amplitude
        DispatchQueue.main.asyncAfter(deadline: .now() + phaseOffset) {
            guard isEnabled else { return }
            withAnimation(
                .linear(duration: 0.125).repeatForever(autoreverses: true)
            ) {
                rotation = amplitude
            }
        }
    }

    private func endWobble() {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
            rotation = 0
        }
    }
}
