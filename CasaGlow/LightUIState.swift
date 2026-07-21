import SwiftUI

nonisolated struct LightUIState: Equatable, Sendable {
    var state: String? = nil
    var name: String? = nil
    var brightnessPercent: Int? = nil

    // Capability flag
    var supportsBrightness: Bool = true
    var supportsColor: Bool = false
    var supportsColorTemperature: Bool = false

    // Neutral fallback only; Home Assistant's reported RGB remains authoritative.
    var color: Color = .white

    var colorTemperatureMired: Int? = nil
    var minMired: Int = 153
    var maxMired: Int = 500
    var tempFraction: Double = 0.5
    var colorTemperatureKelvin: Int? = nil
    var minColorTemperatureKelvin: Int = 2_000
    var maxColorTemperatureKelvin: Int = 6_500

    // Alarm control panel only (`.security` accessories). `state` above
    // stays "on"/"off" like every other kind (armed/triggered/pending/
    // arming all count as "on") so the existing on/off-driven tile/bulb
    // rendering needs no changes; `alarmMode` carries the real HA state
    // ("armed_home", "disarmed", ...) for the places that need to
    // distinguish between arm modes — the subtitle text and the detail
    // screen's Home/Away/Night/Off selector.
    var alarmMode: String? = nil
    // Defaults are the SAFE assumption (always ask for a code) rather than
    // HA's own literal default, so an accessory whose attributes haven't
    // loaded yet (e.g. right after a snapshot restore, before live data
    // arrives) never silently skips the keypad.
    var alarmRequiresCodeToArm: Bool = true
    var alarmRequiresCodeToDisarm: Bool = true

    // Media-player presentation and capabilities. Home Assistant exposes
    // controls as a feature bitmask, so the detail screen can render only
    // actions the individual player actually supports.
    var mediaSupportedFeatures: Int = 0
    var mediaTitle: String? = nil
    var mediaArtist: String? = nil
    var mediaAlbum: String? = nil
    var mediaArtworkPath: String? = nil
    var mediaAppName: String? = nil
    var mediaSource: String? = nil
    var mediaSources: [String] = []
    var mediaVolume: Double? = nil
    var mediaIsMuted: Bool = false
    var mediaDuration: Double? = nil
    var mediaPosition: Double? = nil
    var mediaRemoteEntityId: String? = nil
    var mediaShuffle: Bool? = nil
    var mediaRepeat: String? = nil

    enum MediaFeature {
        static let pause = 1
        static let seek = 2
        static let volumeSet = 4
        static let volumeMute = 8
        static let previousTrack = 16
        static let nextTrack = 32
        static let turnOn = 128
        static let turnOff = 256
        static let volumeStep = 1_024
        static let selectSource = 2_048
        static let stop = 4_096
        static let play = 16_384
        static let shuffleSet = 32_768
        static let repeatSet = 262_144
    }

    func supportsMediaFeature(_ feature: Int) -> Bool {
        mediaSupportedFeatures & feature != 0
    }
}
