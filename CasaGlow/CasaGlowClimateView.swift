import SwiftUI

/// A static "sensor dial" — a 270° ring with two fixed end-dots and a
/// centered glyph. Not a value-mapped gauge (SwiftUI's `Gauge` renders a
/// single moving marker plus a filled arc proportional to value; Apple's
/// actual icon here is decorative and identical regardless of the reading),
/// so this is a plain custom drawing rather than a `GaugeStyle`.
struct ClimateDial: View {
    let symbol: String
    /// 0...1 along the 270° arc — left end (135°) is 0, right end (45°,
    /// going clockwise) is 1. Drives the single marker dot's position,
    /// matching Apple Home's own gauge treatment where the dot marks the
    /// current/max reading rather than decorating both arc ends.
    var fraction: Double = 1
    var diameter: CGFloat = 36

    private let ringLineWidth: CGFloat = 3.3
    /// The solid white marker itself — sized as a proportion of `diameter`
    /// rather than a fixed constant, so it scales correctly if this dial is
    /// ever drawn at a size other than the default 36pt instead of looking
    /// mismatched.
    private var dotSize: CGFloat { diameter / 6 }
    /// The punched-through gap is bigger than the dot — the sliver of true
    /// background revealed in the ring between the gap's edge and the
    /// dot's edge is what reads as the marker's "border." No color is
    /// hardcoded for it; it's a real hole in the ring (see `.blendMode`
    /// below), so it always matches whatever's actually behind the dial.
    /// Also diameter-relative, keeping the same proportion to `dotSize`
    /// (a ~4pt halo at the default 36pt size) at any scale.
    private var gapSize: CGFloat { dotSize + diameter * (4.0 / 36.0) }
    /// The ring's own stroke is centered on this radius, geometrically
    /// straddling it by `ringLineWidth / 2` either side — insetting the
    /// circle's drawing area by that same amount (see `.padding` below)
    /// keeps the stroke's outer edge tangent to `diameter`, not past it.
    private var ringRadius: CGFloat { diameter / 2 - ringLineWidth / 2 }

    private var markerOffset: CGSize {
        let clamped = min(max(fraction, 0), 1)
        let degrees = 135 + 270 * clamped
        let radians: CGFloat = degrees * .pi / 180
        return CGSize(width: cos(radians) * ringRadius, height: sin(radians) * ringRadius)
    }

    var body: some View {
        ZStack {
            ZStack {
                Circle()
                    .trim(from: 0, to: 0.75)
                    .stroke(Color.white.opacity(0.9), style: StrokeStyle(lineWidth: ringLineWidth, lineCap: .round))
                    .rotationEffect(.degrees(135))

                // Punches a genuinely transparent gap through the ring at
                // the marker's position — `.destinationOut` erases
                // whatever this circle overlaps *within this
                // `compositingGroup`*, revealing the real background
                // behind the dial rather than painting a solid fill color
                // over it.
                Circle()
                    .frame(width: gapSize, height: gapSize)
                    .offset(markerOffset)
                    .blendMode(.destinationOut)
            }
            .compositingGroup()
            .padding(ringLineWidth / 2)

            // The dot itself sits in its own layer, drawn AFTER (so on top
            // of) the punched ring above — solid white, untouched by that
            // layer's blend mode. Shares `markerOffset` with the gap it
            // sits inside of, so the two can't drift apart.
            Circle()
                .fill(Color.white)
                .frame(width: dotSize, height: dotSize)
                .offset(markerOffset)

            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.white)
        }
        .frame(width: diameter, height: diameter)
        // The gap sits on the ring's own radius but is drawn bigger than
        // the ring is thick, so it pokes slightly past the nominal
        // `diameter` frame on its outward side. A horizontal `ScrollView`
        // sizes itself to this view's bare frame, so that overflow needs
        // to be reserved as real padding — otherwise the scroll row clips
        // the gap (and the dot inside it) right at the edge.
        .padding(max(0, gapSize / 2 - ringLineWidth / 2))
    }
}

/// Apple's Climate category glyph is a private HomeKit symbol (not in the
/// public SF Symbols catalog), so this is a small custom `Shape`: four
/// rounded petals arranged around a center point, reading as a
/// flower/pinwheel at icon size. Internal (not private) so the dashboard's
/// own Climate status pill can use the identical icon.
struct ClimatePinwheel: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let petalLength = rect.width * 0.46
        let petalWidth = rect.width * 0.30
        let hubGap = rect.width * 0.04

        for i in 0..<4 {
            let petal = Path(
                ellipseIn: CGRect(
                    x: -petalWidth / 2,
                    y: -petalLength - hubGap,
                    width: petalWidth,
                    height: petalLength
                )
            )
            let transform = CGAffineTransform(translationX: center.x, y: center.y)
                .rotated(by: .pi / 2 * CGFloat(i))
            path.addPath(petal.applying(transform))
        }
        return path
    }
}
