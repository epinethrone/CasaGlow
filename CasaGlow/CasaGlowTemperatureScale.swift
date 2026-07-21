import SwiftUI

enum CasaGlowTemperatureScale {
    struct Preset: Identifiable {
        let id: Int
        let name: String
        let kelvin: Int
        let color: Color
    }

    private static let names = [
        "Warmest",
        "Candlelight",
        "Soft White",
        "Balanced",
        "Daylight",
        "Crisp White",
        "Coolest"
    ]

    static func presets(
        minimumKelvin: Int,
        maximumKelvin: Int
    ) -> [Preset] {
        let minimum = min(minimumKelvin, maximumKelvin)
        let maximum = max(minimumKelvin, maximumKelvin)

        return names.indices.map { index in
            let fraction = Double(index) / Double(max(names.count - 1, 1))
            let kelvin = Int(
                (Double(minimum) + Double(maximum - minimum) * fraction).rounded()
            )
            return Preset(
                id: kelvin,
                name: names[index],
                kelvin: kelvin,
                color: color(kelvin: Double(kelvin))
            )
        }
    }

    nonisolated static func components(
        kelvin: Double
    ) -> (red: Double, green: Double, blue: Double) {
        let temperature = min(max(kelvin, 1_000), 40_000) / 100
        let red: Double
        let green: Double
        let blue: Double

        if temperature <= 66 {
            red = 255
            green = 99.4708025861 * log(temperature) - 161.1195681661
            blue = temperature <= 19
                ? 0
                : 138.5177312231 * log(temperature - 10) - 305.0447927307
        } else {
            red = 329.698727446 * pow(temperature - 60, -0.1332047592)
            green = 288.1221695283 * pow(temperature - 60, -0.0755148492)
            blue = 255
        }

        return (
            min(max(red, 0), 255) / 255,
            min(max(green, 0), 255) / 255,
            min(max(blue, 0), 255) / 255
        )
    }

    nonisolated static func color(kelvin: Double) -> Color {
        let components = components(kelvin: kelvin)
        return Color(
            red: components.red,
            green: components.green,
            blue: components.blue
        )
    }
}
