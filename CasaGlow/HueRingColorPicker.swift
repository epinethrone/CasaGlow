//
//  HueRingColorPicker.swift
//  CasaGlow
//
//  Created by Alex Morgan on 01/12/2025.
//

import SwiftUI

struct HueRingColorPicker: View {
    @Binding var color: Color

    var body: some View {
        GeometryReader { geo in
            let size: CGFloat = min(geo.size.width, geo.size.height)
            let radius: CGFloat = size / 2.0

            ZStack {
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
