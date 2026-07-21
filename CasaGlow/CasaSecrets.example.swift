import Foundation

/// Copy this file to `CasaSecrets.swift` (same folder) and fill in your
/// own values, renaming the enum below to `CasaSecrets`. `CasaSecrets.swift`
/// is gitignored — never commit real credentials. This template is named
/// differently on purpose: this project auto-includes every `.swift` file
/// in this folder as a target member (a fileSystemSynchronizedGroup), so
/// naming this `CasaSecrets` too would collide with the real one and break
/// the build the moment both files exist side by side.
enum CasaSecretsExample {
    /// Your local Home Assistant base URL, no trailing slash.
    static let haBaseURLString = "http://homeassistant.local:8123"

    /// A long-lived access token, created in Home Assistant under your
    /// profile's "Long-Lived Access Tokens" section.
    static let haToken = "your-long-lived-access-token"
}
