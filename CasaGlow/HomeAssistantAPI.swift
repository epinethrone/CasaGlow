import Foundation
import SwiftUI

enum HAError: Error {
    case invalidURL(String)
    case nonHTTPResponse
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
}
