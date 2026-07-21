import SwiftUI

/// Shared motion tokens for transitions that must read as one continuous object.
///
/// Apple describes spring timing in terms of perceptual duration and provides
/// `snappy` for responsive interface transitions. CasaGlow keeps the dashboard
/// detail morph here so every participating surface follows the same clock.
enum CasaGlowMotion {
    /// The accessory icon behaves like a small physical button: it yields under
    /// the finger, then returns with a restrained spring. Keeping these values
    /// here makes the response identical for turning a light on or off.
    static let tileIconPressedScale: CGFloat = 0.85

    static let tileIconPressIn: Animation = .spring(
        duration: 0.12,
        bounce: 0.08
    )

    static let tileIconRelease: Animation = .spring(
        duration: 0.28,
        bounce: 0
    )

    /// Opening gets enough time for the source tile to remain visually legible.
    static let detailEnterDuration: TimeInterval = 0.36

    /// Closing is intentionally quicker, matching the dismissive direction of travel.
    static let detailExitDuration: TimeInterval = 0.28

    static let detailEnter: Animation = .snappy(
        duration: detailEnterDuration,
        extraBounce: 0.02
    )

    static let detailExit: Animation = .smooth(
        duration: detailExitDuration,
        extraBounce: 0
    )

    /// Used when a close is interrupted by re-tapping its returning tile.
    /// It is shorter than a fresh entry because the object is already moving.
    static let detailReverse: Animation = .snappy(
        duration: 0.22,
        extraBounce: 0.01
    )
}
