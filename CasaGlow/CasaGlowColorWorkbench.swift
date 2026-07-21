import SwiftUI
import UIKit

struct CasaGlowColorEditorCapabilities {
    let supportsFullColor: Bool
    let supportsColorTemperature: Bool
    let minimumKelvin: Int
    let maximumKelvin: Int
}

struct CasaGlowColorWorkbench: View {
    @Binding var color: Color
    @Binding var brightness: Double
    @Binding var colorTemperatureKelvin: Double
    @Binding var usesColorTemperature: Bool
    let capabilities: CasaGlowColorEditorCapabilities
    var onBrightnessChange: (Double) -> Void = { _ in }
    var onTemperatureChange: (Int) -> Void = { _ in }

    @State private var mode = EditorMode.spectrum
    @State private var isDraggingSpectrum = false
    @State private var isDraggingWarmth = false

    private enum EditorMode: String, CaseIterable, Identifiable {
        case spectrum = "Spectrum"
        case warmth = "Warmth"
        case palettes = "Presets"

        var id: Self { self }
    }

    private struct Swatch: Identifiable {
        let id: String
        let name: String
        let color: Color
    }

    private struct TemperatureSwatch: Identifiable {
        let id: Int
        let name: String
        let kelvin: Int
        let color: Color
    }

    private struct RGB {
        let red: Double
        let green: Double
        let blue: Double

        static let white = RGB(red: 1, green: 1, blue: 1)

        var color: Color {
            Color(red: red, green: green, blue: blue)
        }

        func mixed(with other: RGB, amount: Double) -> RGB {
            let fraction = amount.clamped(to: 0...1)
            return RGB(
                red: red + (other.red - red) * fraction,
                green: green + (other.green - green) * fraction,
                blue: blue + (other.blue - blue) * fraction
            )
        }

        func distance(to other: RGB) -> Double {
            let redDifference = red - other.red
            let greenDifference = green - other.green
            let blueDifference = blue - other.blue
            return sqrt(
                redDifference * redDifference
                    + greenDifference * greenDifference
                    + blueDifference * blueDifference
            )
        }
    }

    private let swatches = [
        Swatch(
            id: "candlelight",
            name: "Candlelight",
            color: Color(red: 1.00, green: 0.57, blue: 0.24)
        ),
        Swatch(
            id: "apricot",
            name: "Apricot",
            color: Color(red: 1.00, green: 0.73, blue: 0.45)
        ),
        Swatch(
            id: "linen",
            name: "Linen",
            color: Color(red: 1.00, green: 0.88, blue: 0.72)
        ),
        Swatch(
            id: "blush",
            name: "Blush",
            color: Color(red: 1.00, green: 0.51, blue: 0.59)
        ),
        Swatch(
            id: "coral",
            name: "Coral",
            color: Color(red: 1.00, green: 0.31, blue: 0.28)
        ),
        Swatch(
            id: "orchid",
            name: "Orchid",
            color: Color(red: 0.82, green: 0.34, blue: 0.96)
        ),
        Swatch(
            id: "twilight",
            name: "Twilight",
            color: Color(red: 0.42, green: 0.34, blue: 1.00)
        ),
        Swatch(
            id: "sky",
            name: "Sky",
            color: Color(red: 0.28, green: 0.68, blue: 1.00)
        ),
        Swatch(
            id: "lagoon",
            name: "Lagoon",
            color: Color(red: 0.13, green: 0.82, blue: 0.86)
        ),
        Swatch(
            id: "mint",
            name: "Mint",
            color: Color(red: 0.35, green: 0.91, blue: 0.65)
        ),
        Swatch(
            id: "meadow",
            name: "Meadow",
            color: Color(red: 0.43, green: 0.82, blue: 0.36)
        ),
        Swatch(
            id: "daylight",
            name: "Daylight",
            color: Color(red: 0.84, green: 0.90, blue: 1.00)
        )
    ]

    private let paletteColumns = Array(
        repeating: GridItem(.flexible(), spacing: 10),
        count: 4
    )

