import Foundation
import Combine

final class CasaHAWebSocketClient: ObservableObject {
    enum ConnectionState: Equatable {
        case disconnected
        case connecting
        case connected
        case failed(Error)
    }

    @Published private(set) var state: ConnectionState = .disconnected

    private var webSocketTask: URLSessionWebSocketTask?
    private var session: URLSession = .shared
    private var receiveTask: Task<Void, Never>?

    // Home Assistant message callback signature used in CasaGlowApp.swift
    // (entityId, newState, newName, newBrightness, rgbTriple, attrs)
    typealias MessageHandler = (
        _ entityId: String,
        _ newState: String?,
        _ newName: String?,
        _ newBrightness: Int?,
        _ rgbTriple: (Int, Int, Int)?,
        _ attributes: [String: Any]
    ) -> Void

    private var handler: MessageHandler?

    func connect(baseURLString: String, token: String, handler: @escaping MessageHandler) {
        self.handler = handler
        guard let url = URL(string: baseURLString)?.appendingPathComponent("api/websocket") else {
            self.state = .failed(NSError(domain: "CasaHAWebSocketClient", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid base URL"]))
            return
        }

        state = .connecting

        let config = URLSessionConfiguration.default
        let session = URLSession(configuration: config)
        self.session = session
        let task = session.webSocketTask(with: url)
        self.webSocketTask = task
        task.resume()

        // Kick off handshake + listen loop
        receiveTask = Task {
            await self.performHandshakeAndListen(token: token)
        }
    }

    func disconnect() {
        receiveTask?.cancel()
        receiveTask = nil
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask = nil
        state = .disconnected
    }
}

extension CasaHAWebSocketClient.ConnectionState {
    static func == (lhs: CasaHAWebSocketClient.ConnectionState, rhs: CasaHAWebSocketClient.ConnectionState) -> Bool {
        switch (lhs, rhs) {
        case (.disconnected, .disconnected),
             (.connecting, .connecting),
             (.connected, .connected):
            return true
        case (.failed, .failed):
            // Treat any failure as equivalent for UI/state-comparison purposes
            return true
        default:
            return false
        }
    }
}

// MARK: - Private helpers
private extension CasaHAWebSocketClient {
    func performHandshakeAndListen(token: String) async {
        guard let task = webSocketTask else { return }

        do {
            // Wait for auth_required
            if case let .string(text) = try await task.receive() {
                if let type = try? jsonType(from: text), type == "auth_required" {
                    // Send auth message
                    let authJSON = "{\"type\":\"auth\",\"access_token\":\"\(token)\"}"
                    try await task.send(.string(authJSON))

                    // Expect auth_ok
                    if case let .string(authReply) = try await task.receive(),
                       let replyType = try? jsonType(from: authReply), replyType == "auth_ok" {
                        await MainActor.run { self.state = .connected }
                        // Start listening loop
                        try await listenLoop(task: task)
                        return
                    }
                }
            }
            await MainActor.run { self.state = .failed(NSError(domain: "CasaHAWebSocketClient", code: -2, userInfo: [NSLocalizedDescriptionKey: "Auth handshake failed"])) }
        } catch {
            await MainActor.run { self.state = .failed(error) }
        }
    }

    func listenLoop(task: URLSessionWebSocketTask) async throws {
        // Subscribe to state_changed events so we get entity updates
        let subscribe: [String: Any] = [
            "id": 1,
            "type": "subscribe_events",
            "event_type": "state_changed"
        ]
        if let data = try? JSONSerialization.data(withJSONObject: subscribe, options: []),
           let str = String(data: data, encoding: .utf8) {
            try? await task.send(.string(str))
        }

        while true {
            if Task.isCancelled { break }
            let message = try await task.receive()
            switch message {
            case .string(let text):
                handleEventText(text)
            case .data:
                // Not expected from HA for our simple flow
                break
            @unknown default:
                break
            }
        }
    }

    func handleEventText(_ text: String) {
        guard let handler = handler else { return }
        // Parse minimal fields from HA state_changed event
        guard let dict = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let type = dict["type"] as? String, type == "event",
              let event = dict["event"] as? [String: Any],
              let data = event["data"] as? [String: Any],
              let newState = data["new_state"] as? [String: Any],
              let entityId = newState["entity_id"] as? String,
              let state = newState["state"] as? String
        else { return }

        let attributes = (newState["attributes"] as? [String: Any]) ?? [:]
        let friendlyName = attributes["friendly_name"] as? String

        var brightnessPct: Int? = nil
        if let bri = attributes["brightness"] as? NSNumber {
            // HA reports 0-255; convert to 0-100
            let pct = Int((bri.doubleValue / 255.0) * 100.0)
            brightnessPct = max(0, min(100, pct))
        }

        var rgbTriple: (Int, Int, Int)? = nil
        if let rgb = attributes["rgb_color"] as? [NSNumber], rgb.count == 3 {
            rgbTriple = (rgb[0].intValue, rgb[1].intValue, rgb[2].intValue)
        }

        let capturedHandler = handler
        DispatchQueue.main.async {
            capturedHandler(entityId, state, friendlyName, brightnessPct, rgbTriple, attributes)
        }
    }

    func jsonType(from text: String) throws -> String? {
        let obj = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
        return obj?["type"] as? String
    }
}
