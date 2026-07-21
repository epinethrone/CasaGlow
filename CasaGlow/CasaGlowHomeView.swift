import SwiftUI
import Combine
import UIKit

nonisolated struct SmartAccessory: Identifiable, Hashable, Sendable {
    enum Kind: Hashable {
        case room
        case light
        case mediaLight
        case mediaPlayer
        case fan
        case security

        /// Icon shown when Home Assistant doesn't report one of its own.
        var fallbackSymbol: String {
            switch self {
            case .fan: "fan"
            case .room, .light, .mediaLight: "lightbulb"
            case .mediaPlayer: "television"
            case .security: "shield"
            }
        }
    }

    let id: String
    let fallbackName: String
    let room: String
    let symbol: String
    let kind: Kind

    /// Home Assistant service domain this entity belongs to (the part of
    /// its id before the first `.`) — routes toggle/speed calls to the
    /// right domain's services (`light.*` vs `fan.*`) without needing a
    /// separate stored field that could drift out of sync with `id`.
    var domain: String {
        String(id.split(separator: ".", maxSplits: 1).first ?? "")
    }
}

nonisolated struct HAZone: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let accessories: [SmartAccessory]
}

/// A writable Home Assistant entity attached to the same physical media
/// device as a player. Sonos exposes its equalizer and listening modes as
/// sibling `number`, `switch`, and `select` entities instead of attributes
/// on `media_player.*`, so keeping this relationship explicit lets the UI be
/// capability-driven without containing Sonos entity-id guesses.
nonisolated struct MediaDeviceControl: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case number(value: Double, minimum: Double, maximum: Double, step: Double)
        case toggle(isOn: Bool)
        case selection(value: String, options: [String])
    }

    enum Group: Int, CaseIterable, Sendable {
        case equalizer
        case modes
        case homeTheater
        case device

        var title: String {
            switch self {
            case .equalizer: "Equalizer"
            case .modes: "Modes"
            case .homeTheater: "Home Theater"
            case .device: "Device"
            }
        }

        var shortTitle: String {
            switch self {
            case .equalizer: "EQ"
            case .modes: "Modes"
            case .homeTheater: "Theater"
            case .device: "Device"
            }
        }
    }

    let id: String
    let title: String
    let symbol: String
    let group: Group
    var kind: Kind
}

/// A display-ready Home Assistant logbook event for the Security activity
/// sheet. Keeping this outside the view means the same normalized title,
/// state wording, and icon drive both the summary count and the full list.
nonisolated struct SecurityActivityEvent: Identifiable, Equatable, Sendable {
    let id: String
    let when: Date
    let name: String
    let detail: String
    let symbol: String
    let isAlerting: Bool
}

private nonisolated struct SecurityActivityMetadata: Equatable, Sendable {
    let name: String
    let symbol: String
    let domain: String
    let deviceClass: String?
}

/// One `automation.*` entity that references a given accessory — either
/// directly (as a trigger/condition/action entity) or through its parent
/// HA device (a device trigger, which HA's registry links by device_id
/// rather than entity_id). Backs `accessorySettingsSheet`'s Automations
/// card, replacing Apple Home's own per-automation toggle rows with real
/// links into CasaGlow's existing Automations list — this app has no
/// automation editor of its own, so "linking" means filtering that list
/// to the automation by name, not editing it in place here.
nonisolated struct RelatedAutomation: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
}

@MainActor
final class CasaGlowHomeModel: ObservableObject {
    enum ConnectionState: Equatable {
        case connecting
        case connected
        case offline(String)

        var title: String {
            switch self {
            case .connecting: "Connecting"
            case .connected: "Connected"
            case .offline: "Offline"
            }
        }

        var isConnected: Bool {
            self == .connected
        }
    }

    private struct HomeContent: Equatable {
        var zones: [HAZone] = []
        var states: [String: LightUIState] = [:]
        var accessoryIDs: Set<String> = []
        var climateSensors: [String: ClimateSensorReading] = [:]
        /// entity_id -> device_id, for `auxiliaryReadings(forDeviceOf:)`.
        var entityDeviceMap: [String: String] = [:]
        /// entity_id -> its own reading, for entities that are neither a
        /// climate sensor nor a toggleable accessory (battery/illuminance
        /// sensors) but still worth surfacing as a SIBLING device's
        /// attribute in `sensorSettingsSheet`.
        var auxiliaryReadings: [String: DeviceAuxiliaryReading] = [:]
        /// device_id -> manufacturer/model/firmware/hardware, for
        /// `deviceInfo(forDeviceOf:)`.
        var deviceInfoMap: [String: DeviceInfo] = [:]
        /// entity_id -> HA integration domain ("hue", "mqtt", "zha", ...),
        /// for `integrationDomain(forEntityId:)` — drives the "Integration"
        /// row's name and its brand icon (fetched from HA's public brands
        /// catalogue, which HA maintains for its integration UI).
        var entityPlatformMap: [String: String] = [:]
        /// Media-player entity id -> writable sibling controls on the same
        /// HA device (Sonos bass/treble/loudness/night mode, etc.).
        var mediaDeviceControls: [String: [MediaDeviceControl]] = [:]
        /// Reverse lookup used by websocket events to update an open control
        /// sheet without reloading every registry.
        var mediaControlOwnerMap: [String: String] = [:]
        /// Security-relevant entities include more than the alarm panel tile:
        /// locks and contact sensors contribute to the activity timeline even
        /// when they are not independently rendered as dashboard accessories.
        var securityActivityMetadata: [String: SecurityActivityMetadata] = [:]
    }

    private struct LiveHomeLoad {
        let content: HomeContent
        let snapshot: CasaGlowHomeSnapshot
    }

    @Published private(set) var connectionState: ConnectionState = .connecting
    /// One publication for topology + state prevents SwiftUI from building an
    /// empty-state grid and then immediately rebuilding every tile when the
    /// state dictionary arrives a line later.
    @Published private var content = HomeContent()

    /// Apple Home-style accessory groups are a CasaGlow presentation
    /// concern. The real HA entities remain untouched and continue to be the
    /// targets of every service call, so creating or dissolving a group is
    /// immediate and never invalidates automations.
    @Published private(set) var accessoryGroups: [AccessoryGroupDefinition] =
        CasaGlowHomeModel.loadStoredAccessoryGroups()

    private static let accessoryGroupsDefaultsKey = "CasaGlowAccessoryGroups"

    var states: [String: LightUIState] {
        var result = content.states
        for group in accessoryGroups {
            if let state = synthesizedState(for: group) {
                result[group.id] = state
            }
        }
        return result
    }

    var zones: [HAZone] {
        let existingIDs = Set(content.zones.flatMap(\.accessories).map(\.id))
        let groupedMemberIDs = Set(
            accessoryGroups.flatMap(\.memberIDs).filter { existingIDs.contains($0) }
        )

        return content.zones.map { zone in
            var accessories = zone.accessories.filter { !groupedMemberIDs.contains($0.id) }
            let localGroups = accessoryGroups.filter { $0.zoneID == zone.id }
            for group in localGroups {
                let existingMembers = group.memberIDs.filter { existingIDs.contains($0) }
                guard !existingMembers.isEmpty else { continue }
                accessories.append(
                    SmartAccessory(
                        id: group.id,
                        fallbackName: group.name,
                        room: group.roomName,
                        symbol: group.symbol,
                        kind: .light
                    )
                )
            }
            return HAZone(id: zone.id, name: zone.name, accessories: accessories)
        }
    }

    func mediaDeviceControls(for accessory: SmartAccessory) -> [MediaDeviceControl] {
        content.mediaDeviceControls[accessory.id] ?? []
    }

    private let api = HomeAssistantAPI(
        baseURLString: CasaSecrets.haBaseURLString,
        token: CasaSecrets.haToken
    )
    private let webSocket = HAWebSocketClient()
    private let snapshotStore = CasaGlowHomeSnapshotStore()

    /// Connection lifecycle — single source of truth replacing the scattered
    /// booleans. `isConnecting` is the re‑entrancy guard; `connectionState` is
    /// the UI surface derived from progress. They can legitimately diverge
    /// (connectionState becomes `.offline` inside the error path while
    /// `isConnecting` remains true until `connect()` returns), so a single
    /// variable cannot serve both roles.
    private enum Phase {
        case unstarted
        case firstConnectDone
    }
    private var phase: Phase = .unstarted
    private var isConnecting = false
    private var didAttemptSnapshotRestore = false
    private var restoredSnapshot: CasaGlowHomeSnapshot?
    private var contentChangedAfterSnapshotRestore = false

    /// Guards against concurrent `handleForeground()` tasks — technically a
    /// task‑dedup concern, not a connection‑phase concern, so it lives
    /// outside `Phase` (embedding it there would turn the state machine into
    /// a task‑lifecycle DSL).
    private var isHandlingForeground = false
    private var ignoreRemoteStateUntil: [String: Date] = [:]
    private var ignoreRemoteColorUntil: [String: Date] = [:]
    /// Backoff loop driven by the websocket's disconnect callback — the only
    /// way state from outside the app ever reaches CasaGlow is this live
    /// connection. `reconnectTask` and `reconnectDelay` are passive handles
    /// that can't live inside `Phase` without breaking Equatable, but
    /// they're gated by `connectionState` (making them derivable from it).
    private var reconnectTask: Task<Void, Never>?
    private var reconnectDelay: TimeInterval = 2

    var allAccessories: [SmartAccessory] {
        zones.flatMap(\.accessories)
    }

    var lightsOnCount: Int {
        allAccessories.reduce(into: 0) { count, accessory in
            guard accessory.kind == .light || accessory.kind == .mediaLight else { return }
            if states[accessory.id]?.state == "on" {
                count += 1
            }
        }
    }

    // MARK: - Speakers & TVs

    var mediaPlayerAccessories: [SmartAccessory] {
        allAccessories.filter { $0.kind == .mediaPlayer }
    }

    var mediaPlayersPlayingCount: Int {
        mediaPlayerAccessories.reduce(into: 0) { count, accessory in
            if states[accessory.id]?.state == "playing" { count += 1 }
        }
    }

    var unavailableCount: Int {
        allAccessories.reduce(into: 0) { count, accessory in
            let state = states[accessory.id]?.state
            if state == "unavailable" || state == "unknown" {
                count += 1
            }
        }
    }

    // MARK: - Security

    var securityAccessories: [SmartAccessory] {
        allAccessories.filter { $0.kind == .security }
    }

    /// Today's logbook entry count for the security accessories, or `nil`
    /// before the first fetch/while one is in flight. Refreshed on demand
    /// (see `refreshSecurityActivity()`) rather than kept live over the
    /// websocket — HA's logbook is a distinct API from the entity-state
    /// stream this app otherwise runs on, and a per-open fetch is enough
    /// for a summary count that only needs to be roughly current.
    @Published private(set) var securityEventsTodayCount: Int?
    @Published private(set) var securityActivityEvents: [SecurityActivityEvent] = []
    @Published private(set) var isLoadingSecurityActivity = false

    func refreshSecurityActivity() async {
        let metadata = content.securityActivityMetadata
        let entityIds = Array(Set(metadata.keys).union(securityAccessories.map(\.id)))
        guard !entityIds.isEmpty else {
            securityEventsTodayCount = 0
            securityActivityEvents = []
            return
        }
        isLoadingSecurityActivity = true
        defer { isLoadingSecurityActivity = false }

        let calendar = Calendar.current
        let startOfToday = calendar.startOfDay(for: Date())
        let historyStart = calendar.date(byAdding: .day, value: -7, to: startOfToday)
            ?? startOfToday
        let entries = await api.fetchLogbook(since: historyStart, entityIds: entityIds)

        let normalized = entries.enumerated().compactMap { index, entry -> SecurityActivityEvent? in
            guard let entityId = entry.entityId else { return nil }
            guard entry.state != "unknown", entry.state != "unavailable" else { return nil }
            let item = metadata[entityId]
            let name = entry.name ?? item?.name ?? Self.humanizedEntityName(entityId)
            let detail = Self.securityActivityDetail(
                state: entry.state,
                message: entry.message,
                domain: item?.domain ?? String(entityId.split(separator: ".").first ?? ""),
                deviceClass: item?.deviceClass
            )
            return SecurityActivityEvent(
                id: "\(entityId)|\(entry.when.timeIntervalSince1970)|\(index)",
                when: entry.when,
                name: name,
                detail: detail,
                symbol: item?.symbol ?? "shield-alert",
                isAlerting: Self.securityEventIsAlerting(
                    state: entry.state,
                    domain: item?.domain,
                    deviceClass: item?.deviceClass
                )
            )
        }
        .sorted { $0.when > $1.when }

        securityActivityEvents = normalized
        securityEventsTodayCount = normalized.reduce(into: 0) { count, event in
            if calendar.isDateInToday(event.when) { count += 1 }
        }
    }

    func state(for accessory: SmartAccessory) -> LightUIState {
        if let group = groupDefinition(for: accessory.id),
           let state = synthesizedState(for: group) {
            return state
        }
        return content.states[accessory.id] ?? LightUIState()
    }

    func groupDefinition(for id: String) -> AccessoryGroupDefinition? {
        accessoryGroups.first { $0.id == id }
    }

    func groupMembers(for accessory: SmartAccessory) -> [SmartAccessory] {
        guard let group = groupDefinition(for: accessory.id) else { return [] }
        let byID = Dictionary(
            uniqueKeysWithValues: content.zones.flatMap(\.accessories).map { ($0.id, $0) }
        )
        return group.memberIDs.compactMap { byID[$0] }
    }

