import SwiftUI

struct TemperatureSlider: View {
    @Binding var fraction: Double

    var body: some View {
        GeometryReader { geo in
            let trackHeight: CGFloat = 28
            let thumbDiameter: CGFloat = 28
            let width = geo.size.width

            // Colors as before
            let coolWhite = Color(red: 0.88, green: 0.92, blue: 1.0)
            let warmAmber = Color(red: 1.0, green: 0.78, blue: 0.45)

            ZStack {
                // Track background — you might also experiment with a glass container
                RoundedRectangle(cornerRadius: trackHeight / 2)
                    .fill(
                        LinearGradient(
                            colors: [coolWhite, warmAmber],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(height: trackHeight)

                // Liquid Glass Thumb
                ZStack {
                    // 1. Base shadow for depth
                    Circle()
                        .fill(Color.white)
                        .shadow(color: Color.black.opacity(0.2), radius: 4, x: 0, y: 2)

                    // 2. Main gradient body (subtle convex shape)
                    Circle()
                        .fill(
                            LinearGradient(
                                gradient: Gradient(colors: [
                                    Color.white.opacity(0.9),
                                    Color.white.opacity(0.5)
                                ]),
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )

                    // 3. Inner rim/highlight (bottom-right)
                    Circle()
                        .strokeBorder(
                            LinearGradient(
                                gradient: Gradient(colors: [
                                    Color.white.opacity(0.1),
                                    Color.white.opacity(0.8)
                                ]),
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 1
                        )
                        .blendMode(.overlay)

                    // 4. Specular highlight (top-left "shine")
                    Circle()
                        .trim(from: 0.45, to: 0.55) // Small arc
                        .stroke(Color.white.opacity(0.9), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-45))
                        .padding(2)
                        .blur(radius: 0.5)
                }
                .frame(width: thumbDiameter, height: thumbDiameter)
                .offset(x: CGFloat(fraction) * (width - thumbDiameter) - (width / 2) + thumbDiameter / 2)
            }
            .frame(height: trackHeight)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let clampedX = min(max(0, value.location.x), width)
                        var computed = Double((clampedX - thumbDiameter / 2) / (width - thumbDiameter))
                        computed = min(max(0, computed), 1)
                        withAnimation(.spring(response: 0.20, dampingFraction: 0.85)) {
                            fraction = computed
                        }
                    }
            )
        }
    }
}
