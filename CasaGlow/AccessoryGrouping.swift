import Foundation

/// A CasaGlow presentation group. Home Assistant remains the source of truth
/// for every member entity; this record only describes how those entities are
/// presented and controlled together inside CasaGlow.
nonisolated struct AccessoryGroupDefinition: Codable, Equatable, Identifiable, Sendable {
    static let idPrefix = "casaglow.light_group."

    let id: String
    var name: String
    var zoneID: String
    var roomName: String
    var memberIDs: [String]
    var symbol: String

    init(
        id: String = idPrefix + UUID().uuidString.lowercased(),
        name: String,
        zoneID: String,
        roomName: String,
        memberIDs: [String],
        symbol: String
    ) {
        self.id = id
        self.name = name
        self.zoneID = zoneID
        self.roomName = roomName
        self.memberIDs = memberIDs
        self.symbol = symbol
    }
}

nonisolated extension SmartAccessory {
    var isCasaGlowLightGroup: Bool {
        id.hasPrefix(AccessoryGroupDefinition.idPrefix)
    }
}
