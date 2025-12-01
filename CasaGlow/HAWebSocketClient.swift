import Foundation

final class HAWebSocketClient {

    private var webSocketTask: URLSessionWebSocketTask?
    private var token: String = ""
    private var onStateChange: ((String, String, String?, Int?, (Double, Double, Double)?, [String: Any]?) -> Void)?
   
    func connect(
        baseURLString: String,
        token: String,
        onStateChange: @escaping (String, String, String?, Int?, (Double, Double, Double)?, [String: Any]?) -> Void
    ) {
        self.token = token
        self.onStateChange = onStateChange

        guard var components = URLComponents(string: baseURLString) else {
            print("WS: invalid base URL")
            return
        }

        components.scheme = (components.scheme == "https") ? "wss" : "ws"
        components.path = "/api/websocket"

        guard let url = components.url else {
            print("WS: invalid websocket URL")
            return
        }

        let session = URLSession(configuration: .default)
        let task = session.webSocketTask(with: url)
        self.webSocketTask = task
        task.resume()

        receive()
    }

    func disconnect() {
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask = nil
    }

    private func send(json: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: json),
              let text = String(data: data, encoding: .utf8)
        else {
            print("WS: failed to encode JSON")
            return
        }

        webSocketTask?.send(.string(text)) { error in
            if let error = error {
                print("WS send error:", error)
            }
        }
    }

    private func receive() {
        webSocketTask?.receive { [weak self] result in
            guard let self else { return }

            switch result {
            case .failure(let error):
                print("WS receive error:", error)
            case .success(let message):
                self.handle(message: message)
                self.receive()   // keep listening
            }
        }
    }

    private func handle(message: URLSessionWebSocketTask.Message) {
        guard case let .string(text) = message,
              let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return
        }

        let type = json["type"] as? String

        switch type {
        case "auth_required":
            let auth: [String: Any] = [
                "type": "auth",
                "access_token": token
            ]
            send(json: auth)

        case "auth_ok":
            let subscribe: [String: Any] = [
                "id": 1,
                "type": "subscribe_events",
                "event_type": "state_changed"
            ]
            send(json: subscribe)

        case "event":
            guard
                let event = json["event"] as? [String: Any],
                let data = event["data"] as? [String: Any],
                let entityId = data["entity_id"] as? String,
                let newState = data["new_state"] as? [String: Any],
                let state = newState["state"] as? String
            else { return }

            let attrs = newState["attributes"] as? [String: Any]
            let name = attrs?["friendly_name"] as? String

            var brightnessPct: Int? = nil
            if let b = attrs?["brightness"] as? Double {
                brightnessPct = Int((b / 255.0 * 100.0).rounded())
            } else if let bInt = attrs?["brightness"] as? Int {
                brightnessPct = Int((Double(bInt) / 255.0 * 100.0).rounded())
            }

            var rgbTriple: (Double, Double, Double)? = nil
            if let rgb = attrs?["rgb_color"] as? [Any], rgb.count == 3 {
                func toDouble(_ any: Any) -> Double? {
                    if let d = any as? Double { return d }
                    if let i = any as? Int { return Double(i) }
                    return nil
                }
                if let r = toDouble(rgb[0]), let g = toDouble(rgb[1]), let b = toDouble(rgb[2]) {
                    rgbTriple = (r / 255.0, g / 255.0, b / 255.0)
                }
            }

            onStateChange?(entityId, state, name, brightnessPct, rgbTriple, attrs)

        default:
            break
        }
    }
}

