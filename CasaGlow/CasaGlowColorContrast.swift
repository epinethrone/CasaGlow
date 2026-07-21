import Foundation
import SwiftUI
import UIKit

extension Color {
    /// WCAG relative luminance for the color resolved in CasaGlow's dark UI.
    /// Shared by color controls and brightness-surface contrast decisions.
    var casaGlowRelativeLuminance: Double {
        let resolved = UIColor(self).resolvedColor(
            with: UITraitCollection(userInterfaceStyle: .dark)
        )
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0

        guard resolved.getRed(
            &red,
            green: &green,
            blue: &blue,
            alpha: &alpha
        ) else {
            var white: CGFloat = 0
            guard resolved.getWhite(&white, alpha: &alpha) else { return 1 }
            return Self.casaGlowLinearComponent(Double(white))
        }

        return 0.2126 * Self.casaGlowLinearComponent(Double(red))
            + 0.7152 * Self.casaGlowLinearComponent(Double(green))
            + 0.0722 * Self.casaGlowLinearComponent(Double(blue))
    }

    private static func casaGlowLinearComponent(_ component: Double) -> Double {
        component <= 0.04045
            ? component / 12.92
            : pow((component + 0.055) / 1.055, 2.4)
    }
}