    var body: some View {
        ZStack {
            background

            ScrollView {
                VStack(spacing: 18) {
                    header
                    modePicker
                    editorCard
                    brightnessCard
                }
                .padding(.horizontal, 20)
                .padding(.top, 18)
                .padding(.bottom, 36)
            }
            .scrollIndicators(.hidden)
        }
        .onAppear {
            brightness = brightness.clamped(to: 0...1)
            colorTemperatureKelvin = colorTemperatureKelvin.clamped(
                to: minimumKelvin...maximumKelvin
            )
            if !capabilities.supportsFullColor {
                mode = .warmth
                usesColorTemperature = true
                color = temperatureColor(kelvin: colorTemperatureKelvin)
            }
        }
        .onChange(of: mode) { _, newMode in
            usesColorTemperature = newMode == .warmth
            if newMode == .warmth {
                color = temperatureColor(kelvin: colorTemperatureKelvin)
            }
        }
    }

    private var background: some View {
        LinearGradient(
            colors: [
                Color(red: 0.105, green: 0.105, blue: 0.115),
                Color(red: 0.125, green: 0.125, blue: 0.135)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        .ignoresSafeArea()
    }

    private var header: some View {
        Text("Color Studio")
            .font(.system(size: 30, weight: .bold))
            .foregroundStyle(.white)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var modePicker: some View {
        Picker("Color editing mode", selection: $mode) {
            ForEach(availableModes) { editorMode in
                Text(modeLabel(editorMode))
                    .font(.system(size: 12, weight: .semibold))
                    .tag(editorMode)
            }
        }
        .pickerStyle(.segmented)
        .tint(.white.opacity(0.20))
    }

    private var availableModes: [EditorMode] {
        var modes: [EditorMode] = []
        if capabilities.supportsFullColor {
            modes.append(.spectrum)
        }
        if capabilities.supportsColorTemperature {
            modes.append(.warmth)
        }
        modes.append(.palettes)
        return modes
    }

    private func modeLabel(_ mode: EditorMode) -> String {
        return mode.rawValue
    }

    private var editorCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            Group {
                switch mode {
                case .spectrum:
                    spectrumField
                case .warmth:
                    warmthField
                case .palettes:
                    paletteGrid
                }
            }
            // Mode changes intentionally replace the editor immediately. The segmented
            // control already communicates the selection, so animating the large field
            // makes the interface feel as though it is catching up with the tap.
            .animation(nil, value: mode)
        }
        .padding(16)
        .background(
            Color.white.opacity(0.055),
            in: RoundedRectangle(cornerRadius: 28, style: .continuous)
        )
        .shadow(color: .black.opacity(0.10), radius: 14, y: 7)
    }

    private var spectrumField: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let components = hsbComponents(of: color)
            let marker = CGPoint(
                x: CGFloat(components.hue) * size.width,
                y: CGFloat(
                    spectrumVerticalPosition(for: components.saturation)
                ) * size.height
            )
            let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)