    /// Apple Home only offers compatible accessories for grouping. CasaGlow
    /// narrows that further to lights in the same room so the resulting tile
    /// has one unambiguous room and one common control surface.
    func lightGroupCandidates(for accessory: SmartAccessory) -> [SmartAccessory] {
        let existingGroup = groupDefinition(for: accessory.id)
        let zoneID = existingGroup?.zoneID
            ?? content.zones.first(where: { zone in
                zone.accessories.contains { $0.id == accessory.id }
            })?.id
        guard let zoneID,
              let zone = content.zones.first(where: { $0.id == zoneID }) else { return [] }

        let currentMemberIDs = Set(existingGroup?.memberIDs ?? [accessory.id])
        let memberIDsInOtherGroups = Set(
            accessoryGroups
                .filter { $0.id != existingGroup?.id }
                .flatMap(\.memberIDs)
        )

        return zone.accessories
            .filter {
                ($0.kind == .light || $0.kind == .mediaLight)
                    && (!memberIDsInOtherGroups.contains($0.id) || currentMemberIDs.contains($0.id))
            }
            .sorted {
                let lhs = content.states[$0.id]?.name ?? $0.fallbackName
                let rhs = content.states[$1.id]?.name ?? $1.fallbackName
                return lhs.localizedStandardCompare(rhs) == .orderedAscending
            }
    }

    @discardableResult
    func createLightGroup(
        named name: String,
        memberIDs: [String],
        seededBy seed: SmartAccessory
    ) -> AccessoryGroupDefinition? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !seed.isCasaGlowLightGroup,
              let zone = content.zones.first(where: { zone in
                  zone.accessories.contains { $0.id == seed.id }
              }) else { return nil }

        let validIDs = Set(
            zone.accessories
                .filter { $0.kind == .light || $0.kind == .mediaLight }
                .map(\.id)
        )
        let alreadyGrouped = Set(accessoryGroups.flatMap(\.memberIDs))
        let requestedMembers = Set(memberIDs)
            .intersection(validIDs)
            .subtracting(alreadyGrouped)
        // Preserve the room's existing tile order so dissolving the group can
        // restore its members in a stable, familiar sequence.
        let uniqueMembers = zone.accessories
            .map(\.id)
            .filter { requestedMembers.contains($0) }
        guard uniqueMembers.count >= 2, uniqueMembers.contains(seed.id) else { return nil }

