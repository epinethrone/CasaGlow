import Foundation

/// Copy this file to `CasaSecrets.swift` (same folder) and fill in your
/// own values. `CasaSecrets.swift` is gitignored — never commit real
/// credentials.
enum CasaSecrets {
    /// Your local Home Assistant base URL, no trailing slash.
    static let haBaseURLString = "http://homeassistant.local:8123"

    /// A long-lived access token, created in Home Assistant under your
    /// profile's "Long-Lived Access Tokens" section.
    static let haToken = "your-long-lived-access-token"
}
