import Foundation

enum HAWebSocketError: Error, LocalizedError, Sendable {
    case authFailed
    case connectionClosed
    case commandFailed(String)
    case timedOut(String)
    case invalidConfiguration
    case encodingFailed

    var errorDescription: String? {
        switch self {
        case .authFailed:
            return "Home Assistant rejected the access token."
        case .connectionClosed:
            return "The Home Assistant connection closed."
        case .commandFailed(let message):
            return "Home Assistant command failed: \(message)"
        case .timedOut(let operation):
            return "Timed out while \(operation)."
        case .invalidConfiguration:
            return "The Home Assistant server address is invalid."
        case .encodingFailed:
            return "CasaGlow could not encode a Home Assistant request."
        }
    }
}

actor HAWebSocketClient {

    private var webSocketTask: URLSessionWebSocketTask?
    private var session: URLSession?
    private var token: String = ""
    private var onStateChange: ((String, String, String?, Int?, (Double, Double, Double)?, [String: Any]?) -> Void)?
    /// Fired once per connection loss — a failed receive or heartbeat ping —
    /// so the owner can flip its connection status and drive a reconnect.
    /// Never fired for an intentional `disconnect()` because the owner
    /// sets a fresh token on reconnect, making the stale callback harmless.
    private var onDisconnect: (() -> Void)?

    /// Every `connect()` bumps this generation. The token is threaded through
    /// every `receive()` chain; when a URLSession completion handler arrives
    /// with a stale token the actor drops it silently. This eliminates the
    /// spurious-reconnect-loop class of bugs where a cancelled socket's
    /// in-flight `.failure` lands after a new connection is already up.
    private var connectGeneration: Int = 0
    private var hasNotifiedDisconnect = false

    /// Authentication readiness is a generation-scoped state machine rather
    /// than a boolean. In particular, `.failed` is retained so an
    /// `auth_invalid` (or early connection failure) that arrives before
    /// `waitUntilReady()` is not lost.
    private enum ReadinessState {
        case disconnected(generation: Int)
        case connecting(generation: Int)
        case ready(generation: Int)
        case failed(generation: Int, error: HAWebSocketError)
    }

    private struct ReadyWaiter {
        let generation: Int
        let resolve: (Result<Void, Error>) -> Void
        let timeoutTask: Task<Void, Never>
    }

    private struct PendingCommand {
        let generation: Int
        let type: String
        let resolve: (Result<Any, Error>) -> Void
        let timeoutTask: Task<Void, Never>
    }

    private var readinessState = ReadinessState.disconnected(generation: 0)
    private var nextReadyWaiterId = 1
    private var readyWaiters: [Int: ReadyWaiter] = [:]

    private var nextCommandId = 2
    private var pendingCommands: [Int: PendingCommand] = [:]

    /// A local HA connection normally authenticates in well under a second.
    /// Ten seconds tolerates Wi-Fi wake/DNS latency without allowing first
    /// launch to remain suspended indefinitely.
    private static let operationTimeout: Duration = .seconds(10)

    /// Home Assistant's websocket doesn't push anything when the connection
    /// merely goes quiet (no `state_changed` events happening) — a socket
    /// that iOS silently suspended (backgrounding, Wi-Fi handoff, NAT
    /// timeout) can sit "open" with no in-flight failure to observe. This
    /// periodic ping is how a silently-dead connection actually gets caught.
    private var heartbeatTask: Task<Void, Never>?

    func connect(
        baseURLString: String,
        token: String,
        onStateChange: @escaping (String, String, String?, Int?, (Double, Double, Double)?, [String: Any]?) -> Void,
        onDisconnect: @escaping () -> Void
    ) {
        endConnection(intentionally: true)
        let gen = connectGeneration
        hasNotifiedDisconnect = false

        self.token = token
        self.onStateChange = onStateChange
        self.onDisconnect = onDisconnect
        self.readinessState = .connecting(generation: gen)

        guard var components = URLComponents(string: baseURLString) else {
            print("WS: invalid base URL")
            transitionToTerminalFailure(
                .invalidConfiguration,
                generation: gen,
                notifyOwner: false
            )
            return
        }

        components.scheme = (components.scheme == "https") ? "wss" : "ws"
        components.path = "/api/websocket"

        guard let url = components.url else {
            print("WS: invalid websocket URL")
            transitionToTerminalFailure(
                .invalidConfiguration,
                generation: gen,
                notifyOwner: false
            )
            return
        }

        let configuration = URLSessionConfiguration.default
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 10
        let session = URLSession(configuration: configuration)
        self.session = session
        let task = session.webSocketTask(with: url)
        self.webSocketTask = task
        task.resume()

        receive(gen: gen)
    }

    /// Intentional teardown — bumps the generation so any in-flight
    /// callbacks from the old task become harmless. Does NOT notify
    /// `onDisconnect` because the caller already knows this is deliberate.
    func disconnect() {
        endConnection(intentionally: true)
    }

    // MARK: - Heartbeat

    private func startHeartbeat(generation: Int) {
        heartbeatTask?.cancel()
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(25))
                guard !Task.isCancelled else { return }
                await self?.sendPing(generation: generation)
            }
        }
    }

    private func sendPing(generation: Int) async {
        guard connectGeneration == generation,
              case .ready(generation) = readinessState,
              let task = webSocketTask
        else { return }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            task.sendPing { [weak self] error in
                guard let self, let error else {
                    continuation.resume()
                    return
                }
                Task {
                    await self.handleDisconnect(error, generation: generation)
                }
                continuation.resume()
            }
        }
    }

    // MARK: - Read‑loop with generation token

    private func receive(gen: Int) {
        guard connectGeneration == gen, let task = webSocketTask else { return }
        task.receive { [weak self] result in
            guard let self else { return }
            Task { await self.handleReceive(result: result, gen: gen) }
        }
    }

    private func handleReceive(
        result: Result<URLSessionWebSocketTask.Message, Error>,
        gen: Int
    ) {
        guard connectGeneration == gen else { return }   // stale callback

        switch result {
        case .failure(let error):
            handleDisconnect(error, generation: gen)
        case .success(let message):
            handle(message: message, generation: gen)
            receive(gen: gen)   // keep listening — same generation
        }
    }

    private func handleDisconnect(_ error: Error, generation: Int) {
        guard connectGeneration == generation else { return }
        print("WS disconnected:", error)
        transitionToTerminalFailure(
            .connectionClosed,
            generation: generation,
            notifyOwner: true
        )
    }

    // MARK: - Readiness & commands

    /// Suspends until the socket has authenticated and is ready to accept commands.
    func waitUntilReady() async throws {
        let generation = connectGeneration

        switch readinessState {
        case .ready(let readyGeneration) where readyGeneration == generation:
            return
        case .failed(let failedGeneration, let error) where failedGeneration == generation:
            throw error
        case .disconnected(let disconnectedGeneration) where disconnectedGeneration == generation:
            throw HAWebSocketError.connectionClosed
        case .connecting(let connectingGeneration) where connectingGeneration == generation:
            break
        default:
            throw HAWebSocketError.connectionClosed
        }

        return try await withCheckedThrowingContinuation { continuation in
            let waiterId = nextReadyWaiterId
            nextReadyWaiterId += 1
            let timeoutTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: Self.operationTimeout)
                } catch {
                    return
                }
                await self?.readinessTimedOut(
                    waiterId: waiterId,
                    generation: generation
                )
            }
            readyWaiters[waiterId] = ReadyWaiter(
                generation: generation,
                resolve: { continuation.resume(with: $0) },
                timeoutTask: timeoutTask
            )
        }
    }

    /// Sends a request/response command (e.g. registry lookups) and returns its `result` payload.
    func sendCommand(type: String, payload: [String: Any] = [:]) async throws -> Any {
        // Keep this API safe even if a future call site omits an explicit
        // readiness wait or races a disconnect between authentication and
        // command registration.
        try await waitUntilReady()
        let generation = connectGeneration
        guard case .ready(generation) = readinessState else {
            throw HAWebSocketError.connectionClosed
        }

        return try await withCheckedThrowingContinuation { continuation in
            let id = nextCommandId
            nextCommandId += 1
            let timeoutTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: Self.operationTimeout)
                } catch {
                    return
                }
                await self?.commandTimedOut(
                    id: id,
                    generation: generation
                )
            }
            pendingCommands[id] = PendingCommand(
                generation: generation,
                type: type,
                resolve: { continuation.resume(with: $0) },
                timeoutTask: timeoutTask
            )

            var json = payload
            json["id"] = id
            json["type"] = type
            send(json: json, generation: generation)
        }
    }

    // MARK: - Internals

    private func resolveReady(generation: Int) {
        guard connectGeneration == generation,
              case .connecting(generation) = readinessState
        else { return }

        readinessState = .ready(generation: generation)
        resolveReadyWaiters(
            generation: generation,
            result: .success(())
        )
    }

    private func resolveReadyWaiters(
        generation: Int,
        result: Result<Void, Error>
    ) {
        let waiterIds = readyWaiters.compactMap { id, waiter in
            waiter.generation == generation ? id : nil
        }
        for id in waiterIds {
            guard let waiter = readyWaiters.removeValue(forKey: id) else { continue }
            waiter.timeoutTask.cancel()
            waiter.resolve(result)
        }
    }

    private func readinessTimedOut(waiterId: Int, generation: Int) {
        guard readyWaiters[waiterId]?.generation == generation,
              connectGeneration == generation
        else { return }

        transitionToTerminalFailure(
            .timedOut("authenticating with Home Assistant"),
            generation: generation,
            notifyOwner: true
        )
    }

    private func commandTimedOut(id: Int, generation: Int) {
        guard let pending = pendingCommands[id],
              pending.generation == generation,
              connectGeneration == generation
        else { return }

        transitionToTerminalFailure(
            .timedOut(
                "waiting for Home Assistant command \(pending.type)"
            ),
            generation: generation,
            notifyOwner: true
        )
    }

    private func failAllPending(_ error: HAWebSocketError) {
        let waiters = readyWaiters.values
        readyWaiters.removeAll()
        for waiter in waiters {
            waiter.timeoutTask.cancel()
            waiter.resolve(.failure(error))
        }

        let commands = pendingCommands.values
        pendingCommands.removeAll()
        for command in commands {
            command.timeoutTask.cancel()
            command.resolve(.failure(error))
        }
    }

    /// Ends the current generation intentionally, invalidating every late
    /// URLSession completion before cancelling the task. All suspended callers
    /// are completed exactly once instead of leaking across reconnects.
    private func endConnection(intentionally: Bool) {
        connectGeneration &+= 1
        let newGeneration = connectGeneration

        heartbeatTask?.cancel()
        heartbeatTask = nil
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask = nil
        session?.invalidateAndCancel()
        session = nil

        readinessState = .disconnected(generation: newGeneration)
        failAllPending(.connectionClosed)
        nextCommandId = 2

        if intentionally {
            hasNotifiedDisconnect = false
        }
    }

    /// Makes a transport/authentication failure terminal for its generation,
    /// then increments the token so late receive/send/ping completions cannot
    /// mutate the next connection.
    private func transitionToTerminalFailure(
        _ error: HAWebSocketError,
        generation: Int,
        notifyOwner: Bool
    ) {
        guard connectGeneration == generation else { return }

        connectGeneration &+= 1
        let terminalGeneration = connectGeneration
        heartbeatTask?.cancel()
        heartbeatTask = nil
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask = nil
        session?.invalidateAndCancel()
        session = nil
        readinessState = .failed(
            generation: terminalGeneration,
            error: error
        )
        failAllPending(error)

        guard notifyOwner, !hasNotifiedDisconnect else { return }
        hasNotifiedDisconnect = true
        onDisconnect?()
    }

    private func send(json: [String: Any], generation: Int) {
        guard connectGeneration == generation,
              let task = webSocketTask
        else {
            transitionToTerminalFailure(
                .connectionClosed,
                generation: generation,
                notifyOwner: true
            )
            return
        }

        guard let data = try? JSONSerialization.data(withJSONObject: json),
              let text = String(data: data, encoding: .utf8)
        else {
            print("WS: failed to encode JSON")
            transitionToTerminalFailure(
                .encodingFailed,
                generation: generation,
                notifyOwner: false
            )
            return
        }

        task.send(.string(text)) { [weak self] error in
            guard let self, let error else { return }
            Task {
                await self.handleDisconnect(error, generation: generation)
            }
        }
    }

    private func handle(
        message: URLSessionWebSocketTask.Message,
        generation: Int
    ) {
        guard connectGeneration == generation else { return }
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
            send(json: auth, generation: generation)

        case "auth_ok":
            let subscribe: [String: Any] = [
                "id": 1,
                "type": "subscribe_events",
                "event_type": "state_changed"
            ]
            send(json: subscribe, generation: generation)
            resolveReady(generation: generation)
            startHeartbeat(generation: generation)

        case "auth_invalid":
            transitionToTerminalFailure(
                .authFailed,
                generation: generation,
                notifyOwner: false
            )

        case "result":
            guard let id = json["id"] as? Int else { return }
            guard let pending = pendingCommands.removeValue(forKey: id),
                  pending.generation == generation
            else { return }
            pending.timeoutTask.cancel()
            let success = json["success"] as? Bool ?? false
            if success {
                pending.resolve(.success(json["result"] ?? NSNull()))
            } else {
                let errorMessage = (json["error"] as? [String: Any])?["message"] as? String
                pending.resolve(
                    .failure(
                        HAWebSocketError.commandFailed(
                            errorMessage ?? "unknown error"
                        )
                    )
                )
            }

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

            // `brightness` (0-255, lights) and `percentage` (0-100, fans)
            // share this same channel back to the model — a given entity
            // only ever reports one or the other.
            var brightnessPct: Int? = nil
            if let b = attrs?["brightness"] as? Double {
                brightnessPct = Int((b / 255.0 * 100.0).rounded())
            } else if let bInt = attrs?["brightness"] as? Int {
                brightnessPct = Int((Double(bInt) / 255.0 * 100.0).rounded())
            } else if let p = attrs?["percentage"] as? Double {
                brightnessPct = Int(p.rounded())
            } else if let pInt = attrs?["percentage"] as? Int {
                brightnessPct = pInt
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
