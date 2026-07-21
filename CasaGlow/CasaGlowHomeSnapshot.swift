import Foundation
import SwiftUI

/// A small, credential-free copy of the last dashboard presentation.
///
/// Home Assistant's area/entity/device registries change infrequently, so
/// making every process launch wait for all four remote payloads before it can
/// draw anything is unnecessary.  CasaGlow displays this snapshot immediately
/// and then replaces it atomically with authoritative live data.
nonisolated struct CasaGlowHomeSnapshot: Codable, Sendable {
    private static let currentSchemaVersion = 1

    let schemaVersion: Int
    let savedAt: Date
    let zones: [Zone]
    let states: [String: AccessoryState]

    struct Zone: Codable, Sendable, Equatable {
        let id: String
        let name: String
        let accessories: [Accessory]
    }

    struct Accessory: Codable, Sendable, Equatable {
        enum Kind: String, Codable, Sendable {
            case room
            case light
            case mediaLight
            case mediaPlayer
            case fan
            case security
        }

        let id: String
        let fallbackName: String
        let room: String
        let symbol: String
        let kind: Kind
    }

    struct AccessoryState: Codable, Sendable, Equatable {
        let state: String?
        let name: String?
        let brightnessPercent: Int?
        let supportsBrightness: Bool
        let supportsColor: Bool
        let supportsColorTemperature: Bool
        let red: Double
        let green: Double
        let blue: Double
        let colorTemperatureMired: Int?
        let minMired: Int
        let maxMired: Int
        let tempFraction: Double
        let colorTemperatureKelvin: Int?
        let minColorTemperatureKelvin: Int
        let maxColorTemperatureKelvin: Int
        let mediaSupportedFeatures: Int?
        let mediaTitle: String?
        let mediaArtist: String?
        let mediaAlbum: String?
        let mediaArtworkPath: String?
        let mediaAppName: String?
        let mediaSource: String?
        let mediaSources: [String]?
        let mediaVolume: Double?
        let mediaIsMuted: Bool?
        let mediaDuration: Double?
        let mediaPosition: Double?
        let mediaRemoteEntityId: String?
        let mediaShuffle: Bool?
        let mediaRepeat: String?
    }

    var isCompatible: Bool {
        schemaVersion == Self.currentSchemaVersion
    }

    var iconSlugs: Set<String> {
        Set(zones.flatMap { $0.accessories.map(\.symbol) })
    }

    nonisolated func hasSamePresentation(as other: Self) -> Bool {
        zones == other.zones && states == other.states
    }

    nonisolated init(zones: [Zone], states: [String: AccessoryState]) {
        schemaVersion = Self.currentSchemaVersion
        savedAt = Date()
        self.zones = zones
        self.states = states
    }

    nonisolated func materialized() -> (zones: [HAZone], states: [String: LightUIState]) {
        let restoredZones = zones.map { zone in
            HAZone(
                id: zone.id,
                name: zone.name,
                accessories: zone.accessories.map { accessory in
                    SmartAccessory(
                        id: accessory.id,
                        fallbackName: accessory.fallbackName,
                        room: accessory.room,
                        symbol: accessory.symbol,
                        kind: Self.materializedKind(accessory.kind)
                    )
                }
            )
        }
        let restoredStates = states.mapValues { cached in
            LightUIState(
                state: cached.state,
                name: cached.name,
                brightnessPercent: cached.brightnessPercent,
                supportsBrightness: cached.supportsBrightness,
                supportsColor: cached.supportsColor,
                supportsColorTemperature: cached.supportsColorTemperature,
                color: Color(
                    red: cached.red,
                    green: cached.green,
                    blue: cached.blue
                ),
                colorTemperatureMired: cached.colorTemperatureMired,
                minMired: cached.minMired,
                maxMired: cached.maxMired,
                tempFraction: cached.tempFraction,
                colorTemperatureKelvin: cached.colorTemperatureKelvin,
                minColorTemperatureKelvin: cached.minColorTemperatureKelvin,
                maxColorTemperatureKelvin: cached.maxColorTemperatureKelvin,
                mediaSupportedFeatures: cached.mediaSupportedFeatures ?? 0,
                mediaTitle: cached.mediaTitle,
                mediaArtist: cached.mediaArtist,
                mediaAlbum: cached.mediaAlbum,
                mediaArtworkPath: cached.mediaArtworkPath,
                mediaAppName: cached.mediaAppName,
                mediaSource: cached.mediaSource,
                mediaSources: cached.mediaSources ?? [],
                mediaVolume: cached.mediaVolume,
                mediaIsMuted: cached.mediaIsMuted ?? false,
                mediaDuration: cached.mediaDuration,
                mediaPosition: cached.mediaPosition,
                mediaRemoteEntityId: cached.mediaRemoteEntityId,
                mediaShuffle: cached.mediaShuffle,
                mediaRepeat: cached.mediaRepeat
            )
        }
        return (restoredZones, restoredStates)
    }

    private static func materializedKind(_ kind: Accessory.Kind) -> SmartAccessory.Kind {
        switch kind {
        case .room: .room
        case .light: .light
        case .mediaLight: .mediaLight
        case .mediaPlayer: .mediaPlayer
        case .fan: .fan
        case .security: .security
        }
    }
}

nonisolated struct CasaGlowRestoredHome: Sendable {
    let snapshot: CasaGlowHomeSnapshot
    let zones: [HAZone]
    let states: [String: LightUIState]
}

/// Serializes snapshot I/O away from the main actor. Corrupt or incompatible
/// data is discarded; the live Home Assistant refresh remains authoritative.
actor CasaGlowHomeSnapshotStore {
    private let directoryURL: URL
    private let fileURL: URL

    init(fileManager: FileManager = .default) {
        let base = fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? fileManager.temporaryDirectory
        directoryURL = base.appendingPathComponent("CasaGlow", isDirectory: true)
        fileURL = directoryURL.appendingPathComponent("home-snapshot-v1.json")
    }

    func load() -> CasaGlowRestoredHome? {
        guard let data = try? Data(contentsOf: fileURL, options: [.mappedIfSafe]) else {
            return nil
        }
        guard let snapshot = try? JSONDecoder().decode(CasaGlowHomeSnapshot.self, from: data),
              snapshot.isCompatible else {
            // Do not pay a failed decode on every future process launch.
            try? FileManager.default.removeItem(at: fileURL)
            return nil
        }

        // Process-local vector caches disappear between launches. Prepare the
        // exact cached dashboard icons here, off the main actor, before SwiftUI
        // constructs the restored grid.
        MDIIconRegistry.prewarm(
            slugs: snapshot.iconSlugs,
            sizes: [CGSize(width: 21, height: 21)]
        )
        let materialized = snapshot.materialized()
        return CasaGlowRestoredHome(
            snapshot: snapshot,
            zones: materialized.zones,
            states: materialized.states
        )
    }

    func save(_ snapshot: CasaGlowHomeSnapshot) {
        do {
            try FileManager.default.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true
            )
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var directory = directoryURL
            try? directory.setResourceValues(values)

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(snapshot)
            try data.write(to: fileURL, options: [.atomic])
        } catch {
#if DEBUG
            print("CasaGlow snapshot save failed:", error)
#endif
        }
    }
}
