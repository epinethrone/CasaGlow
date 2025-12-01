import Foundation

struct LightConfig: Identifiable {
    let id: String          // Home Assistant entity_id
    let fallbackName: String
    let usesWorkingFlag: Bool
}
