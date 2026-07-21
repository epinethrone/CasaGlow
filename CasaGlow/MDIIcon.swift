import SwiftUI
import CoreText

/// Loads Home Assistant's Material Design Icons font and resolves `mdi:*`
/// icon identifiers to their glyph, so entities and automations can render
/// the exact icon assigned in Home Assistant instead of an approximated
/// SF Symbol.
enum MDIIconRegistry {
    private nonisolated(unsafe) static let fontName = "Material Design Icons"
    /// MDI icons are rendered from one square vector canvas and visually
    /// scaled by `MDIIcon`. Keeping the source canvas fixed is important for
    /// animated icons: a 21 -> 27 point morph must not manufacture a newly
    /// transformed `CGPath` for every intermediate display-frame size.
    nonisolated static let canonicalCanvasSize: CGFloat = 64

    private nonisolated(unsafe) static let lock = NSLock()
    private nonisolated(unsafe) static var cachedCTFont: CTFont?

    private nonisolated(unsafe) static let codepoints: [String: String] = {
        guard
            let url = Bundle.main.url(forResource: "MDIIconCodepoints", withExtension: "json"),
            let data = try? Data(contentsOf: url),
            let decoded = try? JSONDecoder().decode([String: String].self, from: data)
        else { return [:] }
        return decoded
    }()

    /// Registers the bundled MDI font with Core Text. Evaluated once, lazily.
    private nonisolated(unsafe) static let registerFont: Bool = {
        guard let url = Bundle.main.url(forResource: "MaterialDesignIcons", withExtension: "ttf") else {
            return false
        }
        var error: Unmanaged<CFError>?
        return CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error)
    }()

    private nonisolated(unsafe) static var glyphCache: [String: (path: CGPath, bounds: CGRect)] = [:]
    private nonisolated(unsafe) static var canonicalPathCache: [String: CGPath] = [:]

    nonisolated static func slug(from rawIcon: String?) -> String? {
        guard let rawIcon else { return nil }
        let trimmed = rawIcon.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: ":", maxSplits: 1)
        guard parts.first == "mdi" || parts.count == 1 else { return nil }
        return String(parts.last ?? "")
    }

    nonisolated static func canonicalPath(forSlug slug: String) -> Path? {
        lock.lock()
        let cached = canonicalPathCache[slug]
        lock.unlock()
        if let cached { return Path(cached) }

        guard let glyph = rawGlyph(forSlug: slug),
              glyph.bounds.width > 0, glyph.bounds.height > 0 else {
            return nil
        }

        let renderSize = CGSize(
            width: canonicalCanvasSize,
            height: canonicalCanvasSize
        )
        let scale = min(
            renderSize.width / glyph.bounds.width,
            renderSize.height / glyph.bounds.height
        )
        let scaledWidth = glyph.bounds.width * scale
        let scaledHeight = glyph.bounds.height * scale
        let offsetX = (renderSize.width - scaledWidth) / 2
        let offsetY = (renderSize.height - scaledHeight) / 2

        var transform = CGAffineTransform.identity
            .translatedBy(x: offsetX, y: offsetY + scaledHeight)
            .scaledBy(x: scale, y: -scale)
            .translatedBy(x: -glyph.bounds.minX, y: -glyph.bounds.minY)

        guard let transformed = glyph.path.copy(using: &transform) else { return nil }
        lock.lock()
        canonicalPathCache[slug] = transformed
        lock.unlock()
        return Path(transformed)
    }

    /// Synchronously prepares the raw glyphs and canonical render paths.
    /// The caller chooses the executor; launch preparation invokes this from
    /// its existing detached processing task *before* publishing the zones,
    /// so it cannot race SwiftUI's first grid render.
    nonisolated static func prewarm(slugs: Set<String>, sizes _: [CGSize]) {
        for slug in slugs {
            _ = rawGlyph(forSlug: slug)
            _ = canonicalPath(forSlug: slug)
        }
    }

    // MARK: - Private

    nonisolated private static func font() -> CTFont? {
        lock.lock()
        if let cached = cachedCTFont {
            lock.unlock()
            return cached
        }
        _ = registerFont
        let ctFont = CTFontCreateWithName(fontName as CFString, 1000, nil)
        cachedCTFont = ctFont
        lock.unlock()
        return ctFont
    }

    nonisolated private static func rawGlyph(forSlug slug: String) -> (path: CGPath, bounds: CGRect)? {
        lock.lock()
        if let cached = glyphCache[slug] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        guard let hex = codepoints[slug],
              let scalarValue = UInt32("F" + hex, radix: 16),
              let scalar = Unicode.Scalar(scalarValue),
              let ctFont = font() else {
            return nil
        }

        var utf16 = Array(String(Character(scalar)).utf16)
        var glyphs = [CGGlyph](repeating: 0, count: utf16.count)
        let resolved = CTFontGetGlyphsForCharacters(ctFont, &utf16, &glyphs, utf16.count)
        guard resolved, let glyphID = glyphs.first, glyphID != 0,
              let cgPath = CTFontCreatePathForGlyph(ctFont, glyphID, nil) else {
            return nil
        }

        let result = (path: cgPath, bounds: cgPath.boundingBoxOfPath)
        lock.lock()
        glyphCache[slug] = result
        lock.unlock()
        return result
    }

}

/// Renders a Home Assistant `mdi:*` icon as a precisely centered vector
/// shape, falling back to a generic SF Symbol if the icon can't be resolved.
struct MDIIcon: View {
    let iconSlug: String
    var size: CGFloat
    var fallbackSymbol: String = "lightbulb.fill"

    var body: some View {
        if let path = MDIIconRegistry.canonicalPath(forSlug: iconSlug) {
            let canonicalSize = MDIIconRegistry.canonicalCanvasSize
            path.fill()
                .frame(width: canonicalSize, height: canonicalSize)
                // `scaleEffect` is a render transform, so the cached vector is
                // reused unchanged throughout a morph. The outer frame keeps
                // layout and hit geometry identical to the prior fitted path.
                .scaleEffect(size / canonicalSize)
                .frame(width: size, height: size)
        } else {
            Image(systemName: fallbackSymbol)
                .font(.system(size: size, weight: .semibold))
        }
    }
}
