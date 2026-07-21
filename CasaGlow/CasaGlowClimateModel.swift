import Foundation

/// A single Home Assistant `sensor.*` entity contributing to the Climate
/// pill/screen — temperature and humidity sensors are the only two kinds
/// admitted (see `CasaGlowHomeModel.climateSensorKind(forEntityId:attributes:)`).
/// Deliberately separate from `SmartAccessory`/`LightUIState`: sensors are
/// read-only, with no service-call surface, so folding them into the
/// toggle/brightness-shaped accessory model would mean excluding `.sensor`
/// from every call site that assumes actionability.
nonisolated struct ClimateSensorReading: Identifiable, Hashable, Sendable {
    enum Kind: Hashable, Sendable, Identifiable {
        case temperature
        case humidity

        var id: Self { self }
    }

    let id: String
    let kind: Kind
    var fallbackName: String
    /// Area name, not id — mirrors `SmartAccessory.room`. `nil` when Home
    /// Assistant can't resolve an area for this entity; such readings still
    /// count toward the aggregate pill/range, just land in a synthetic
    /// "Other Sensors" bucket in the detail screen's grouped list.
    var room: String?
    /// Normalized value: Celsius for `.temperature`, 0-100 for `.humidity`.
    var value: Double
    let symbol: String
    /// `battery_level`/`battery`, when HA's integration reports one as an
    /// attribute on this entity (common for Zigbee/Hue-style devices) —
    /// `nil` for anything that doesn't. Shown in `sensorSettingsSheet`'s
    /// Status card alongside the app's own "Include in Home Summaries"
    /// toggle, matching Apple Home's own per-entity Status section rather
    /// than only ever showing CasaGlow's own setting.
    var batteryPercent: Int?
}

/// A device-level attribute captured from a SIBLING entity (same HA
/// `device_id`) that isn't itself a climate reading or a toggleable
/// accessory — battery percentage, ambient light level, motion/occupancy
/// state. A HomeKit bridge bundles these onto ONE accessory's several
/// characteristics; Home Assistant exposes each as its own separate
/// entity that only shares a `device_id` with the others, so this is what
/// lets `sensorSettingsSheet` show "Battery Level"/"Illuminance" the way
/// the real Apple Home screen does, by cross-referencing entities that
/// share a device rather than assuming they're attributes of ONE entity.
nonisolated struct DeviceAuxiliaryReading: Equatable, Sendable {
    let label: String
    let value: String
}

/// HA's own device-registry metadata for whatever physical device an
/// entity belongs to — the same fields Home Assistant's own "Device
/// info" card shows. Deliberately does NOT attempt a "Serial Number" or
/// manufacturer logo image: HA's device registry schema has no serial
/// number field (what a serial number even is varies per integration —
/// some bury it in `identifiers`, most don't expose one at all), and
/// manufacturer logos are Apple/HomeKit-catalog metadata with no Home
/// Assistant equivalent to fetch. Showing either would mean fabricating
/// data HA never actually provided.
nonisolated struct DeviceInfo: Equatable, Sendable {
    let manufacturer: String?
    let model: String?
    let softwareVersion: String?
    let hardwareVersion: String?

    var isEmpty: Bool {
        manufacturer == nil && model == nil && softwareVersion == nil && hardwareVersion == nil
    }
}

/// One room's worth of climate-relevant entities, for the detail screen's
/// grouped list. Built directly from sensor/fan data rather than reusing
/// `HAZone` — zones with zero light/fan accessories are dropped entirely
/// elsewhere in the model, which would silently lose a room that has only a
/// temperature sensor and nothing else.
nonisolated struct ClimateRoomGroup: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let sensors: [ClimateSensorReading]
    let fans: [SmartAccessory]
}