            ZStack {
                MeshGradient(
                    width: 7,
                    height: 2,
                    points: [
                        SIMD2(0.0, 0.0), SIMD2(0.166, 0.0), SIMD2(0.333, 0.0),
                        SIMD2(0.5, 0.0), SIMD2(0.666, 0.0), SIMD2(0.833, 0.0),
                        SIMD2(1.0, 0.0),
                        SIMD2(0.0, 1.0), SIMD2(0.166, 1.0), SIMD2(0.333, 1.0),
                        SIMD2(0.5, 1.0), SIMD2(0.666, 1.0), SIMD2(0.833, 1.0),
                        SIMD2(1.0, 1.0)
                    ],
                    colors: [
                        Color(hue: 0.00, saturation: 0.10, brightness: 1),
                        Color(hue: 0.16, saturation: 0.10, brightness: 1),
                        Color(hue: 0.33, saturation: 0.10, brightness: 1),
                        Color(hue: 0.50, saturation: 0.10, brightness: 1),
                        Color(hue: 0.66, saturation: 0.10, brightness: 1),
                        Color(hue: 0.83, saturation: 0.10, brightness: 1),
                        Color(hue: 1.00, saturation: 0.10, brightness: 1),
                        Color(hue: 0.00, saturation: 1.00, brightness: 1),
                        Color(hue: 0.16, saturation: 1.00, brightness: 1),
                        Color(hue: 0.33, saturation: 1.00, brightness: 1),
                        Color(hue: 0.50, saturation: 1.00, brightness: 1),
                        Color(hue: 0.66, saturation: 1.00, brightness: 1),
                        Color(hue: 0.83, saturation: 1.00, brightness: 1),
                        Color(hue: 1.00, saturation: 1.00, brightness: 1)
                    ]
                )
                .clipShape(shape)

                shape
                    .fill(Color.white.opacity(0.03))
                selectionMarker(color: color, isDragging: isDraggingSpectrum)
                    .position(
                        x: marker.x.clamped(to: 17...(max(size.width - 17, 17))),
                        y: marker.y.clamped(to: 17...(max(size.height - 17, 17)))
                    )
            }
            .contentShape(shape)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        isDraggingSpectrum = true
                        updateSpectrumColor(at: value.location, in: size)
                    }
                    .onEnded { value in
                        updateSpectrumColor(at: value.location, in: size)
                        withAnimation(.spring(duration: 0.22, bounce: 0.10)) {
                            isDraggingSpectrum = false
                        }
                    }
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Spectrum color field")
            .accessibilityValue(
                "Hue \(Int((components.hue * 360).rounded())) degrees, "
                    + "\(Int((components.saturation * 100).rounded())) percent intensity"
            )
            .accessibilityAdjustableAction { direction in
                adjustSpectrum(direction)
            }
            .accessibilityAction(named: "More vivid") {
                setSpectrumSaturation(components.saturation + 0.10)
            }
            .accessibilityAction(named: "Softer") {
                setSpectrumSaturation(components.saturation - 0.10)
            }
        }
        .frame(height: 246)
    }

    private var warmthField: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
            let marker = CGPoint(
                x: CGFloat(temperatureFraction) * size.width,
                y: size.height / 2
            )

            ZStack {
                shape.fill(
                    LinearGradient(
                        colors: temperatureGradientColors,
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )

                shape
                    .fill(
                        LinearGradient(
                            colors: [.white.opacity(0.15), .clear],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                selectionMarker(color: color, isDragging: isDraggingWarmth)
                    .position(
                        x: marker.x.clamped(to: 17...(max(size.width - 17, 17))),
                        y: marker.y.clamped(to: 17...(max(size.height - 17, 17)))
                    )
            }
            .contentShape(shape)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        isDraggingWarmth = true
                        updateTemperature(at: value.location.x, in: size.width)
                    }
                    .onEnded { value in
                        updateTemperature(at: value.location.x, in: size.width)
                        withAnimation(.spring(duration: 0.22, bounce: 0.10)) {
                            isDraggingWarmth = false
                        }
                    }
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Warmth field")
            .accessibilityValue("\(warmthDescription), \(Int(colorTemperatureKelvin)) kelvin")
            .accessibilityAdjustableAction { direction in
                adjustTemperature(direction)
            }
        }
        .frame(height: 246)
    }

    @ViewBuilder
    private var paletteGrid: some View {
        if capabilities.supportsFullColor {
            LazyVGrid(columns: paletteColumns, spacing: 14) {
                ForEach(swatches) { swatch in
                    swatchButton(swatch)
                }
            }
            .frame(minHeight: 246, alignment: .top)
        } else {
            LazyVGrid(columns: paletteColumns, spacing: 14) {
                ForEach(temperatureSwatches) { swatch in
                    temperatureSwatchButton(swatch)
                }
            }
            .frame(minHeight: 246, alignment: .top)
        }
    }

    private func temperatureSwatchButton(_ swatch: TemperatureSwatch) -> some View {
        let isSelected = abs(colorTemperatureKelvin - Double(swatch.kelvin)) < 75

        return Button {
            setTemperature(Double(swatch.kelvin))
        } label: {
            VStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 17, style: .continuous)
                    .fill(swatch.color)
                    .overlay {
                        RoundedRectangle(cornerRadius: 17, style: .continuous)
                            .strokeBorder(
                                .white.opacity(isSelected ? 0.96 : 0.20),
                                lineWidth: isSelected ? 3 : 1
                            )
                    }
                    .frame(height: 52)

                Text(swatch.name)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.white.opacity(isSelected ? 0.92 : 0.58))
                    .lineLimit(1)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(swatch.name), \(swatch.kelvin) kelvin")
    }

    private func swatchButton(_ swatch: Swatch) -> some View {
        let isSelected = rgbComponents(of: color).distance(
            to: rgbComponents(of: swatch.color)
        ) < 0.055

        return Button {
            withAnimation(.spring(duration: 0.26, bounce: 0.10)) {
                color = swatch.color
            }
        } label: {
            VStack(spacing: 6) {
                ZStack {
                    RoundedRectangle(cornerRadius: 17, style: .continuous)
                        .fill(swatch.color)
                        .overlay {
                            RoundedRectangle(cornerRadius: 17, style: .continuous)
                                .fill(
                                    LinearGradient(
                                        colors: [.white.opacity(0.28), .clear],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    )
                                )
                        }
                        .overlay {
                            RoundedRectangle(cornerRadius: 17, style: .continuous)
                                .strokeBorder(
                                    .white.opacity(isSelected ? 0.96 : 0.20),
                                    lineWidth: isSelected ? 3 : 1
                                )
                        }
                        .shadow(
                            color: swatch.color.opacity(isSelected ? 0.40 : 0.16),
                            radius: isSelected ? 10 : 5,
                            y: 3
                        )

                    if isSelected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 13, weight: .black))
                            .foregroundStyle(contrastingForeground(for: swatch.color))
                    }
                }
                .frame(height: 52)

                Text(swatch.name)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.white.opacity(isSelected ? 0.92 : 0.58))
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(swatch.name)
        .accessibilityValue(isSelected ? "Selected" : "")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var brightnessCard: some View {
        VStack(spacing: 16) {
            HStack(alignment: .center, spacing: 14) {
                brightnessPreview

                VStack(alignment: .leading, spacing: 0) {
                    Text("Brightness")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(.white)
                }

                Spacer()

                Text(brightnessPercentage == 0 ? "Off" : "\(brightnessPercentage)%")
                    .font(.system(size: 24, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
            }

            brightnessControl
        }
        .padding(18)
        .background(
            Color.white.opacity(0.055),
            in: RoundedRectangle(cornerRadius: 28, style: .continuous)
        )
        .shadow(color: .black.opacity(0.10), radius: 14, y: 7)
    }

    private var brightnessControl: some View {
        HStack(spacing: 12) {
            Image(systemName: "sun.min.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white.opacity(0.46))
                .frame(width: 16)

            Slider(
                value: Binding(
                    get: { brightness.clamped(to: 0...1) },
                    set: { newBrightness in
                        brightness = newBrightness
                        onBrightnessChange(newBrightness)
                    }
                ),
                in: 0...1
            )
            .tint(color)

            Image(systemName: "sun.max.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white.opacity(0.76))
                .frame(width: 18)
        }
        .accessibilityLabel("Brightness")
        .accessibilityValue("\(brightnessPercentage) percent")
    }

    private var brightnessPreview: some View {
        let level = brightness.clamped(to: 0...1)

        return ZStack {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(color.opacity(0.14 + level * 0.78))

            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [.white.opacity(0.18), .clear],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )

            Image(systemName: "lightbulb.fill")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(brightnessAdjustedBulbColor.opacity(0.94))
        }
        .frame(width: 58, height: 58)
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(.white.opacity(0.14), lineWidth: 1)
        }
        .shadow(
            color: color.opacity(0.08 + level * 0.22),
            radius: 8 + level * 5,
            y: 4
        )
        .accessibilityHidden(true)
    }

    private var brightnessPercentage: Int {
        Int((brightness.clamped(to: 0...1) * 100).rounded())
    }

    private var brightnessAdjustedBulbColor: Color {
        rgbComponents(of: color)
            .mixed(with: .white, amount: brightness.clamped(to: 0...1))
            .color
    }

    private var warmthDescription: String {
        switch temperatureFraction {
        case ..<0.20: "Warmest white"
        case ..<0.42: "Warm white"
        case ..<0.62: "Balanced white"
        case ..<0.82: "Daylight white"
        default: "Coolest white"
        }
    }

    private var colorDescription: String {
        let components = hsbComponents(of: color)
        return "\(components.hue)-\(components.saturation)-\(components.brightness)"
    }

    private var minimumKelvin: Double {
        Double(min(capabilities.minimumKelvin, capabilities.maximumKelvin))
    }

    private var maximumKelvin: Double {
        Double(max(capabilities.minimumKelvin, capabilities.maximumKelvin))
    }

    private var temperatureFraction: Double {
        let span = max(maximumKelvin - minimumKelvin, 1)
        return ((colorTemperatureKelvin - minimumKelvin) / span).clamped(to: 0...1)
    }

    private var temperatureGradientColors: [Color] {
        (0...12).map { step in
            temperatureColor(
                kelvin: minimumKelvin
                    + (maximumKelvin - minimumKelvin) * Double(step) / 12
            )
        }
    }

    private var temperatureSwatches: [TemperatureSwatch] {
        CasaGlowTemperatureScale.presets(
            minimumKelvin: Int(minimumKelvin.rounded()),
            maximumKelvin: Int(maximumKelvin.rounded())
        ).map { preset in
            return TemperatureSwatch(
                id: preset.id,
                name: preset.name,
                kelvin: preset.kelvin,
                color: preset.color
            )
        }
    }

    private func selectionMarker(color: Color, isDragging: Bool) -> some View {
        ZStack {
            Circle()
                .fill(.black.opacity(0.22))
                .frame(width: 38, height: 38)
                .blur(radius: 3)
                .offset(y: 2)

            Circle()
                .fill(color)
                .frame(width: 28, height: 28)
                .overlay {
                    Circle()
                        .strokeBorder(.white.opacity(0.72), lineWidth: 2)
                }
        }
        .frame(width: 40, height: 40)
        .scaleEffect(isDragging ? 1.16 : 1)
        .shadow(color: .black.opacity(0.32), radius: 7, y: 3)
        .animation(.spring(duration: 0.20, bounce: 0.12), value: isDragging)
    }

    private func updateSpectrumColor(at point: CGPoint, in size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        let hue = Double(point.x / size.width).clamped(to: 0...1)
        let verticalPosition = Double(point.y / size.height).clamped(to: 0...1)
        let saturation = spectrumSaturation(at: verticalPosition)
        color = Color(hue: hue, saturation: saturation, brightness: 1)
    }

    private func spectrumSaturation(at verticalPosition: Double) -> Double {
        pow(verticalPosition.clamped(to: 0...1), 0.55)
    }

    private func spectrumVerticalPosition(for saturation: Double) -> Double {
        pow(saturation.clamped(to: 0...1), 1 / 0.55)
    }

    private func adjustSpectrum(_ direction: AccessibilityAdjustmentDirection) {
        let components = hsbComponents(of: color)
        let delta = direction == .increment ? 0.025 : -0.025
        var hue = components.hue + delta
        if hue > 1 { hue -= 1 }
        if hue < 0 { hue += 1 }
        color = Color(
            hue: hue,
            saturation: components.saturation,
            brightness: 1
        )
    }

    private func setSpectrumSaturation(_ saturation: Double) {
        let components = hsbComponents(of: color)
        color = Color(
            hue: components.hue,
            saturation: saturation.clamped(to: 0...1),
            brightness: 1
        )
    }

    private func updateTemperature(at horizontalPosition: CGFloat, in width: CGFloat) {
        guard width > 0 else { return }
        let fraction = Double(horizontalPosition / width).clamped(to: 0...1)
        setTemperature(minimumKelvin + (maximumKelvin - minimumKelvin) * fraction)
    }

    private func adjustTemperature(_ direction: AccessibilityAdjustmentDirection) {
        let step = max((maximumKelvin - minimumKelvin) / 20, 50)
        setTemperature(
            colorTemperatureKelvin + (direction == .increment ? step : -step)
        )
    }

    private func setTemperature(_ kelvin: Double) {
        let clamped = kelvin.clamped(to: minimumKelvin...maximumKelvin)
        colorTemperatureKelvin = clamped
        usesColorTemperature = true
        color = temperatureColor(kelvin: clamped)
        onTemperatureChange(Int(clamped.rounded()))
    }

    private func temperatureColor(kelvin: Double) -> Color {
        CasaGlowTemperatureScale.color(kelvin: kelvin)
    }

    private func hsbComponents(
        of sourceColor: Color
    ) -> (hue: Double, saturation: Double, brightness: Double) {
        let uiColor = UIColor(sourceColor)
        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        var alpha: CGFloat = 0

        guard uiColor.getHue(
            &hue,
            saturation: &saturation,
            brightness: &brightness,
            alpha: &alpha
        ) else {
            return (0, 0, 1)
        }

        return (Double(hue), Double(saturation), Double(brightness))
    }

    private func rgbComponents(of sourceColor: Color) -> RGB {
        let uiColor = UIColor(sourceColor)
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0

        guard uiColor.getRed(
            &red,
            green: &green,
            blue: &blue,
            alpha: &alpha
        ) else {
            return .white
        }

        return RGB(
            red: Double(red),
            green: Double(green),
            blue: Double(blue)
        )
    }

    private func contrastingForeground(for sourceColor: Color) -> Color {
        sourceColor.casaGlowRelativeLuminance > 0.58
            ? .black.opacity(0.72)
            : .white
    }
}

private extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
