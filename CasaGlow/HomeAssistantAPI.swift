import Foundation
import SwiftUI

enum HAError: Error, LocalizedError {
    case invalidURL(String)
    case nonHTTPResponse
    case requestFailed(statusCode: Int, message: String)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "The Home Assistant address is invalid."
        case .nonHTTPResponse:
            return "Home Assistant returned an unreadable response."
        case .requestFailed(_, let message):
            return message
        }
    }
}

final class HomeAssistantAPI {
    private let baseURLString: String
    private let token: String

    init(baseURLString: String, token: String) {
        self.baseURLString = baseURLString
        self.token = token
    }

    // MARK: - Core helpers

    private func makeRequest(
        path: String,
        method: String = "GET",
        body: [String: Any]? = nil
    ) throws -> URLRequest {
        let full = baseURLString + path
        guard let url = URL(string: full) else {
            throw HAError.invalidURL(full)
        }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }

        return request
    }

    // MARK: - Simple API

    func testConnection() async throws -> HTTPURLResponse {
        let request = try makeRequest(path: "/api/")
        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw HAError.nonHTTPResponse
        }
        return http
    }

    func fetchState(for entityId: String) async throws -> [String: Any] {
        let request = try makeRequest(path: "/api/states/\(entityId)")
        let (data, response) = try await URLSession.shared.data(for: request)

        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            throw HAError.nonHTTPResponse
        }

        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return json ?? [:]
    }

    func callLightService(
        _ service: String,
        entityId: String,
        payload: [String: Any] = [:]
    ) async throws -> HTTPURLResponse {
        var body: [String: Any] = ["entity_id": entityId]
        payload.forEach { body[$0.key] = $0.value }

        let request = try makeRequest(
            path: "/api/services/light/\(service)",
            method: "POST",
            body: body
        )

        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw HAError.nonHTTPResponse
        }
        return http
    }

    /// One entry from HA's logbook (`GET /api/logbook/<since>`) — a
    /// human-readable record of a state change or event, independent of
    /// the raw entity state stream this app otherwise runs on.
    struct LogbookEntry: Sendable {
        let when: Date
        let name: String?
        let message: String?
        let entityId: String?
        let state: String?
    }

    /// Entries for `entityIds` from `since` through now. HA's REST logbook
    /// endpoint takes the start time in the URL path itself (ISO 8601) and
    /// one optional `entity` query filter. Despite looking like an ordinary
    /// list filter, HA does NOT accept comma-separated entity ids here: it
    /// returns HTTP 200 with an empty array. Query each entity separately
    /// and merge the results so the Activity sheet reflects real history.
    /// Unlike every other call here, a non-2xx or unparsable response is
    /// treated as "no entries" rather than thrown, since this backs a
    /// non-critical history surface that shouldn't become a connection
    /// error for the whole dashboard.
    func fetchLogbook(since: Date, entityIds: [String]) async -> [LogbookEntry] {
        guard !entityIds.isEmpty else { return [] }
        let startFormatter = ISO8601DateFormatter()
        let encodedEnd = startFormatter.string(from: Date())
            .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)
            ?? startFormatter.string(from: Date())
        let entryFormatter = ISO8601DateFormatter()
        entryFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        var result: [LogbookEntry] = []
        for entityId in entityIds {
            var path = "/api/logbook/\(startFormatter.string(from: since))"
            path += "?end_time=\(encodedEnd)&entity=\(entityId)"
            guard let request = try? makeRequest(path: path),
                  let (data, response) = try? await URLSession.shared.data(for: request),
                  let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                continue
            }

            result.append(contentsOf: array.compactMap { entry in
                guard let whenString = entry["when"] as? String,
                      let when = entryFormatter.date(from: whenString)
                        ?? startFormatter.date(from: whenString) else {
                    return nil
                }
                return LogbookEntry(
                    when: when,
                    name: entry["name"] as? String,
                    message: entry["message"] as? String,
                    entityId: entry["entity_id"] as? String,
                    state: entry["state"] as? String
                )
            })
        }
        return result
    }

    func fetchAllStates() async throws -> [[String: Any]] {
        let request = try makeRequest(path: "/api/states")
        let (data, response) = try await URLSession.shared.data(for: request)

        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            throw HAError.nonHTTPResponse
        }

        let json = try JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        return json ?? []
    }

    // MARK: - Automation authoring

    /// The same configuration endpoint used by Home Assistant's own
    /// automation editor. Keeping CasaGlow on this API means automations
    /// authored here remain ordinary Home Assistant automations.
    func fetchAutomationConfiguration(id: String) async throws -> [String: Any] {
        let request = try makeRequest(
            path: "/api/config/automation/config/\(encodedPathComponent(id))"
        )
        let (data, response) = try await URLSession.shared.data(for: request)
        try validate(response: response, data: data)

        guard let configuration = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw HAError.nonHTTPResponse
        }
        return configuration
    }

    func saveAutomationConfiguration(
        id: String,
        configuration: [String: Any]
    ) async throws {
        let request = try makeRequest(
            path: "/api/config/automation/config/\(encodedPathComponent(id))",
            method: "POST",
            body: configuration
        )
        let (data, response) = try await URLSession.shared.data(for: request)
        try validate(response: response, data: data)
    }

    func deleteAutomationConfiguration(id: String) async throws {
        let request = try makeRequest(
            path: "/api/config/automation/config/\(encodedPathComponent(id))",
            method: "DELETE"
        )
        let (data, response) = try await URLSession.shared.data(for: request)
        try validate(response: response, data: data)
    }

    /// Service metadata powers the native action picker. The response is
    /// intentionally returned losslessly because integrations can add fields
    /// CasaGlow has never seen before.
    func fetchServiceDescriptions() async throws -> [[String: Any]] {
        let request = try makeRequest(path: "/api/services")
        let (data, response) = try await URLSession.shared.data(for: request)
        try validate(response: response, data: data)

        guard let services = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw HAError.nonHTTPResponse
        }
        return services
    }

    private func encodedPathComponent(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? value
    }

    private func validate(response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else {
            throw HAError.nonHTTPResponse
        }
        guard !(200..<300).contains(http.statusCode) else { return }

        let fallback = "Home Assistant rejected this request."
        let message: String
        if
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let bodyMessage = object["message"] as? String ?? object["error"] as? String
        {
            message = bodyMessage
        } else if let plainText = String(data: data, encoding: .utf8), !plainText.isEmpty {
            message = plainText
        } else {
            message = fallback
        }
        throw HAError.requestFailed(statusCode: http.statusCode, message: message)
    }

    // Convenience to match ViewModel calls
    //
    // Returns whether the call actually changed anything, not just whether
    // HTTP accepted it. Home Assistant's REST service-call endpoint
    // returns 200 as long as the service was successfully DISPATCHED — an
    // integration that declines the request internally (Alarmo rejecting
    // a wrong `alarm_disarm` code, say) still gets a 200, it just reports
    // back an EMPTY list of changed entity states instead of throwing.
    // That empty-list case is the only signal available to tell "HA
    // accepted this" apart from "HA silently declined it" for callers
    // that need to know (the alarm keypad, specifically) — a response
    // shape we can't parse is treated as success rather than failure, so
    // an unexpected/future HA response format doesn't turn into false
    // "wrong code" rejections for every other caller of this function.
    @discardableResult
    func callLightService(
        entityId: String,
        domain: String,
        service: String,
        data: [String: Any] = [:]
    ) async throws -> Bool {
        var payload = data
        payload["entity_id"] = entityId

        let request = try makeRequest(
            path: "/api/services/\(domain)/\(service)",
            method: "POST",
            body: payload
        )

        let (responseData, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            throw HAError.nonHTTPResponse
        }
        if let changedStates = try? JSONSerialization.jsonObject(with: responseData) as? [[String: Any]] {
            return !changedStates.isEmpty
        }
        return true
    }

    /// Home Assistant accepts an entity-id array for one service call. Group
    /// controls use this rather than issuing one HTTP request per member, so
    /// the lights respond as one accessory instead of rippling on in sequence.
    @discardableResult
    func callLightService(
        entityIds: [String],
        domain: String,
        service: String,
        data: [String: Any] = [:]
    ) async throws -> Bool {
        guard !entityIds.isEmpty else { return false }
        var payload = data
        payload["entity_id"] = entityIds

        let request = try makeRequest(
            path: "/api/services/\(domain)/\(service)",
            method: "POST",
            body: payload
        )

        let (responseData, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            throw HAError.nonHTTPResponse
        }
        if let changedStates = try? JSONSerialization.jsonObject(with: responseData) as? [[String: Any]] {
            return !changedStates.isEmpty
        }
        return true
    }
}
