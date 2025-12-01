import SwiftUI

struct LightUIState: Equatable {
    var state: String? = nil
    var name: String? = nil
    var brightnessPercent: Int? = nil

    // Capability flag
    var supportsBrightness: Bool = true

    var color: Color = Color(red: 1.0, green: 0.78, blue: 0.0)

    var colorTemperatureMired: Int? = nil
    var minMired: Int = 153
    var maxMired: Int = 500
    var tempFraction: Double = 0.5
}