        let group = AccessoryGroupDefinition(
            name: trimmed,
            zoneID: zone.id,
            roomName: zone.name,
            memberIDs: uniqueMembers,
            symbol: seed.symbol
        )
        accessoryGroups.append(group)
        persistAccessoryGroups()
        return group
    }

    func ungroupLightAccessories(_ accessory: SmartAccessory) {
        guard accessory.isCasaGlowLightGroup else { return }
        accessoryGroups.removeAll { $0.id == accessory.id }
        persistAccessoryGroups()
    }

    private func synthesizedState(for group: AccessoryGroupDefinition) -> LightUIState? {
        let members = group.memberIDs.compactMap { content.states[$0] }
        guard !members.isEmpty else { return nil }
        let responsive = members.filter { $0.state != "unavailable" && $0.state != "unknown" }

        var result = responsive.first ?? members[0]
        result.name = group.name
        guard !responsive.isEmpty else {
            result.state = "unavailable"
            result.brightnessPercent = nil
            return result
        }

        let active = responsive.filter { $0.state == "on" }
        result.state = active.isEmpty ? "off" : "on"
        let brightnessValues = (active.isEmpty ? responsive : active).compactMap(\.brightnessPercent)
        result.brightnessPercent = brightnessValues.isEmpty
            ? (active.isEmpty ? 0 : 100)
            : Int((Double(brightnessValues.reduce(0, +)) / Double(brightnessValues.count)).rounded())

        // A group exposes only controls every responsive member can honor,
        // mirroring Apple's common-capability accessory surface.
        result.supportsBrightness = responsive.allSatisfy(\.supportsBrightness)
        result.supportsColor = responsive.allSatisfy(\.supportsColor)
        result.supportsColorTemperature = responsive.allSatisfy(\.supportsColorTemperature)

        if let representative = active.first ?? responsive.first {
            result.color = representative.color
            result.colorTemperatureKelvin = representative.colorTemperatureKelvin
            result.colorTemperatureMired = representative.colorTemperatureMired
            result.tempFraction = representative.tempFraction
        }
        if result.supportsColorTemperature {
            let sharedMinimum = responsive.map(\.minColorTemperatureKelvin).max()
                ?? result.minColorTemperatureKelvin
            let sharedMaximum = responsive.map(\.maxColorTemperatureKelvin).min()
                ?? result.maxColorTemperatureKelvin
            if sharedMinimum <= sharedMaximum {
                result.minColorTemperatureKelvin = sharedMinimum
                result.maxColorTemperatureKelvin = sharedMaximum
                result.minMired = responsive.map(\.minMired).max() ?? result.minMired
                result.maxMired = responsive.map(\.maxMired).min() ?? result.maxMired
            } else {
                // Two temperature-capable lights can still have disjoint
                // physical ranges. In that case there is no honest shared
                // warmth control to expose for the group.
                result.supportsColorTemperature = false
            }
        }
        return result
    }

    private static func loadStoredAccessoryGroups() -> [AccessoryGroupDefinition] {
        guard let data = UserDefaults.standard.data(forKey: accessoryGroupsDefaultsKey),
              let groups = try? JSONDecoder().decode([AccessoryGroupDefinition].self, from: data)
        else { return [] }
        return groups
    }

    private func persistAccessoryGroups() {
        guard let data = try? JSONEncoder().encode(accessoryGroups) else { return }
        UserDefaults.standard.set(data, forKey: Self.accessoryGroupsDefaultsKey)
    }

    // MARK: - Climate

    var climateSensors: [ClimateSensorReading] {
        Array(content.climateSensors.values)
    }

    var climateFans: [SmartAccessory] {
        allAccessories.filter { $0.kind == .fan }
    }

    /// Every captured battery/illuminance reading from entities
    /// that share `entityId`'s own HA device — see `DeviceAuxiliaryReading`.
    /// Computed on demand rather than a precomputed reverse map: a real
    /// install's entity count is small enough that filtering the whole
    /// map per call is cheap, and this only runs while
    /// `sensorSettingsSheet` is actually open for one specific sensor.
    ///
    /// Two things a naive `Dictionary.filter().map()` got wrong here: (1)
    /// `Dictionary` iteration order isn't stable across calls, so the
    /// resulting row order visibly reshuffled on nearly every re-render —
    /// sorting `siblingIds` fixes that. (2) some integrations (Hue
    /// included) report the SAME capability — battery, here — as an
    /// attribute on more than one sibling entity for one physical device,
    /// which surfaced as duplicate "Battery Level" rows; deduping by
    /// `label` keeps just the first (now deterministic, thanks to the
    /// sort) match for each.
    func auxiliaryReadings(forDeviceOf entityId: String) -> [DeviceAuxiliaryReading] {
        guard let deviceId = content.entityDeviceMap[entityId] else { return [] }
        let siblingIds = content.entityDeviceMap
            .filter { $0.value == deviceId }
            .map(\.key)
            .sorted()
        var seenLabels = Set<String>()
        var result: [DeviceAuxiliaryReading] = []
        for id in siblingIds {
            guard let reading = content.auxiliaryReadings[id], seenLabels.insert(reading.label).inserted else { continue }
            result.append(reading)
        }
        return result
    }

    /// This entity's own device's manufacturer/model/firmware/hardware —
    /// `nil` if HA reports none of those fields for it (common for
    /// integrations that don't populate the device registry at all).
    func deviceInfo(forDeviceOf entityId: String) -> DeviceInfo? {
        guard let deviceId = content.entityDeviceMap[entityId] else { return nil }
        return content.deviceInfoMap[deviceId]
    }

    /// The raw HA integration domain this entity came from ("hue",
    /// "mqtt", "zha", ...) — `entity_registry`'s own `platform` field,
    /// already resolved past Music Assistant's own wrapper platform to
    /// whatever it's really wrapping (see the device/presentation bridge
    /// in `loadZones()`, where `entityPlatformMap` is corrected before
    /// ever reaching `content`).
    func integrationDomain(forEntityId entityId: String) -> String? {
        content.entityPlatformMap[entityId]
    }

    /// Renames a climate sensor via HA's own entity-registry command, so
    /// the change is real and visible in HA itself (not a display-only
    /// override this app invents) — the same registry endpoint HA's own
    /// UI uses for a device rename. Optimistic like every other write in
    /// this model: applied locally first, rolled back if the command
    /// fails. A successful rename ALSO arrives back over the live
    /// websocket as a `friendly_name` change on the next state event,
    /// which the `onStateChange` handler now applies too — redundant with
    /// this optimistic update in the common case, but the source of
    /// truth once it lands.
    @discardableResult
    func renameClimateSensor(_ id: String, to name: String) async -> Bool {
        guard var reading = content.climateSensors[id], name != reading.fallbackName else { return false }
        let previousName = reading.fallbackName
        reading.fallbackName = name
        content.climateSensors[id] = reading
        do {
            _ = try await webSocket.sendCommand(
                type: "config/entity_registry/update",
                payload: ["entity_id": id, "name": name]
            )
            return true
        } catch {
            reading.fallbackName = previousName
            content.climateSensors[id] = reading
            connectionState = .offline(error.localizedDescription)
            return false
        }
    }

    /// Reassigns a climate sensor's HA area via the same entity-registry
    /// command as `renameClimateSensor`, just with `area_id` instead of
    /// `name` — `areaId` is the real HA area id (`HAZone.id`), `areaName`
    /// is only for the optimistic local update, since `ClimateSensorReading.room`
    /// stores the display name, not the id.
    @discardableResult
    func reassignClimateSensorRoom(_ id: String, toAreaId areaId: String, areaName: String) async -> Bool {
        guard var reading = content.climateSensors[id], areaName != reading.room else { return false }
        let previousRoom = reading.room
        reading.room = areaName
        content.climateSensors[id] = reading
        do {
            _ = try await webSocket.sendCommand(
                type: "config/entity_registry/update",
                payload: ["entity_id": id, "area_id": areaId]
            )
            return true
        } catch {
            reading.room = previousRoom
            content.climateSensors[id] = reading
            connectionState = .offline(error.localizedDescription)
            return false
        }
    }

    /// Creates a brand-new HA area via `config/area_registry/create` —
    /// the "Create New" option in the room picker. Deliberately does NOT
    /// touch `content.zones`: that list is accessory-driven (only areas
    /// that already have at least one accessory in them, built once in
    /// `loadZones()`), and the dashboard's own root render loop iterates
    /// it directly with no empty-zone guard — appending a freshly created,
    /// still-empty zone there would show up as a bare, tile-less section
    /// header on the main dashboard. The caller keeps the returned
    /// id/name as its own picker-only option instead.
    func createArea(named name: String) async -> (id: String, name: String)? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        do {
            let result = try await webSocket.sendCommand(
                type: "config/area_registry/create",
                payload: ["name": trimmed]
            )
            guard let dict = result as? [String: Any],
                  let areaId = dict["area_id"] as? String else { return nil }
            return (id: areaId, name: trimmed)
        } catch {
            connectionState = .offline(error.localizedDescription)
            return nil
        }
    }

    /// Renames any entity via the same `config/entity_registry/update`
    /// command as `renameClimateSensor`, generalized for accessories.
    /// Unlike a climate sensor (a flat `climateSensors[id]` this app owns
    /// outright), an accessory's display name is `state.name ??
    /// accessory.fallbackName` everywhere it's shown — HA already pushes
    /// a `friendly_name` state-change event after a registry rename, and
    /// `onStateChange` already applies that to `content.states[id].name`.
    /// Updating that same field optimistically here (rather than
    /// reaching into `content.zones`, where `SmartAccessory` itself is
    /// immutable) keeps this in step with how a rename already surfaces
    /// everywhere else, with no new mutable accessory fields needed.
    @discardableResult
    func renameAccessory(_ id: String, to name: String) async -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let index = accessoryGroups.firstIndex(where: { $0.id == id }) {
            guard !trimmed.isEmpty, trimmed != accessoryGroups[index].name else { return false }
            accessoryGroups[index].name = trimmed
            persistAccessoryGroups()
            return true
        }
        let previousName = content.states[id]?.name
        guard !trimmed.isEmpty, trimmed != previousName else { return false }
        content.states[id]?.name = trimmed
        do {
            _ = try await webSocket.sendCommand(
                type: "config/entity_registry/update",
                payload: ["entity_id": id, "name": trimmed]
            )
            return true
        } catch {
            content.states[id]?.name = previousName
            connectionState = .offline(error.localizedDescription)
            return false
        }
    }

    /// Reassigns any entity's HA area, generalized from
    /// `reassignClimateSensorRoom`. An accessory lives nested inside
    /// `content.zones`'s per-room arrays rather than a flat dictionary,
    /// so an in-place optimistic edit here would mean splicing it out of
    /// one zone's accessories and into another's; a full `refreshZones()`
    /// after the write lands is simpler and no slower than that splice
    /// would have been, since both need a round trip to HA regardless.
    @discardableResult
    func reassignAccessoryRoom(_ id: String, toAreaId areaId: String) async -> Bool {
        if let index = accessoryGroups.firstIndex(where: { $0.id == id }) {
            let memberIDs = accessoryGroups[index].memberIDs
            do {
                for memberID in memberIDs {
                    _ = try await webSocket.sendCommand(
                        type: "config/entity_registry/update",
                        payload: ["entity_id": memberID, "area_id": areaId]
                    )
                }
                await refreshZones()
                if let zone = content.zones.first(where: { $0.id == areaId }),
                   let refreshedIndex = accessoryGroups.firstIndex(where: { $0.id == id }) {
                    accessoryGroups[refreshedIndex].zoneID = zone.id
                    accessoryGroups[refreshedIndex].roomName = zone.name
                    persistAccessoryGroups()
                }
                return true
            } catch {
                connectionState = .offline(error.localizedDescription)
                return false
            }
        }
        do {
            _ = try await webSocket.sendCommand(
                type: "config/entity_registry/update",
                payload: ["entity_id": id, "area_id": areaId]
            )
            await refreshZones()
            return true
        } catch {
            connectionState = .offline(error.localizedDescription)
            return false
        }
    }

    /// Re-runs `loadZones()` over the already-connected websocket and
    /// republishes its result, without the socket teardown/reconnect
    /// `reconnect()` does. Used after a registry write (room reassignment,
    /// accessory removal) whose effect isn't carried by the live state
    /// stream the way a rename's `friendly_name` change is.
    func refreshZones() async {
        guard let liveLoad = try? await loadZones() else { return }
        content = preservingOptimisticEdits(in: liveLoad.content)
    }

    /// Removes an entity from HA's entity registry — "Remove Accessory"
    /// in `accessorySettingsSheet`. This is the entity-level analogue of
    /// what Apple Home's own Remove Accessory does: it forgets CasaGlow's
    /// (and HA's) registration for the entity, not the underlying device
    /// or integration, which matches this app's one-entity-per-tile model
    /// and is reversible from the integration's own re-discovery/re-add
    /// flow rather than a destructive factory reset.
    @discardableResult
    func removeAccessory(_ id: String) async -> Bool {
        if let group = accessoryGroups.first(where: { $0.id == id }) {
            ungroupLightAccessories(
                SmartAccessory(
                    id: group.id,
                    fallbackName: group.name,
                    room: group.roomName,
                    symbol: group.symbol,
                    kind: .light
                )
            )
            return true
        }
        do {
            _ = try await webSocket.sendCommand(
                type: "config/entity_registry/remove",
                payload: ["entity_id": id]
            )
            await refreshZones()
            return true
        } catch {
            connectionState = .offline(error.localizedDescription)
            return false
        }
    }

    /// Automations that reference this entity, directly or via its parent
    /// device (a device trigger only carries the device_id, not any one
    /// entity_id) — HA's own `search/related` websocket command, the same
    /// one behind the "Related" list on an entity/device page in HA's
    /// frontend. Resolved to display names/status through a plain REST
    /// state fetch per id rather than tracking the whole `automation.*`
    /// domain live, since this only ever runs while one settings sheet is
    /// open for one specific accessory.
    func relatedAutomations(for entityId: String) async -> [RelatedAutomation] {
        if let group = groupDefinition(for: entityId) {
            var combined: [String: RelatedAutomation] = [:]
            for memberID in group.memberIDs {
                for automation in await relatedAutomations(for: memberID) {
                    combined[automation.id] = automation
                }
            }
            return combined.values.sorted {
                $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        }
        var automationIDs = Set<String>()

        if let related = try? await webSocket.sendCommand(
            type: "search/related",
            payload: ["item_type": "entity", "item_id": entityId]
        ) as? [String: Any], let ids = related["automation"] as? [String] {
            automationIDs.formUnion(ids)
        }

        if let deviceId = content.entityDeviceMap[entityId],
           let related = try? await webSocket.sendCommand(
               type: "search/related",
               payload: ["item_type": "device", "item_id": deviceId]
           ) as? [String: Any], let ids = related["automation"] as? [String] {
            automationIDs.formUnion(ids)
        }

        guard !automationIDs.isEmpty else { return [] }

        var result: [RelatedAutomation] = []
        for id in automationIDs {
            guard let state = try? await api.fetchState(for: id) else { continue }
            let attributes = state["attributes"] as? [String: Any] ?? [:]
            let name = (attributes["friendly_name"] as? String) ?? Self.humanizedEntityName(id)
            result.append(RelatedAutomation(id: id, name: name))
        }
        return result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var temperatureRange: ClosedRange<Double>? {
        let values = climateSensors.filter { $0.kind == .temperature }.map(\.value)
        guard let lo = values.min(), let hi = values.max() else { return nil }
        return lo...hi
    }

    private var humidityRange: ClosedRange<Double>? {
        let values = climateSensors.filter { $0.kind == .humidity }.map(\.value)
        guard let lo = values.min(), let hi = values.max() else { return nil }
        return lo...hi
    }

    var temperatureRangeText: String? {
        temperatureRange.map(Self.formattedDegreeRange)
    }

    var humidityRangeText: String? {
        humidityRange.map(Self.formattedPercentRange)
    }

    var fanSummaryText: String? {
        guard !climateFans.isEmpty else { return nil }
        let onCount = climateFans.filter { states[$0.id]?.state == "on" }.count
        // A single fan doesn't need an "of 1" — its own on/off state says
        // everything. Multiple fans still need the count.
        guard climateFans.count > 1 else {
            return onCount > 0 ? "On" : "Off"
        }
        return "\(onCount) on"
    }

    /// "Fan" for a single fan, "Fans" once there's more than one —
    /// pairs with `fanSummaryText`'s own single/plural split.
    var fanSummaryTitle: String {
        climateFans.count == 1 ? "Fan" : "Fans"
    }

    /// The dashboard pill's single-line value: temperature range, else
    /// humidity range, else a fan on/off summary, else `nil` — at which
    /// point `availablePillKinds` hides the Climate pill entirely rather
    /// than showing an empty one.
    var climatePillValue: String? {
        temperatureRangeText ?? humidityRangeText ?? fanSummaryText
    }

    /// Area-grouped climate entities for the Climate detail screen.
    /// Deliberately independent of `zones`/`HAZone` — a room with only a
    /// temperature sensor and no light/fan accessories produces no `HAZone`
    /// at all (see `loadZones()`), which would silently drop it here too if
    /// this were built on top of `zones` instead of the raw sensor/fan data.
    var climateRoomGroups: [ClimateRoomGroup] {
        var byRoom: [String: (sensors: [ClimateSensorReading], fans: [SmartAccessory])] = [:]
        var unassignedSensors: [ClimateSensorReading] = []

        for sensor in climateSensors {
            guard let room = sensor.room else {
                unassignedSensors.append(sensor)
                continue
            }
            byRoom[room, default: ([], [])].sensors.append(sensor)
        }
        for fan in climateFans {
            byRoom[fan.room, default: ([], [])].fans.append(fan)
        }

        var groups = byRoom.map { room, value in
            ClimateRoomGroup(
                id: room,
                name: room,
                sensors: value.sensors.sorted {
                    $0.fallbackName.localizedCaseInsensitiveCompare($1.fallbackName) == .orderedAscending
                },
                fans: value.fans.sorted {
                    $0.fallbackName.localizedCaseInsensitiveCompare($1.fallbackName) == .orderedAscending
                }
            )
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        if !unassignedSensors.isEmpty {
            groups.append(
                ClimateRoomGroup(
                    id: "__unassigned__",
                    name: "Other Sensors",
                    sensors: unassignedSensors,
                    fans: []
                )
            )
        }
        return groups
    }

    static func formattedSingleDegree(_ value: Double) -> String {
        "\(Int(value.rounded()))°"
    }

    private nonisolated static func formattedDegreeRange(_ range: ClosedRange<Double>) -> String {
        let lo = Int(range.lowerBound.rounded())
        let hi = Int(range.upperBound.rounded())
        return lo == hi ? "\(lo)°" : "\(lo)°–\(hi)°"
    }

    private nonisolated static func formattedPercentRange(_ range: ClosedRange<Double>) -> String {
        let lo = Int(range.lowerBound.rounded())
        let hi = Int(range.upperBound.rounded())
        return lo == hi ? "\(lo)%" : "\(lo)–\(hi)%"
    }

    /// Serialised connection entry. `isConnecting` is the re‑entrancy guard —
    /// a separate boolean because `connectionState` can become `.offline`
    /// mid‑function (error paths) while the function hasn't returned yet, and
    /// another caller racing on `.offline` would slip past a single‑variable
    /// check. The `Phase` enum tracks lifecycle (boot vs. foreground safe).
    func connect() async {
        guard !isConnecting else { return }
        isConnecting = true
        defer { isConnecting = false; phase = .firstConnectDone }

        connectionState = .connecting

        // Disk restore and socket setup proceed together. On every launch
        // after the first successful sync, the dashboard can become usable
        // from local data without waiting for DNS, TLS, HA authentication, or
        // four registry/state responses.
        let shouldRestoreSnapshot = !didAttemptSnapshotRestore && content.zones.isEmpty
        didAttemptSnapshotRestore = true
        let restoreTask: Task<CasaGlowRestoredHome?, Never>? = shouldRestoreSnapshot
            ? Task { await snapshotStore.load() }
            : nil

        do {
            // WebSocket authentication and the state request below both
            // validate connectivity/token correctness. A separate `/api/`
            // probe only serialized an extra network round-trip into every
            // cold launch without adding information.
            await startWebSocket()

            if let restoreTask,
               let restored = await restoreTask.value,
               content.zones.isEmpty {
                publish(zones: restored.zones, states: restored.states)
                restoredSnapshot = restored.snapshot
                contentChangedAfterSnapshotRestore = false
            }

            try await webSocket.waitUntilReady()
            let liveLoad = try await loadZones()
            // Compare the canonical primitive snapshot rather than SwiftUI's
            // `Color` provider identity. `.white` and RGB(1,1,1) look equal
            // but don't necessarily compare equal as `Color` values.
            let liveMatchesRestored = !contentChangedAfterSnapshotRestore
                && (restoredSnapshot?.hasSamePresentation(as: liveLoad.snapshot) == true)
            if !liveMatchesRestored {
                content = preservingOptimisticEdits(in: liveLoad.content)
            } else {
                // The disk snapshot doesn't persist climate sensor readings,
                // so a launch where the live load matches the restored
                // snapshot (nothing changed since last run — the common
                // case) skipped the publish above and left `climateSensors`
                // permanently empty: no temperature/humidity dials, and a
                // fan-count fallback in the Climate pill instead of the
                // degree range. The readings still have to come from the
                // live load either way.
                content.climateSensors = liveLoad.content.climateSensors
                content.mediaDeviceControls = liveLoad.content.mediaDeviceControls
                content.mediaControlOwnerMap = liveLoad.content.mediaControlOwnerMap
            }
            restoredSnapshot = nil
            contentChangedAfterSnapshotRestore = false

            connectionState = .connected

            Task { await snapshotStore.save(liveLoad.snapshot) }
        } catch {
            // Do not blank a usable cached dashboard when the live refresh is
            // temporarily unavailable. The connection pill communicates that
            // its values are stale until a reconnect succeeds.
            connectionState = .offline(error.localizedDescription)
        }
    }

    func reconnect() async {
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectDelay = 2
        await connect()
    }

    func handleForeground() async {
        guard phase != .unstarted, !isHandlingForeground else { return }
        // Scene activation is also delivered during initial presentation.
        // Reconnecting here used to tear down a freshly authenticated socket
        // and repeat the entire registry load. A real socket failure marks the
        // model offline through `onDisconnect`, at which point foregrounding
        // is allowed to reconnect immediately.
        guard !connectionState.isConnected else { return }
        isHandlingForeground = true
        defer { isHandlingForeground = false }
        await reconnect()
    }

    private func scheduleReconnect() {
        guard reconnectTask == nil else { return }
        connectionState = .offline("Connection lost")
        reconnectTask = Task { [weak self] in
            while true {
                guard let self else { return }
                try? await Task.sleep(for: .seconds(self.reconnectDelay))
                if Task.isCancelled { return }
                await self.connect()
                if Task.isCancelled { return }
                if self.connectionState.isConnected {
                    self.reconnectDelay = 2
                    self.reconnectTask = nil
                    return
                }
                self.reconnectDelay = min(self.reconnectDelay * 2, 30)
            }
        }
    }

    /// Builds the dashboard's zones from Home Assistant's area/entity/device
    /// registries: each area becomes a zone, populated with the `light.*`
    /// entities assigned to it (directly, or inherited from their device).
    private func loadZones() async throws -> LiveHomeLoad {
        async let areasResult = webSocket.sendCommand(type: "config/area_registry/list")
        async let entitiesResult = webSocket.sendCommand(type: "config/entity_registry/list")
        async let devicesResult = webSocket.sendCommand(type: "config/device_registry/list")
        // Reuse the authenticated WebSocket instead of opening a second
        // URLSession connection solely for `/api/states` during cold launch.
        async let allStatesResult = webSocket.sendCommand(type: "get_states")

        let areas = (try await areasResult as? [[String: Any]]) ?? []
        let entities = (try await entitiesResult as? [[String: Any]]) ?? []
        let devices = (try await devicesResult as? [[String: Any]]) ?? []
        let statePayloads = (try await allStatesResult as? [[String: Any]]) ?? []

        let result = await Task.detached(priority: .userInitiated) { () -> (zones: [HAZone], states: [String: LightUIState], allIds: Set<String>, snapshot: CasaGlowHomeSnapshot, climateSensors: [String: ClimateSensorReading], entityDeviceMap: [String: String], auxiliaryReadings: [String: DeviceAuxiliaryReading], deviceInfoMap: [String: DeviceInfo], entityPlatformMap: [String: String], securityActivityMetadata: [String: SecurityActivityMetadata], mediaDeviceControls: [String: [MediaDeviceControl]], mediaControlOwnerMap: [String: String]) in
            var deviceAreaMap: [String: String] = [:]
            // Unlike `deviceAreaMap` above (which only needs devices that
            // HAVE an area), this wants every device — an area-less
            // device's manufacturer/model info is still worth showing.
            var deviceInfoMap: [String: DeviceInfo] = [:]
            for device in devices {
                guard let deviceId = device["id"] as? String else { continue }
                if let areaId = device["area_id"] as? String {
                    deviceAreaMap[deviceId] = areaId
                }
                let info = DeviceInfo(
                    manufacturer: device["manufacturer"] as? String,
                    model: device["model"] as? String,
                    softwareVersion: device["sw_version"] as? String,
                    hardwareVersion: device["hw_version"] as? String
                )
                if !info.isEmpty {
                    deviceInfoMap[deviceId] = info
                }
            }

            var entityAreaMap: [String: String] = [:]
            var entityPlatformMap: [String: String] = [:]
            var entityIconMap: [String: String] = [:]
            var entityCategoryMap: [String: String] = [:]
            // entity_id -> device_id, for `auxiliaryReadings(forDeviceOf:)`
            // to find SIBLING entities on the same physical device — HA
            // splits what a HomeKit bridge would bundle as one accessory's
            // several characteristics (temperature, battery, illuminance)
            // into separate entities that only share a device_id,
            // not an entity_id.
            var entityDeviceMap: [String: String] = [:]
            var disabledEntities = Set<String>()
            for entity in entities {
                guard let entityId = entity["entity_id"] as? String else { continue }
                if let disabledBy = entity["disabled_by"], !(disabledBy is NSNull) {
                    disabledEntities.insert(entityId)
                    continue
                }
                entityPlatformMap[entityId] = entity["platform"] as? String
                entityIconMap[entityId] = entity["icon"] as? String
                entityCategoryMap[entityId] = entity["entity_category"] as? String
                let deviceId = entity["device_id"] as? String
                entityDeviceMap[entityId] = deviceId
                if let areaId = entity["area_id"] as? String {
                    entityAreaMap[entityId] = areaId
                } else if let deviceId {
                    entityAreaMap[entityId] = deviceAreaMap[deviceId]
                }
            }

            // Music Assistant registers every player entity it manages
            // under the "music_assistant" platform regardless of what
            // it's actually wrapping — real, but useless for
            // `integrationDomain(forEntityId:)`'s callers (the
            // Integration row, remote/power gating). Resolve it here,
            // once, to whichever real integration is actually behind it,
            // using the same two signals `mediaControlsByPresentation`
            // below already relies on to find a wrapped Sonos speaker's
            // real EQ/mode siblings: a shared HA device first (when MA
            // happens to land its proxy on the same device as the real
            // integration), then a shared friendly name as a fallback
            // (confirmed necessary from a real setup where the device
            // DIDN'T match but the display name did).
            var platformByDevice: [String: String] = [:]
            for (siblingId, siblingDeviceId) in entityDeviceMap {
                guard let platform = entityPlatformMap[siblingId],
                      platform != "music_assistant" else { continue }
                platformByDevice[siblingDeviceId] = platform
            }
            var friendlyNameByEntity: [String: String] = [:]
            var platformByPresentation: [String: String] = [:]
            for payload in statePayloads {
                guard let entityId = payload["entity_id"] as? String,
                      !disabledEntities.contains(entityId) else { continue }
                let attributes = payload["attributes"] as? [String: Any]
                let name = (attributes?["friendly_name"] as? String ?? entityId)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                guard !name.isEmpty else { continue }
                friendlyNameByEntity[entityId] = name
                if let platform = entityPlatformMap[entityId], platform != "music_assistant" {
                    platformByPresentation[name] = platform
                }
            }
            for (entityId, platform) in entityPlatformMap where platform == "music_assistant" {
                if let deviceId = entityDeviceMap[entityId], let resolved = platformByDevice[deviceId] {
                    entityPlatformMap[entityId] = resolved
                } else if let name = friendlyNameByEntity[entityId], let resolved = platformByPresentation[name] {
                    entityPlatformMap[entityId] = resolved
                }
            }

            var areaNames: [String: String] = [:]
            var areaOrder: [String] = []
            for area in areas {
                guard let areaId = area["area_id"] as? String else { continue }
                areaNames[areaId] = (area["name"] as? String) ?? areaId
                areaOrder.append(areaId)
            }

            var accessoriesByArea: [String: [SmartAccessory]] = [:]
            var newStates: [String: LightUIState] = [:]
            var cachedStates: [String: CasaGlowHomeSnapshot.AccessoryState] = [:]
            var climateSensors: [String: ClimateSensorReading] = [:]
            var auxiliaryReadings: [String: DeviceAuxiliaryReading] = [:]
            var securityActivityMetadata: [String: SecurityActivityMetadata] = [:]
            var mediaControlsByDevice: [String: [MediaDeviceControl]] = [:]
            var mediaControlsByPresentation: [String: [MediaDeviceControl]] = [:]
            var mediaDeviceControls: [String: [MediaDeviceControl]] = [:]
            var mediaControlOwnerMap: [String: String] = [:]

            // Sonos deliberately exposes device settings as sibling entities
            // (number/switch/select), not media-player attributes. Collect
            // every enabled writable control by HA device id now; the chosen
            // dashboard media entity is associated with them below.
            for payload in statePayloads {
                guard let entityId = payload["entity_id"] as? String,
                      !disabledEntities.contains(entityId),
                      entityPlatformMap[entityId] == "sonos",
                      let deviceId = entityDeviceMap[entityId],
                      let control = Self.mediaDeviceControl(from: payload)
                else { continue }
                mediaControlsByDevice[deviceId, default: []].append(control)
            }

            // Integrations such as Apple TV can expose multiple
            // `media_player` entities for the same physical device. Keep the
            // richest one so the dashboard doesn't show duplicate tiles and
            // the selected entity has the broadest source/volume controls.
            var preferredMediaEntityByDevice: [String: (id: String, features: Int)] = [:]
            var preferredMediaEntityByPresentation: [String: (id: String, score: Int)] = [:]
            var mediaAreaByPresentation: [String: String] = [:]
            var remoteEntityByPresentation: [String: String] = [:]
            var remoteEntityByDevice: [String: String] = [:]
            for payload in statePayloads {
                guard let entityId = payload["entity_id"] as? String,
                      entityId.hasPrefix("remote."),
                      !disabledEntities.contains(entityId) else { continue }
                let remoteState = (payload["state"] as? String)?.lowercased()
                guard remoteState != "unavailable", remoteState != "unknown" else { continue }
                let attributes = payload["attributes"] as? [String: Any]
                let name = (attributes?["friendly_name"] as? String ?? entityId)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                remoteEntityByPresentation[name] = entityId
                if let deviceId = entityDeviceMap[entityId] {
                    remoteEntityByDevice[deviceId] = entityId
                }
                // Tracked under its own entity id (not folded into the
                // paired media_player's own state) so `isDeviceOff`-style
                // checks can read the REMOTE's own on/off — some
                // integrations (Music Assistant wrapping an Android TV
                // Remote player, for one real case) leave the
                // media_player's own `state` on something like "idle"
                // regardless of whether the physical device is on, while
                // the remote entity it's paired with still accurately
                // reports "off".
                newStates[entityId] = LightUIState(state: remoteState)
            }
            for payload in statePayloads {
                guard let entityId = payload["entity_id"] as? String,
                      entityId.hasPrefix("media_player."),
                      !disabledEntities.contains(entityId) else { continue }
                let attributes = payload["attributes"] as? [String: Any]
                let features = Int(Self.number(attributes?["supported_features"]) ?? 0)
                if let deviceId = entityDeviceMap[entityId],
                   features > (preferredMediaEntityByDevice[deviceId]?.features ?? -1) {
                    preferredMediaEntityByDevice[deviceId] = (entityId, features)
                }

                let name = (attributes?["friendly_name"] as? String ?? entityId)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                // A Music Assistant proxy can be selected as the richer
                // presentation entity while the physical Sonos integration
                // owns the EQ/mode siblings. Bridge those duplicate
                // friendly-name presentations so the controls follow the
                // speaker tile instead of disappearing with the proxy.
                if let deviceId = entityDeviceMap[entityId],
                   let controls = mediaControlsByDevice[deviceId],
                   !controls.isEmpty {
                    mediaControlsByPresentation[name] = controls
                }
                if let areaId = entityAreaMap[entityId] {
                    mediaAreaByPresentation[name] = areaId
                }
                let sourceCount = (attributes?["source_list"] as? [Any])?.count ?? 0
                let score = features.nonzeroBitCount * 1_000
                    + sourceCount * 10
                    + (attributes?["volume_level"] != nil ? 5 : 0)
                    + (attributes?["entity_picture"] != nil ? 1 : 0)
                if score > (preferredMediaEntityByPresentation[name]?.score ?? -1) {
                    preferredMediaEntityByPresentation[name] = (entityId, score)
                }
            }

            for payload in statePayloads {
                guard let entityId = payload["entity_id"] as? String,
                      !disabledEntities.contains(entityId) else { continue }

                let attributes = payload["attributes"] as? [String: Any]

                if let item = Self.securityActivityMetadata(
                    entityId: entityId,
                    attributes: attributes,
                    registryIcon: entityIconMap[entityId],
                    platform: entityPlatformMap[entityId]
                ) {
                    securityActivityMetadata[entityId] = item
                }

                // Runs for EVERY entity, independent of the climate/
                // accessory branches below — a battery or illuminance
                // sensor is neither, and would otherwise just fall
                // through the `continue`s below and be dropped entirely,
                // the way it always was before `sensorSettingsSheet`
                // needed to show it.
                if let auxiliary = Self.auxiliaryReading(
                    entityId: entityId,
                    state: payload["state"] as? String,
                    attributes: attributes
                ) {
                    auxiliaryReadings[entityId] = auxiliary
                }

                if let climateKind = Self.climateSensorKind(forEntityId: entityId, attributes: attributes),
                   entityCategoryMap[entityId] == nil {
                    // Home Assistant tags device-internal sensors (CPU/
                    // battery temperature, signal strength, etc.) with
                    // `entity_category: "diagnostic"` specifically to
                    // distinguish them from primary, user-facing sensors —
                    // without this check a device's own internal temp probe
                    // (which legitimately has device_class: "temperature")
                    // would blow out the room-ambient aggregate range with
                    // a reading that was never about room temperature.
                    let roomName = entityAreaMap[entityId].flatMap { areaNames[$0] }
                    if let value = Self.climateValue(
                        from: payload["state"] as? String,
                        kind: climateKind,
                        unit: attributes?["unit_of_measurement"] as? String
                    ) {
                        let friendlyName = attributes?["friendly_name"] as? String ?? entityId
                        let iconSlug = MDIIconRegistry.slug(from: attributes?["icon"] as? String)
                            ?? MDIIconRegistry.slug(from: entityIconMap[entityId])
                            ?? (climateKind == .temperature ? "thermometer" : "water-percent")
                        climateSensors[entityId] = ClimateSensorReading(
                            id: entityId,
                            kind: climateKind,
                            fallbackName: friendlyName,
                            room: roomName,
                            value: value,
                            symbol: iconSlug,
                            batteryPercent: Self.batteryPercent(from: attributes)
                        )
                    }
                    continue
                }

                guard let kind = Self.supportedKind(forEntityId: entityId) else { continue }

                if kind == .mediaPlayer,
                   let deviceId = entityDeviceMap[entityId],
                   preferredMediaEntityByDevice[deviceId]?.id != entityId {
                    continue
                }
                if kind == .mediaPlayer {
                    let presentationKey = (attributes?["friendly_name"] as? String ?? entityId)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .lowercased()
                    if preferredMediaEntityByPresentation[presentationKey]?.id != entityId {
                        continue
                    }
                }

                // Every other kind requires a real HA area — dropping an
                // unassigned light/fan is correct, since the dashboard is
                // organized by room. An alarm panel is different: it
                // represents the whole home, not one room, so installs
                // routinely leave it unassigned to any area at all, and
                // requiring one the same way silently dropped it from the
                // dashboard entirely. Falls back to a synthetic "Security"
                // bucket only when `.security` AND genuinely unassigned —
                // an assigned area is still honored normally.
                let mediaPresentationKey = (attributes?["friendly_name"] as? String ?? entityId)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                let resolvedAreaId = entityAreaMap[entityId]
                    ?? (kind == .mediaPlayer
                        ? mediaAreaByPresentation[mediaPresentationKey]
                        : nil)
                let resolvedAreaName = resolvedAreaId.flatMap { areaNames[$0] }
                let areaId: String
                let areaName: String
                if let resolvedAreaId, let resolvedAreaName {
                    areaId = resolvedAreaId
                    areaName = resolvedAreaName
                } else if kind == .security {
                    areaId = Self.unassignedSecurityAreaId
                    areaName = "Security"
                } else {
                    continue
                }

                guard !Self.isGroupEntity(
                    platform: entityPlatformMap[entityId],
                    attributes: attributes
                ) else { continue }

                let friendlyName = attributes?["friendly_name"] as? String ?? entityId
                let iconSlug = MDIIconRegistry.slug(from: attributes?["icon"] as? String)
                    ?? MDIIconRegistry.slug(from: entityIconMap[entityId])
                    ?? Self.fallbackSymbol(for: kind, attributes: attributes)

                let accessory = SmartAccessory(
                    id: entityId,
                    fallbackName: friendlyName,
                    room: areaName,
                    symbol: iconSlug,
                    kind: kind
                )
                accessoriesByArea[areaId, default: []].append(accessory)
                if areaId == Self.unassignedSecurityAreaId, !areaOrder.contains(areaId) {
                    areaNames[areaId] = areaName
                    areaOrder.append(areaId)
                }

                var builtState = Self.buildState(from: payload)
                if kind == .mediaPlayer {
                    let deviceId = entityDeviceMap[entityId]
                    builtState.mediaRemoteEntityId = deviceId
                        .flatMap { remoteEntityByDevice[$0] }
                        ?? remoteEntityByPresentation[
                            friendlyName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        ]
                    let controls = deviceId.flatMap { mediaControlsByDevice[$0] }
                        ?? mediaControlsByPresentation[mediaPresentationKey]
                    if let controls, !controls.isEmpty {
                        let sorted = controls.sorted {
                            if $0.group.rawValue != $1.group.rawValue {
                                return $0.group.rawValue < $1.group.rawValue
                            }
                            return $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
                        }
                        mediaDeviceControls[entityId] = sorted
                        for control in sorted {
                            mediaControlOwnerMap[control.id] = entityId
                        }
                    }
                }
                newStates[entityId] = builtState
                cachedStates[entityId] = Self.cachedState(
                    from: builtState,
                    attributes: attributes
                )
            }

            let resultZones: [HAZone] = areaOrder.compactMap { areaId in
                guard let accessories = accessoriesByArea[areaId], !accessories.isEmpty else {
                    return nil
                }
                let sorted = accessories.sorted {
                    $0.fallbackName.localizedCaseInsensitiveCompare($1.fallbackName) == .orderedAscending
                }
                return HAZone(id: areaId, name: areaNames[areaId] ?? areaId, accessories: sorted)
            }

            let slugs = Set(resultZones.flatMap { $0.accessories.map(\.symbol) })
            let ids = resultZones.reduce(into: Set<String>()) { $0.formUnion($1.accessories.map(\.id)) }

            // Complete the expensive font registration, glyph extraction,
            // and normal tile-size transforms on this background executor
            // before `zones` is published and SwiftUI creates the grid.
            MDIIconRegistry.prewarm(
                slugs: slugs,
                sizes: [CGSize(width: 21, height: 21)]
            )

            let cachedZones = resultZones.map { zone in
                CasaGlowHomeSnapshot.Zone(
                    id: zone.id,
                    name: zone.name,
                    accessories: zone.accessories.map { accessory in
                        CasaGlowHomeSnapshot.Accessory(
                            id: accessory.id,
                            fallbackName: accessory.fallbackName,
                            room: accessory.room,
                            symbol: accessory.symbol,
                            kind: Self.cachedKind(accessory.kind)
                        )
                    }
                )
            }
            let snapshot = CasaGlowHomeSnapshot(
                zones: cachedZones,
                states: cachedStates
            )

            return (resultZones, newStates, ids, snapshot, climateSensors, entityDeviceMap, auxiliaryReadings, deviceInfoMap, entityPlatformMap, securityActivityMetadata, mediaDeviceControls, mediaControlOwnerMap)
        }.value

        return LiveHomeLoad(
            content: HomeContent(
                zones: result.zones,
                states: result.states,
                accessoryIDs: result.allIds,
                climateSensors: result.climateSensors,
                entityDeviceMap: result.entityDeviceMap,
                auxiliaryReadings: result.auxiliaryReadings,
                deviceInfoMap: result.deviceInfoMap,
                entityPlatformMap: result.entityPlatformMap,
                mediaDeviceControls: result.mediaDeviceControls,
                mediaControlOwnerMap: result.mediaControlOwnerMap,
                securityActivityMetadata: result.securityActivityMetadata
            ),
            snapshot: result.snapshot
        )
    }

    private func publish(zones: [HAZone], states: [String: LightUIState]) {
        let ids = zones.reduce(into: Set<String>()) {
            $0.formUnion($1.accessories.map(\.id))
        }
        // Carry the existing readings forward — omitting `climateSensors`
        // here silently reset it to `[:]` on every publish, wiping the
        // Climate screen's temperature/humidity dials the moment any state
        // event landed after the initial load. Same reasoning for
        // `entityDeviceMap`/`auxiliaryReadings`/`deviceInfoMap`/
        // `entityPlatformMap`.
        content = HomeContent(
            zones: zones,
            states: states,
            accessoryIDs: ids,
            climateSensors: content.climateSensors,
            entityDeviceMap: content.entityDeviceMap,
            auxiliaryReadings: content.auxiliaryReadings,
            deviceInfoMap: content.deviceInfoMap,
            entityPlatformMap: content.entityPlatformMap,
            mediaDeviceControls: content.mediaDeviceControls,
            mediaControlOwnerMap: content.mediaControlOwnerMap,
            securityActivityMetadata: content.securityActivityMetadata
        )
    }

    /// A user can operate the locally restored dashboard before HA's initial
    /// `get_states` response arrives. That response is a point-in-time
    /// snapshot and may predate the just-sent service call, so publishing it
    /// verbatim would visibly undo the user's tap until the later state event.
    private func preservingOptimisticEdits(in liveContent: HomeContent) -> HomeContent {
        let now = Date()
        ignoreRemoteStateUntil = ignoreRemoteStateUntil.filter { $0.value > now }
        ignoreRemoteColorUntil = ignoreRemoteColorUntil.filter { $0.value > now }

        var resolved = liveContent
        let optimisticIDs = Set(ignoreRemoteStateUntil.keys)
            .union(ignoreRemoteColorUntil.keys)

        for entityID in optimisticIDs {
            guard let local = content.states[entityID],
                  var incoming = resolved.states[entityID] else {
                continue
            }

            if ignoreRemoteStateUntil[entityID] != nil {
                incoming.state = local.state
                incoming.brightnessPercent = local.brightnessPercent
            }
            if ignoreRemoteColorUntil[entityID] != nil {
                incoming.color = local.color
                incoming.colorTemperatureMired = local.colorTemperatureMired
                incoming.tempFraction = local.tempFraction
                incoming.colorTemperatureKelvin = local.colorTemperatureKelvin
            }
            resolved.states[entityID] = incoming
        }
        return resolved
    }

    /// Synthetic area id for a `.security` accessory HA hasn't assigned to
    /// any real area — see its use in the entity-ingest loop.
    private nonisolated static let unassignedSecurityAreaId = "__security__"

    /// Which domains populate the dashboard, and what `Kind` each becomes.
    private nonisolated static func supportedKind(forEntityId entityId: String) -> SmartAccessory.Kind? {
        if entityId.hasPrefix("light.") { return .light }
        if entityId.hasPrefix("fan.") { return .fan }
        if entityId.hasPrefix("media_player.") { return .mediaPlayer }
        if entityId.hasPrefix("alarm_control_panel.") { return .security }
        return nil
    }

    private nonisolated static func fallbackSymbol(
        for kind: SmartAccessory.Kind,
        attributes: [String: Any]?
    ) -> String {
        guard kind == .mediaPlayer else { return kind.fallbackSymbol }
        switch attributes?["device_class"] as? String {
        case "speaker": return "speaker"
        case "receiver": return "audio-video"
        case "tv": return "television-classic"
        default: return "television"
        }
    }

    /// Classifies an entity as a device-level "extra attribute" — battery
    /// percentage, ambient light — for `auxiliaryReadings(forDeviceOf:)`
    /// to surface as a sibling of whatever entity is actually open in
    /// `sensorSettingsSheet`. Deliberately does NOT include motion/
    /// occupancy: unlike battery or illuminance (genuine device-level
    /// ambient stats that make sense no matter which of a device's
    /// entities you're looking at), "is there motion right now" is its
    /// own distinct sensing capability — showing "Active: No" while
    /// looking at that SAME device's unrelated temperature reading read
    /// as if the temperature sensor itself had gone inactive, which is
    /// wrong and confusing rather than just cross-referenced. Scoped to a
    /// curated set rather than fully generic over every `device_class`,
    /// which would risk surfacing internal/diagnostic noise no one asked
    /// for.
    private nonisolated static func auxiliaryReading(
        entityId: String,
        state: String?,
        attributes: [String: Any]?
    ) -> DeviceAuxiliaryReading? {
        guard let state, entityId.hasPrefix("sensor.") else { return nil }
        switch attributes?["device_class"] as? String {
        case "battery":
            guard let value = Double(state) else { return nil }
            return DeviceAuxiliaryReading(label: "Battery Level", value: "\(Int(value.rounded()))%")
        case "illuminance":
            guard let value = Double(state) else { return nil }
            return DeviceAuxiliaryReading(label: "Illuminance", value: "\(Int(value.rounded())) lx")
        default:
            return nil
        }
    }

    /// Admits `sensor.*` entities as climate readings, primarily by
    /// `device_class`. `unit_of_measurement` is only consulted as a fallback
    /// when `device_class` is entirely absent — an *explicit* non-matching
    /// device_class (e.g. `"battery"` on a `%`-unit sensor) must never fall
    /// through to the unit guess, or every battery/signal-strength sensor in
    /// a typical install would get misread as a humidity reading.
    private nonisolated static func climateSensorKind(
        forEntityId entityId: String,
        attributes: [String: Any]?
    ) -> ClimateSensorReading.Kind? {
        guard entityId.hasPrefix("sensor.") else { return nil }
        switch attributes?["device_class"] as? String {
        case "temperature": return .temperature
        case "humidity": return .humidity
        case .some: return nil
        case .none: break
        }
        switch attributes?["unit_of_measurement"] as? String {
        case "°C", "°F": return .temperature
        // No `%` → humidity fallback, deliberately: percent is the unit of
        // half a typical install's misc sensors (uptime ratios, disk/memory
        // use, battery, grid fossil-fuel share...), and a live HA dump
        // showed exactly those flooding in as fake "humidity" readings.
        // Real humidity sensors carry `device_class: "humidity"` (matched
        // above); a %-unit sensor without it is near-certainly not one.
        default: return nil
        }
    }

    /// A generous room-ambient bound — freezer to sauna — not a strict
    /// comfort range. Its only job is excluding device-internal readings
    /// (CPU/battery/appliance temperature) that legitimately carry
    /// `device_class: "temperature"` without HA tagging them
    /// `entity_category: "diagnostic"` (that tag is inconsistently applied
    /// across integrations, so it alone isn't a reliable filter — a 60°C+
    /// reading is effectively never a livable space's ambient air
    /// temperature, so it's a safe, defensible cutoff regardless of why the
    /// sensor lacks the diagnostic tag).
    private nonisolated static let plausibleTemperatureCelsius: ClosedRange<Double> = -30...55

    /// Parses a raw sensor state string into a normalized reading: Celsius
    /// for temperature (Fahrenheit sensors are converted so the aggregate
    /// range/pill is never a mix of units), 0-100 as-is for humidity.
    /// "unavailable"/"unknown" states fail the `Double(...)` parse and are
    /// naturally dropped — no separate state-string check needed.
    private nonisolated static func climateValue(
        from stateString: String?,
        kind: ClimateSensorReading.Kind,
        unit: String?
    ) -> Double? {
        guard let stateString, let raw = Double(stateString) else { return nil }
        guard kind == .temperature else { return raw }
        let celsius = unit == "°F" ? (raw - 32) * 5 / 9 : raw
        return plausibleTemperatureCelsius.contains(celsius) ? celsius : nil
    }

    /// `battery_level`/`battery` — the two attribute names HA integrations
    /// commonly report a device's own battery percentage under (Hue and
    /// most Zigbee integrations use `battery_level`; a few use plain
    /// `battery`). `nil` when neither is present, which most sensors
    /// won't have — this is deliberately generic rather than Hue-specific.
    private nonisolated static func batteryPercent(from attributes: [String: Any]?) -> Int? {
        if let level = attributes?["battery_level"] as? Int { return level }
        if let level = attributes?["battery_level"] as? Double { return Int(level.rounded()) }
        if let level = attributes?["battery"] as? Int { return level }
        if let level = attributes?["battery"] as? Double { return Int(level.rounded()) }
        return nil
    }

    /// Detects light-group entities (e.g. a Hue Room/Zone's combined light,
    /// or an HA "Light Group" helper) so they're excluded from zones — only
    /// individually controllable lights should populate the dashboard.
    private nonisolated static func isGroupEntity(platform: String?, attributes: [String: Any]?) -> Bool {
        if platform == "group" { return true }
        if let isHueGroup = attributes?["is_hue_group"] as? Bool, isHueGroup { return true }
        if let members = attributes?["entity_id"] as? [Any], !members.isEmpty { return true }
        return false
    }

    /// Arms or disarms an `alarm_control_panel` (`.security`) accessory.
    /// `target` is the arm mode's own HA state name ("armed_home"/
    /// "armed_away"/"armed_night") or "disarmed"; `code` is only sent when
    /// the caller actually collected one — the detail screen decides
    /// whether to prompt for it at all based on
    /// `alarmRequiresCodeToArm`/`alarmRequiresCodeToDisarm`, so a wrong or
    /// missing code here just means HA itself rejects the call (the
    /// optimistic update below then rolls back), never a silent bypass.
    /// Returns whether the call actually succeeded — the keypad needs
    /// this to tell a wrong code apart from one HA accepted, rather than
    /// dismissing itself unconditionally and leaving a silently-reverted
    /// optimistic update as the only (easy to miss) sign anything failed.
    @discardableResult
    func setAlarmState(_ accessory: SmartAccessory, target: String, code: String? = nil) async -> Bool {
        let previous = states[accessory.id] ?? LightUIState()

        var optimistic = previous
        // Real Alarmo/HA arm actions pass through "arming" (an exit-delay
        // countdown) before settling into the target armed state — jumping
        // straight to the target here, as a light toggle would, hid that
        // delay entirely and made every arm look instant. Disarm has no
        // such delay in HA's own model, so it's safe to reflect immediately.
        optimistic.alarmMode = target == "disarmed" ? "disarmed" : "arming"
        optimistic.state = target == "disarmed" ? "off" : "on"
        contentChangedAfterSnapshotRestore = true
        content.states[accessory.id] = optimistic
        // Deliberately no `ignoreRemoteStateUntil` suppression window here
        // (unlike `toggle`/others below) — the whole point of the pending/
        // arming feedback (`alarmStatusLabel`, `alarmModePill`'s teal fill)
        // is to track HA's own live transitional state, so its pushes need
        // to land immediately rather than being held back for a fixed delay.

        let service: String
        switch target {
        case "armed_home": service = "alarm_arm_home"
        case "armed_away": service = "alarm_arm_away"
        case "armed_night": service = "alarm_arm_night"
        default: service = "alarm_disarm"
        }

        do {
            let changed = try await api.callLightService(
                entityId: accessory.id,
                domain: accessory.domain,
                service: service,
                data: code.map { ["code": $0] } ?? [:]
            )
            guard changed else {
                // HTTP accepted the call, but nothing actually changed —
                // Alarmo declining a wrong code looks exactly like this,
                // not like a thrown error, so this needs the same
                // rollback a thrown error gets, just without treating it
                // as a connectivity problem.
                content.states[accessory.id] = previous
                return false
            }
            return true
        } catch {
            content.states[accessory.id] = previous
            connectionState = .offline(error.localizedDescription)
            return false
        }
    }

    func toggle(_ accessory: SmartAccessory) async {
        if accessory.kind == .mediaPlayer {
            await mediaPlayPause(accessory)
            return
        }
        if let group = groupDefinition(for: accessory.id) {
            let memberIDs = group.memberIDs.filter { content.states[$0] != nil }
            guard !memberIDs.isEmpty else { return }
            let previous = Dictionary(
                uniqueKeysWithValues: memberIDs.compactMap { id in
                    content.states[id].map { (id, $0) }
                }
            )
            let nextState = state(for: accessory).state == "on" ? "off" : "on"
            let ignoreUntil = Date().addingTimeInterval(0.65)
            for id in memberIDs {
                guard var optimistic = content.states[id] else { continue }
                optimistic.state = nextState
                if nextState == "on", optimistic.supportsBrightness,
                   (optimistic.brightnessPercent ?? 0) == 0 {
                    optimistic.brightnessPercent = 100
                }
                ignoreRemoteStateUntil[id] = ignoreUntil
                content.states[id] = optimistic
            }
            contentChangedAfterSnapshotRestore = true
            do {
                _ = try await api.callLightService(
                    entityIds: memberIDs,
                    domain: "light",
                    service: nextState == "on" ? "turn_on" : "turn_off"
                )
            } catch {
                for (id, oldState) in previous { content.states[id] = oldState }
                connectionState = .offline(error.localizedDescription)
            }
            return
        }
        let previous = states[accessory.id] ?? LightUIState()
        let nextState = previous.state == "on" ? "off" : "on"

        var optimistic = previous
        optimistic.state = nextState
        if nextState == "on", optimistic.supportsBrightness,
           (optimistic.brightnessPercent ?? 0) == 0 {
            optimistic.brightnessPercent = 100
        }

        ignoreRemoteStateUntil[accessory.id] = Date().addingTimeInterval(0.65)
        contentChangedAfterSnapshotRestore = true
        content.states[accessory.id] = optimistic

        do {
            try await api.callLightService(
                entityId: accessory.id,
                domain: accessory.domain,
                service: nextState == "on" ? "turn_on" : "turn_off"
            )
        } catch {
            content.states[accessory.id] = previous
            connectionState = .offline(error.localizedDescription)
        }
    }

    func mediaPlayPause(_ accessory: SmartAccessory) async {
        let previous = states[accessory.id] ?? LightUIState()
        let wasPlaying = previous.state == "playing"
        let supportsPlay = previous.supportsMediaFeature(LightUIState.MediaFeature.play)
        let supportsPause = previous.supportsMediaFeature(LightUIState.MediaFeature.pause)
        guard wasPlaying ? supportsPause : supportsPlay else { return }

        var optimistic = previous
        optimistic.state = wasPlaying ? "paused" : "playing"
        // Media integrations publish their authoritative state quickly. Do
        // not suppress that event the way light toggles do: Sonos often sends
        // exactly one immediate update, and dropping it leaves the button in
        // the optimistic state indefinitely.
        ignoreRemoteStateUntil[accessory.id] = nil
        contentChangedAfterSnapshotRestore = true
        content.states[accessory.id] = optimistic

        do {
            // Send an explicit intent instead of a toggle. A toggle can race
            // a delayed Sonos state update (or be interpreted from an idle
            // state differently by individual integrations), while these
            // services remain correct even if the displayed state is a beat
            // behind the player.
            let service = wasPlaying ? "media_pause" : "media_play"
            try await api.callLightService(
                entityId: accessory.id,
                domain: "media_player",
                service: service
            )

            // Some Sonos setups deliver UPnP state changes late (or poll
            // instead of push). Re-read the entity after the command so the
            // glyph always reflects the device, not a stale optimistic guess.
            try? await Task.sleep(nanoseconds: 280_000_000)
            if let payload = try? await api.fetchState(for: accessory.id) {
                var authoritative = Self.buildState(from: payload)
                authoritative.mediaRemoteEntityId = previous.mediaRemoteEntityId
                contentChangedAfterSnapshotRestore = true
                content.states[accessory.id] = authoritative
            }
        } catch {
            content.states[accessory.id] = previous
            connectionState = .offline(error.localizedDescription)
        }
    }

    func mediaPrevious(_ accessory: SmartAccessory) async {
        await callMediaService("media_previous_track", for: accessory)
    }

    func mediaNext(_ accessory: SmartAccessory) async {
        await callMediaService("media_next_track", for: accessory)
    }

    /// Shared by the Apple TV remote sheet's power button and the
    /// transport row's inline power button (Android TV/"Google TV").
    /// Prefers the paired `remote.*` entity's own `turn_on`/`turn_off`
    /// when there is one: those are base `RemoteEntity` services every
    /// remote platform implements unconditionally, unlike
    /// `media_player.turn_on`/`turn_off`, which only work when the
    /// integration actually sets the `TURN_ON`/`TURN_OFF` feature bit —
    /// a bit that turned out NOT to be reliably reported for a real
    /// Android TV Remote-integration device even though the underlying
    /// service works fine on its `remote.*` entity. Falls back to the
    /// media_player service only for a player with no remote entity at
    /// all (Sonos, say), where that bit is the only signal available.
    func mediaTogglePower(_ accessory: SmartAccessory) async {
        let previous = states[accessory.id] ?? LightUIState()
        // Same preference as the dashboard's own `isDeviceOff` check —
        // the paired remote's own state over the media_player's, since
        // an aggregator-wrapped player's own state can stay "idle"
        // regardless of real power.
        let powerState = previous.mediaRemoteEntityId.flatMap { states[$0]?.state } ?? previous.state
        let isOff = powerState == "off" || powerState == "standby" || powerState == "unavailable"
        let service = isOff ? "turn_on" : "turn_off"

        if let remoteEntityId = previous.mediaRemoteEntityId {
            do {
                try await api.callLightService(entityId: remoteEntityId, domain: "remote", service: service)
            } catch {
                connectionState = .offline(error.localizedDescription)
            }
            return
        }

        let feature = isOff ? LightUIState.MediaFeature.turnOn : LightUIState.MediaFeature.turnOff
        guard previous.supportsMediaFeature(feature) else { return }
        await callMediaService(service, for: accessory)
    }

    func setMediaVolume(_ volume: Double, for accessory: SmartAccessory) async {
        let clamped = min(max(volume, 0), 1)
        let previous = states[accessory.id] ?? LightUIState()
        var optimistic = previous
        optimistic.mediaVolume = clamped
        contentChangedAfterSnapshotRestore = true
        content.states[accessory.id] = optimistic

        do {
            try await api.callLightService(
                entityId: accessory.id,
                domain: "media_player",
                service: "volume_set",
                data: ["volume_level": clamped]
            )
        } catch {
            content.states[accessory.id] = previous
            connectionState = .offline(error.localizedDescription)
        }
    }

    func toggleMediaMute(_ accessory: SmartAccessory) async {
        let previous = states[accessory.id] ?? LightUIState()
        var optimistic = previous
        optimistic.mediaIsMuted.toggle()
        contentChangedAfterSnapshotRestore = true
        content.states[accessory.id] = optimistic

        do {
            try await api.callLightService(
                entityId: accessory.id,
                domain: "media_player",
                service: "volume_mute",
                data: ["is_volume_muted": optimistic.mediaIsMuted]
            )
        } catch {
            content.states[accessory.id] = previous
            connectionState = .offline(error.localizedDescription)
        }
    }

    func selectMediaSource(_ source: String, for accessory: SmartAccessory) async {
        let previous = states[accessory.id] ?? LightUIState()
        var optimistic = previous
        optimistic.mediaSource = source
        optimistic.mediaAppName = source
        contentChangedAfterSnapshotRestore = true
        content.states[accessory.id] = optimistic

        do {
            try await api.callLightService(
                entityId: accessory.id,
                domain: "media_player",
                service: "select_source",
                data: ["source": source]
            )
        } catch {
            content.states[accessory.id] = previous
            connectionState = .offline(error.localizedDescription)
        }
    }

    func setMediaShuffle(_ enabled: Bool, for accessory: SmartAccessory) async {
        let previous = states[accessory.id] ?? LightUIState()
        var optimistic = previous
        optimistic.mediaShuffle = enabled
        content.states[accessory.id] = optimistic
        do {
            try await api.callLightService(
                entityId: accessory.id,
                domain: "media_player",
                service: "shuffle_set",
                data: ["shuffle": enabled]
            )
        } catch {
            content.states[accessory.id] = previous
            connectionState = .offline(error.localizedDescription)
        }
    }

    func setMediaRepeat(_ repeatMode: String, for accessory: SmartAccessory) async {
        let previous = states[accessory.id] ?? LightUIState()
        var optimistic = previous
        optimistic.mediaRepeat = repeatMode
        content.states[accessory.id] = optimistic
        do {
            try await api.callLightService(
                entityId: accessory.id,
                domain: "media_player",
                service: "repeat_set",
                data: ["repeat": repeatMode]
            )
        } catch {
            content.states[accessory.id] = previous
            connectionState = .offline(error.localizedDescription)
        }
    }

    func setMediaNumberControl(_ value: Double, control: MediaDeviceControl, for accessory: SmartAccessory) async {
        guard case let .number(_, minimum, maximum, step) = control.kind else { return }
        let clamped = min(max(value, minimum), maximum)
        var optimistic = control
        optimistic.kind = .number(
            value: clamped,
            minimum: minimum,
            maximum: maximum,
            step: step
        )
        let previous = replaceMediaDeviceControl(optimistic, for: accessory)
        do {
            try await api.callLightService(
                entityId: control.id,
                domain: "number",
                service: "set_value",
                data: ["value": clamped]
            )
        } catch {
            if let previous { _ = replaceMediaDeviceControl(previous, for: accessory) }
            connectionState = .offline(error.localizedDescription)
        }
    }

    func setMediaToggleControl(_ isOn: Bool, control: MediaDeviceControl, for accessory: SmartAccessory) async {
        guard case .toggle = control.kind else { return }
        var optimistic = control
        optimistic.kind = .toggle(isOn: isOn)
        let previous = replaceMediaDeviceControl(optimistic, for: accessory)
        do {
            try await api.callLightService(
                entityId: control.id,
                domain: "switch",
                service: isOn ? "turn_on" : "turn_off"
            )
        } catch {
            if let previous { _ = replaceMediaDeviceControl(previous, for: accessory) }
            connectionState = .offline(error.localizedDescription)
        }
    }

    func setMediaSelectionControl(_ option: String, control: MediaDeviceControl, for accessory: SmartAccessory) async {
        guard case let .selection(_, options) = control.kind, options.contains(option) else { return }
        var optimistic = control
        optimistic.kind = .selection(value: option, options: options)
        let previous = replaceMediaDeviceControl(optimistic, for: accessory)
        do {
            try await api.callLightService(
                entityId: control.id,
                domain: "select",
                service: "select_option",
                data: ["option": option]
            )
        } catch {
            if let previous { _ = replaceMediaDeviceControl(previous, for: accessory) }
            connectionState = .offline(error.localizedDescription)
        }
    }

    @discardableResult
    private func replaceMediaDeviceControl(
        _ control: MediaDeviceControl,
        for accessory: SmartAccessory
    ) -> MediaDeviceControl? {
        guard var controls = content.mediaDeviceControls[accessory.id],
              let index = controls.firstIndex(where: { $0.id == control.id }) else { return nil }
        let previous = controls[index]
        controls[index] = control
        contentChangedAfterSnapshotRestore = true
        content.mediaDeviceControls[accessory.id] = controls
        return previous
    }

    func sendMediaRemoteCommand(_ command: String, for accessory: SmartAccessory) async {
        guard let remoteEntityId = states[accessory.id]?.mediaRemoteEntityId else { return }
        do {
            try await api.callLightService(
                entityId: remoteEntityId,
                domain: "remote",
                service: "send_command",
                data: ["command": [command]]
            )
        } catch {
            connectionState = .offline(error.localizedDescription)
        }
    }

    private func callMediaService(_ service: String, for accessory: SmartAccessory) async {
        do {
            try await api.callLightService(
                entityId: accessory.id,
                domain: "media_player",
                service: service
            )
        } catch {
            connectionState = .offline(error.localizedDescription)
        }
    }

    /// Also doubles as fan speed — `fan.turn_on` accepts the same
    /// "turn on with a percentage in one call" shape `light.turn_on` does,
    /// just under a `percentage` key instead of `brightness_pct`.
    func setBrightness(_ fraction: Double, for accessory: SmartAccessory) async {
        let clamped = min(max(fraction, 0), 1)
        let percentage = Int((clamped * 100).rounded())
        if let group = groupDefinition(for: accessory.id) {
            let memberIDs = group.memberIDs.filter { content.states[$0] != nil }
            guard !memberIDs.isEmpty else { return }
            let previous = Dictionary(
                uniqueKeysWithValues: memberIDs.compactMap { id in
                    content.states[id].map { (id, $0) }
                }
            )
            let ignoreUntil = Date().addingTimeInterval(0.8)
            for id in memberIDs {
                guard var optimistic = content.states[id] else { continue }
                optimistic.state = percentage == 0 ? "off" : "on"
                if optimistic.supportsBrightness {
                    optimistic.brightnessPercent = percentage
                }
                ignoreRemoteStateUntil[id] = ignoreUntil
                content.states[id] = optimistic
            }
            contentChangedAfterSnapshotRestore = true
            do {
                _ = try await api.callLightService(
                    entityIds: memberIDs,
                    domain: "light",
                    service: percentage == 0 ? "turn_off" : "turn_on",
                    data: percentage == 0 ? [:] : ["brightness_pct": percentage]
                )
            } catch {
                for (id, oldState) in previous { content.states[id] = oldState }
                connectionState = .offline(error.localizedDescription)
            }
            return
        }
        let previous = states[accessory.id] ?? LightUIState()

        var optimistic = previous
        optimistic.state = percentage == 0 ? "off" : "on"
        optimistic.brightnessPercent = percentage
        ignoreRemoteStateUntil[accessory.id] = Date().addingTimeInterval(0.8)

        contentChangedAfterSnapshotRestore = true
        content.states[accessory.id] = optimistic

        do {
            if percentage == 0 {
                try await api.callLightService(
                    entityId: accessory.id,
                    domain: accessory.domain,
                    service: "turn_off"
                )
            } else {
                let percentKey = accessory.domain == "fan" ? "percentage" : "brightness_pct"
                try await api.callLightService(
                    entityId: accessory.id,
                    domain: accessory.domain,
                    service: "turn_on",
                    data: [percentKey: percentage]
                )
            }
        } catch {
            content.states[accessory.id] = previous
            connectionState = .offline(error.localizedDescription)
        }
    }

    func setColor(
        _ color: Color,
        brightness: Double? = nil,
        for accessory: SmartAccessory
    ) async {
        if let group = groupDefinition(for: accessory.id) {
            let memberIDs = group.memberIDs.filter { content.states[$0]?.supportsColor == true }
            guard memberIDs.count == group.memberIDs.count else { return }
            let resolved = UIColor(color).resolvedColor(
                with: UITraitCollection(userInterfaceStyle: .dark)
            )
            var red: CGFloat = 0
            var green: CGFloat = 0
            var blue: CGFloat = 0
            var alpha: CGFloat = 0
            guard resolved.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return }
            let rgb = [red, green, blue].map {
                Int((min(max($0, 0), 1) * 255).rounded())
            }
            let brightnessPercent = brightness.map {
                Int((min(max($0, 0), 1) * 100).rounded())
            }
            let shouldTurnOff = brightnessPercent == 0
            let previous = Dictionary(
                uniqueKeysWithValues: memberIDs.compactMap { id in
                    content.states[id].map { (id, $0) }
                }
            )
            let ignoreUntil = Date().addingTimeInterval(0.9)
            for id in memberIDs {
                guard var optimistic = content.states[id] else { continue }
                optimistic.state = shouldTurnOff ? "off" : "on"
                optimistic.color = color
                if let brightnessPercent { optimistic.brightnessPercent = brightnessPercent }
                ignoreRemoteStateUntil[id] = ignoreUntil
                ignoreRemoteColorUntil[id] = ignoreUntil
                content.states[id] = optimistic
            }
            contentChangedAfterSnapshotRestore = true
            do {
                var data: [String: Any] = ["rgb_color": rgb]
                if let brightnessPercent { data["brightness_pct"] = brightnessPercent }
                _ = try await api.callLightService(
                    entityIds: memberIDs,
                    domain: "light",
                    service: shouldTurnOff ? "turn_off" : "turn_on",
                    data: shouldTurnOff ? [:] : data
                )
            } catch {
                for (id, oldState) in previous { content.states[id] = oldState }
                connectionState = .offline(error.localizedDescription)
            }
            return
        }
        let previous = states[accessory.id] ?? LightUIState()
        guard previous.supportsColor else { return }

        let resolved = UIColor(color).resolvedColor(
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
            return
        }

        let rgb = [red, green, blue].map { component in
            Int((min(max(component, 0), 1) * 255).rounded())
        }
        let brightnessPercent = brightness.map { value in
            Int((min(max(value, 0), 1) * 100).rounded())
        }
        let shouldTurnOff = brightnessPercent == 0

        var optimistic = previous
        optimistic.state = shouldTurnOff ? "off" : "on"
        optimistic.color = color
        if let brightnessPercent {
            optimistic.brightnessPercent = brightnessPercent
        } else if (optimistic.brightnessPercent ?? 0) == 0 {
            optimistic.brightnessPercent = 100
        }

        let ignoreUntil = Date().addingTimeInterval(0.9)
        ignoreRemoteStateUntil[accessory.id] = ignoreUntil
        ignoreRemoteColorUntil[accessory.id] = ignoreUntil

        withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
            contentChangedAfterSnapshotRestore = true
            content.states[accessory.id] = optimistic
        }

        do {
            if shouldTurnOff {
                try await api.callLightService(
                    entityId: accessory.id,
                    domain: "light",
                    service: "turn_off"
                )
                return
            }

            var data: [String: Any] = ["rgb_color": rgb]
            if let brightnessPercent {
                data["brightness_pct"] = brightnessPercent
            }

            try await api.callLightService(
                entityId: accessory.id,
                domain: "light",
                service: "turn_on",
                data: data
            )
        } catch {
            content.states[accessory.id] = previous
            connectionState = .offline(error.localizedDescription)
        }
    }

    func setColorTemperature(
        _ kelvin: Int,
        brightness: Double? = nil,
        for accessory: SmartAccessory
    ) async {
        if let group = groupDefinition(for: accessory.id) {
            let memberIDs = group.memberIDs.filter {
                content.states[$0]?.supportsColorTemperature == true
            }
            guard memberIDs.count == group.memberIDs.count,
                  let groupState = synthesizedState(for: group) else { return }
            let clampedKelvin = min(
                max(kelvin, groupState.minColorTemperatureKelvin),
                groupState.maxColorTemperatureKelvin
            )
            let brightnessPercent = brightness.map {
                Int((min(max($0, 0), 1) * 100).rounded())
            }
            let shouldTurnOff = brightnessPercent == 0
            let previous = Dictionary(
                uniqueKeysWithValues: memberIDs.compactMap { id in
                    content.states[id].map { (id, $0) }
                }
            )
            let ignoreUntil = Date().addingTimeInterval(0.9)
            for id in memberIDs {
                guard var optimistic = content.states[id] else { continue }
                optimistic.state = shouldTurnOff ? "off" : "on"
                optimistic.colorTemperatureKelvin = clampedKelvin
                optimistic.color = Self.colorTemperatureColor(kelvin: clampedKelvin)
                if let brightnessPercent { optimistic.brightnessPercent = brightnessPercent }
                ignoreRemoteStateUntil[id] = ignoreUntil
                ignoreRemoteColorUntil[id] = ignoreUntil
                content.states[id] = optimistic
            }
            contentChangedAfterSnapshotRestore = true
            do {
                var data: [String: Any] = ["color_temp_kelvin": clampedKelvin]
                if let brightnessPercent { data["brightness_pct"] = brightnessPercent }
                _ = try await api.callLightService(
                    entityIds: memberIDs,
                    domain: "light",
                    service: shouldTurnOff ? "turn_off" : "turn_on",
                    data: shouldTurnOff ? [:] : data
                )
            } catch {
                for (id, oldState) in previous { content.states[id] = oldState }
                connectionState = .offline(error.localizedDescription)
            }
            return
        }
        let previous = states[accessory.id] ?? LightUIState()
        guard previous.supportsColorTemperature else { return }

        let clampedKelvin = min(
            max(kelvin, previous.minColorTemperatureKelvin),
            previous.maxColorTemperatureKelvin
        )
        let brightnessPercent = brightness.map { value in
            Int((min(max(value, 0), 1) * 100).rounded())
        }
        let shouldTurnOff = brightnessPercent == 0

        var optimistic = previous
        optimistic.state = shouldTurnOff ? "off" : "on"
        optimistic.colorTemperatureKelvin = clampedKelvin
        optimistic.color = Self.colorTemperatureColor(kelvin: clampedKelvin)
        if let brightnessPercent {
            optimistic.brightnessPercent = brightnessPercent
        }

        let ignoreUntil = Date().addingTimeInterval(0.9)
        ignoreRemoteStateUntil[accessory.id] = ignoreUntil
        ignoreRemoteColorUntil[accessory.id] = ignoreUntil

        withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
            contentChangedAfterSnapshotRestore = true
            content.states[accessory.id] = optimistic
        }

        do {
            if shouldTurnOff {
                try await api.callLightService(
                    entityId: accessory.id,
                    domain: "light",
                    service: "turn_off"
                )
                return
            }

            var data: [String: Any] = ["color_temp_kelvin": clampedKelvin]
            if let brightnessPercent {
                data["brightness_pct"] = brightnessPercent
            }
            try await api.callLightService(
                entityId: accessory.id,
                domain: "light",
                service: "turn_on",
                data: data
            )
        } catch {
            content.states[accessory.id] = previous
            connectionState = .offline(error.localizedDescription)
        }
    }

    private func startWebSocket() async {
        await webSocket.connect(
            baseURLString: CasaSecrets.haBaseURLString,
            token: CasaSecrets.haToken,
            onStateChange: { [weak self] entityID, state, name, brightness, rgb, attributes in
                Task { @MainActor [weak self] in
                    guard let self else { return }

                    if var reading = self.content.climateSensors[entityID] {
                        // Unlike the value below, a name change has no
                        // "unchanged" case worth special-casing — it either
                        // differs (rename, here or from HA's own UI) or it
                        // doesn't, and this previously didn't apply it at
                        // all, so a rename never showed up here live until
                        // the next full zone reload.
                        var changed = false
                        if let name, name != reading.fallbackName {
                            reading.fallbackName = name
                            changed = true
                        }
                        // Same no-op-event dedup as the accessory path below —
                        // Home Assistant sensors also routinely republish an
                        // unchanged reading.
                        if let value = Self.climateValue(
                            from: state,
                            kind: reading.kind,
                            unit: attributes?["unit_of_measurement"] as? String
                        ), value != reading.value {
                            reading.value = value
                            changed = true
                        }
                        let battery = Self.batteryPercent(from: attributes)
                        if battery != reading.batteryPercent {
                            reading.batteryPercent = battery
                            changed = true
                        }
                        guard changed else { return }
                        withAnimation(.spring(response: 0.38, dampingFraction: 0.84)) {
                            self.contentChangedAfterSnapshotRestore = true
                            self.content.climateSensors[entityID] = reading
                        }
                        return
                    }

                    if self.content.auxiliaryReadings[entityID] != nil {
                        guard let updated = Self.auxiliaryReading(
                            entityId: entityID,
                            state: state,
                            attributes: attributes
                        ), updated != self.content.auxiliaryReadings[entityID] else { return }
                        self.contentChangedAfterSnapshotRestore = true
                        self.content.auxiliaryReadings[entityID] = updated
                        return
                    }

                    if let ownerId = self.content.mediaControlOwnerMap[entityID],
                       let updated = Self.mediaDeviceControl(
                            from: [
                                "entity_id": entityID,
                                "state": state,
                                "attributes": attributes ?? [:]
                            ]
                       ),
                       var controls = self.content.mediaDeviceControls[ownerId],
                       let index = controls.firstIndex(where: { $0.id == entityID }),
                       controls[index] != updated {
                        controls[index] = updated
                        self.contentChangedAfterSnapshotRestore = true
                        self.content.mediaDeviceControls[ownerId] = controls
                        return
                    }

                    // `remote.*` entities aren't accessories (no tile of
                    // their own), but their live on/off still needs to
                    // reach `content.states` — see the matching capture
                    // in `loadZones()` for why a paired media_player's
                    // own state isn't a reliable enough signal on its
                    // own.
                    guard self.content.accessoryIDs.contains(entityID)
                        || entityID.hasPrefix("remote.") else {
                        return
                    }

                    var current = self.states[entityID] ?? LightUIState()
                    if Date() >= (self.ignoreRemoteStateUntil[entityID] ?? .distantPast) {
                        // Same on/off normalization as `buildState` — see
                        // its comment and `LightUIState.alarmMode`.
                        if entityID.hasPrefix("alarm_control_panel.") {
                            current.alarmMode = state
                            current.state = state == "disarmed" ? "off" : "on"
                        } else {
                            current.state = state
                        }
                    }
                    if let name {
                        current.name = name
                    }
                    if let brightness, current.state == "on" {
                        current.brightnessPercent = brightness
                    }
                    if let rgb,
                       Date() >= (self.ignoreRemoteColorUntil[entityID] ?? .distantPast) {
                        current.color = Color(
                            red: rgb.0,
                            green: rgb.1,
                            blue: rgb.2
                        )
                    }
                    Self.applyCapabilities(attributes, to: &current)
                    Self.applyColorTemperature(attributes, to: &current)
                    Self.applyAlarmCapabilities(attributes, to: &current)
                    Self.applyMediaAttributes(attributes, to: &current)

                    // Home Assistant entities routinely republish a
                    // `state_changed` event that doesn't actually change any
                    // field this struct tracks (a re-broadcast of the same
                    // value, an attribute unrelated to the UI, a heartbeat).
                    // `content` is one `@Published` struct covering every
                    // accessory, so writing to it unconditionally forced a
                    // full-dashboard re-render — every tile's body, all the
                    // custom Shape/Animatable/GeometryReader work — on every
                    // single one of those no-op events, independent of
                    // anything the user was doing. On a real Home Assistant
                    // instance with several live entities this fired every
                    // couple of seconds, competing with whatever animation
                    // (e.g. a tile resize) happened to be running at the
                    // same moment and reading as an intermittent freeze.
                    guard current != self.states[entityID] else { return }

                    withAnimation(.spring(response: 0.38, dampingFraction: 0.84)) {
                        self.contentChangedAfterSnapshotRestore = true
                        self.content.states[entityID] = current
                    }
                }
            },
            onDisconnect: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.scheduleReconnect()
                }
            }
        )
    }

    private nonisolated static func buildState(from json: [String: Any]) -> LightUIState {
        var current = LightUIState()
        let rawState = json["state"] as? String ?? "unknown"
        let entityId = json["entity_id"] as? String ?? ""
        if entityId.hasPrefix("alarm_control_panel.") {
            current.alarmMode = rawState
            current.state = rawState == "disarmed" ? "off" : "on"
        } else {
            current.state = rawState
        }

        if let attributes = json["attributes"] as? [String: Any] {
            current.name = attributes["friendly_name"] as? String ?? current.name
            if let brightness = number(attributes["brightness"]) {
                current.brightnessPercent = Int((brightness / 255 * 100).rounded())
            } else if let percentage = number(attributes["percentage"]) {
                current.brightnessPercent = Int(percentage.rounded())
            }
            if let rgb = attributes["rgb_color"] as? [Any], rgb.count == 3,
               let red = number(rgb[0]),
               let green = number(rgb[1]),
               let blue = number(rgb[2]) {
                current.color = Color(
                    red: red / 255,
                    green: green / 255,
                    blue: blue / 255
                )
            }
            applyCapabilities(attributes, to: &current)
            applyColorTemperature(attributes, to: &current)
            applyAlarmCapabilities(attributes, to: &current)
            applyMediaAttributes(attributes, to: &current)
        }

        return current
    }

    /// Constructs the disk representation while the raw HA payload is already
    /// being processed off-main. This avoids a second pass of `UIColor(Color)`
    /// conversions on the main actor immediately after the grid appears.
    private nonisolated static func cachedState(
        from state: LightUIState,
        attributes: [String: Any]?
    ) -> CasaGlowHomeSnapshot.AccessoryState {
        let components: (red: Double, green: Double, blue: Double)
        if let kelvin = state.colorTemperatureKelvin {
            components = CasaGlowTemperatureScale.components(kelvin: Double(kelvin))
        } else if let rgb = attributes?["rgb_color"] as? [Any], rgb.count == 3,
                  let red = number(rgb[0]),
                  let green = number(rgb[1]),
                  let blue = number(rgb[2]) {
            components = (red / 255, green / 255, blue / 255)
        } else {
            components = (1, 1, 1)
        }

        return CasaGlowHomeSnapshot.AccessoryState(
            state: state.state,
            name: state.name,
            brightnessPercent: state.brightnessPercent,
            supportsBrightness: state.supportsBrightness,
            supportsColor: state.supportsColor,
            supportsColorTemperature: state.supportsColorTemperature,
            red: components.red,
            green: components.green,
            blue: components.blue,
            colorTemperatureMired: state.colorTemperatureMired,
            minMired: state.minMired,
            maxMired: state.maxMired,
            tempFraction: state.tempFraction,
            colorTemperatureKelvin: state.colorTemperatureKelvin,
            minColorTemperatureKelvin: state.minColorTemperatureKelvin,
            maxColorTemperatureKelvin: state.maxColorTemperatureKelvin,
            mediaSupportedFeatures: state.mediaSupportedFeatures,
            mediaTitle: state.mediaTitle,
            mediaArtist: state.mediaArtist,
            mediaAlbum: state.mediaAlbum,
            mediaArtworkPath: state.mediaArtworkPath,
            mediaAppName: state.mediaAppName,
            mediaSource: state.mediaSource,
            mediaSources: state.mediaSources,
            mediaVolume: state.mediaVolume,
            mediaIsMuted: state.mediaIsMuted,
            mediaDuration: state.mediaDuration,
            mediaPosition: state.mediaPosition,
            mediaRemoteEntityId: state.mediaRemoteEntityId,
            mediaShuffle: state.mediaShuffle,
            mediaRepeat: state.mediaRepeat
        )
    }

    private nonisolated static func cachedKind(
        _ kind: SmartAccessory.Kind
    ) -> CasaGlowHomeSnapshot.Accessory.Kind {
        switch kind {
        case .room: .room
        case .light: .light
        case .mediaLight: .mediaLight
        case .mediaPlayer: .mediaPlayer
        case .fan: .fan
        case .security: .security
        }
    }

    private nonisolated static func applyCapabilities(
        _ attributes: [String: Any]?,
        to state: inout LightUIState
    ) {
        guard let attributes else { return }

        // Fan entities have no `supported_color_modes` at all — HA instead
        // reports a `percentage` key (even 0/null) whenever the platform
        // supports variable speed, and omits it entirely for plain on/off
        // fans. Checking for the key's presence up front, before the
        // light-specific checks below, means both cases still resolve
        // correctly with no separate domain parameter needed here.
        if attributes.keys.contains("percentage") {
            state.supportsBrightness = true
            state.supportsColor = false
            state.supportsColorTemperature = false
            return
        }

        let dimmableModes: Set<String> = [
            "brightness", "color_temp", "hs", "xy", "rgb", "rgbw", "rgbww"
        ]
        let fullColorModes: Set<String> = ["hs", "xy", "rgb", "rgbw", "rgbww"]
        let modes = (attributes["supported_color_modes"] as? [Any])?
            .compactMap { $0 as? String } ?? []
        state.supportsBrightness = attributes["brightness"] != nil
            || modes.contains(where: dimmableModes.contains)
        state.supportsColor = modes.contains(where: fullColorModes.contains)
        state.supportsColorTemperature = modes.contains("color_temp")

        if let minimum = number(attributes["min_color_temp_kelvin"]) {
            state.minColorTemperatureKelvin = Int(minimum.rounded())
        } else if let maximumMired = number(attributes["max_mireds"]), maximumMired > 0 {
            state.minColorTemperatureKelvin = Int((1_000_000 / maximumMired).rounded())
        }
        if let maximum = number(attributes["max_color_temp_kelvin"]) {
            state.maxColorTemperatureKelvin = Int(maximum.rounded())
        } else if let minimumMired = number(attributes["min_mireds"]), minimumMired > 0 {
            state.maxColorTemperatureKelvin = Int((1_000_000 / minimumMired).rounded())
        }
    }

    private nonisolated static func applyColorTemperature(
        _ attributes: [String: Any]?,
        to state: inout LightUIState
    ) {
        guard let attributes else { return }
        let kelvin: Int?
        if let value = number(attributes["color_temp_kelvin"]) {
            kelvin = Int(value.rounded())
        } else if let mired = number(attributes["color_temp"]), mired > 0 {
            kelvin = Int((1_000_000 / mired).rounded())
        } else {
            kelvin = nil
        }

        if let kelvin {
            state.colorTemperatureKelvin = kelvin
            state.color = Self.colorTemperatureColor(kelvin: kelvin)
            let span = max(
                state.maxColorTemperatureKelvin - state.minColorTemperatureKelvin,
                1
            )
            state.tempFraction = Double(kelvin - state.minColorTemperatureKelvin)
                / Double(span)
        }
    }

    private nonisolated static func colorTemperatureColor(kelvin: Int) -> Color {
        CasaGlowTemperatureScale.color(kelvin: Double(kelvin))
    }

    /// `code_arm_required` is HA's own attribute name for whether arming
    /// needs a code (its platform default is `true` when the attribute is
    /// entirely absent, which is also this app's own default — see
    /// `LightUIState.alarmRequiresCodeToArm`). Disarming has no equivalent
    /// per-action attribute: whether a code exists at all for this entity
    /// is `code_format` being non-null, and if it is, HA requires it on
    /// every disarm regardless of `code_arm_required` (that attribute only
    /// ever governs arm actions).
    private nonisolated static func applyAlarmCapabilities(
        _ attributes: [String: Any]?,
        to state: inout LightUIState
    ) {
        guard let attributes else { return }
        let hasCode = (attributes["code_format"] as? String) != nil
        state.alarmRequiresCodeToDisarm = hasCode
        state.alarmRequiresCodeToArm = hasCode
            && (attributes["code_arm_required"] as? Bool ?? true)
    }

    private nonisolated static func applyMediaAttributes(
        _ attributes: [String: Any]?,
        to state: inout LightUIState
    ) {
        guard let attributes else { return }
        state.mediaSupportedFeatures = Int(number(attributes["supported_features"]) ?? 0)
        state.mediaTitle = attributes["media_title"] as? String
        state.mediaArtist = attributes["media_artist"] as? String
        state.mediaAlbum = attributes["media_album_name"] as? String
        state.mediaArtworkPath = attributes["entity_picture"] as? String
        state.mediaAppName = attributes["app_name"] as? String
        state.mediaSource = attributes["source"] as? String
        state.mediaSources = (attributes["source_list"] as? [Any])?
            .compactMap { $0 as? String } ?? []
        state.mediaVolume = number(attributes["volume_level"])
        state.mediaIsMuted = attributes["is_volume_muted"] as? Bool ?? false
        state.mediaDuration = number(attributes["media_duration"])
        state.mediaPosition = number(attributes["media_position"])
        state.mediaShuffle = attributes["shuffle"] as? Bool
        state.mediaRepeat = attributes["repeat"] as? String
    }

    private nonisolated static func mediaDeviceControl(
        from payload: [String: Any]
    ) -> MediaDeviceControl? {
        guard let entityId = payload["entity_id"] as? String,
              let rawState = payload["state"] as? String,
              rawState != "unknown", rawState != "unavailable"
        else { return nil }

        let attributes = payload["attributes"] as? [String: Any] ?? [:]
        let domain = String(entityId.split(separator: ".", maxSplits: 1).first ?? "")
        let objectId = String(entityId.split(separator: ".", maxSplits: 1).last ?? "")
        var title = attributes["friendly_name"] as? String
            ?? objectId.replacingOccurrences(of: "_", with: " ").capitalized
        if title.lowercased().hasPrefix("sonos ") {
            title.removeFirst("Sonos ".count)
        }

        let searchable = (objectId + " " + title).lowercased()
        let group: MediaDeviceControl.Group
        if searchable.contains("bass") || searchable.contains("treble")
            || searchable.contains("balance") || searchable.contains("loudness") {
            group = .equalizer
        } else if searchable.contains("touch control") || searchable.contains("status light") {
            group = .device
        } else if domain == "number" {
            group = .homeTheater
        } else {
            group = .modes
        }

        let symbol: String
        if searchable.contains("bass") { symbol = "speaker.wave.1.fill" }
        else if searchable.contains("treble") { symbol = "speaker.wave.3.fill" }
        else if searchable.contains("balance") { symbol = "scale.3d" }
        else if searchable.contains("night") { symbol = "moon.stars.fill" }
        else if searchable.contains("speech") || searchable.contains("dialog") { symbol = "person.wave.2.fill" }
        else if searchable.contains("surround") { symbol = "hifispeaker.2.fill" }
        else if searchable.contains("sub") { symbol = "speaker.wave.2.bubble.left.fill" }
        else if searchable.contains("crossfade") { symbol = "arrow.trianglehead.2.clockwise.rotate.90" }
        else if searchable.contains("touch") { symbol = "hand.tap.fill" }
        else if searchable.contains("light") { symbol = "lightbulb.fill" }
        else { symbol = "waveform" }

        let kind: MediaDeviceControl.Kind
        switch domain {
        case "number":
            guard let value = Double(rawState),
                  let minimum = number(attributes["min"]),
                  let maximum = number(attributes["max"]) else { return nil }
            kind = .number(
                value: value,
                minimum: minimum,
                maximum: maximum,
                step: max(number(attributes["step"]) ?? 1, 0.01)
            )
        case "switch":
            kind = .toggle(isOn: rawState == "on")
        case "select":
            let options = (attributes["options"] as? [Any])?.compactMap { $0 as? String } ?? []
            guard !options.isEmpty else { return nil }
            kind = .selection(value: rawState, options: options)
        default:
            return nil
        }

        return MediaDeviceControl(
            id: entityId,
            title: title,
            symbol: symbol,
            group: group,
            kind: kind
        )
    }

    private nonisolated static func securityActivityMetadata(
        entityId: String,
        attributes: [String: Any]?,
        registryIcon: String?,
        platform: String?
    ) -> SecurityActivityMetadata? {
        let domain = String(entityId.split(separator: ".", maxSplits: 1).first ?? "")
        let deviceClass = attributes?["device_class"] as? String
        let relevantBinarySensorClasses: Set<String> = [
            "door", "window", "opening", "garage_door", "lock"
        ]

        guard platform != "group", platform != "template",
              (domain == "alarm_control_panel"
                || domain == "lock"
                || (domain == "binary_sensor" && deviceClass.map(relevantBinarySensorClasses.contains) == true))
        else { return nil }

        let fallbackSymbol: String
        switch (domain, deviceClass) {
        case ("alarm_control_panel", _): fallbackSymbol = "alarm-light"
        case ("lock", _), ("binary_sensor", "lock"): fallbackSymbol = "lock"
        case ("binary_sensor", "door"), ("binary_sensor", "opening"):
            fallbackSymbol = "door"
        case ("binary_sensor", "window"): fallbackSymbol = "window-closed"
        case ("binary_sensor", "garage_door"): fallbackSymbol = "garage"
        case ("binary_sensor", "motion"), ("binary_sensor", "occupancy"):
            fallbackSymbol = "motion-sensor"
        case ("binary_sensor", "smoke"): fallbackSymbol = "smoke-detector"
        case ("binary_sensor", "gas"): fallbackSymbol = "gas-cylinder"
        case ("binary_sensor", "moisture"): fallbackSymbol = "water-alert"
        default: fallbackSymbol = "shield-alert"
        }

        let icon = MDIIconRegistry.slug(from: attributes?["icon"] as? String)
            ?? MDIIconRegistry.slug(from: registryIcon)
            ?? fallbackSymbol
        return SecurityActivityMetadata(
            name: attributes?["friendly_name"] as? String ?? humanizedEntityName(entityId),
            symbol: icon,
            domain: domain,
            deviceClass: deviceClass
        )
    }

    private nonisolated static func humanizedEntityName(_ entityId: String) -> String {
        let objectId = entityId.split(separator: ".", maxSplits: 1).last.map(String.init) ?? entityId
        return objectId.replacingOccurrences(of: "_", with: " ").capitalized
    }

    private nonisolated static func securityActivityDetail(
        state: String?,
        message: String?,
        domain: String,
        deviceClass: String?
    ) -> String {
        if let state, !state.isEmpty {
            switch domain {
            case "alarm_control_panel":
                switch state {
                case "disarmed": return "Disarmed"
                case "armed_home": return "Armed for Home"
                case "armed_away": return "Armed for Away"
                case "armed_night": return "Armed for Night"
                case "armed_vacation": return "Armed for Vacation"
                case "arming": return "Arming"
                case "disarming": return "Disarming"
                case "pending": return "Pending"
                case "triggered": return "Alarm Triggered"
                default: break
                }
            case "lock":
                switch state {
                case "locked": return "Locked"
                case "unlocked": return "Unlocked"
                case "locking": return "Locking"
                case "unlocking": return "Unlocking"
                default: break
                }
            case "binary_sensor":
                let isOn = state == "on"
                switch deviceClass {
                case "door", "window", "opening", "garage_door":
                    return isOn ? "Opened" : "Closed"
                case "lock": return isOn ? "Unlocked" : "Locked"
                case "motion": return isOn ? "Motion Detected" : "Motion Cleared"
                case "occupancy": return isOn ? "Occupancy Detected" : "Clear"
                case "smoke": return isOn ? "Smoke Detected" : "Clear"
                case "gas": return isOn ? "Gas Detected" : "Clear"
                case "moisture": return isOn ? "Moisture Detected" : "Dry"
                case "safety", "problem", "vibration", "tamper":
                    return isOn ? "Alert" : "Clear"
                default: break
                }
            default: break
            }

            return state.replacingOccurrences(of: "_", with: " ").capitalized
        }

        if let message, !message.isEmpty {
            return message.prefix(1).uppercased() + message.dropFirst()
        }
        return "Updated"
    }

    private nonisolated static func securityEventIsAlerting(
        state: String?,
        domain: String?,
        deviceClass: String?
    ) -> Bool {
        guard let state else { return false }
        if domain == "alarm_control_panel" {
            return state != "disarmed" && state != "unknown" && state != "unavailable"
        }
        if domain == "binary_sensor" {
            return state == "on"
        }
        if domain == "lock" {
            return state == "unlocked"
        }
        return false
    }

    private nonisolated static func number(_ value: Any?) -> Double? {
        switch value {
        case let number as Double: number
        case let number as Int: Double(number)
        case let number as NSNumber: number.doubleValue
        default: nil
        }
    }
}
