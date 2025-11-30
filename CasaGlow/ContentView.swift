import SwiftUI

struct ContentView: View {
    // 1) State values
    @State private var statusMessage = "Not tested yet"
    @State private var lightState: String? = nil

    // 2) Config for HA
    private let haBaseURLString = "CasaSecrets.haBaseURLString"
    // IMPORTANT: put your real long-lived access token here manually.
    private let haToken = CasaSecrets.haToken
    private let testEntityId = "light.signe_gradient_floor_1"

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [.black, .purple.opacity(0.7)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            VStack(spacing: 16) {
                Image(systemName: "house.fill")
                    .font(.system(size: 48))
                    .foregroundStyle(.white)

                Text("CasaGlow")
                    .font(.largeTitle.weight(.semibold))
                    .foregroundStyle(.white)

                Text("Custom home app playground.")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.7))

                // Status label
                Text(statusMessage)
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.8))
                    .padding(.top, 20)

                // Light state label
                if let lightState {
                    Text("Test light state: \(lightState)")
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.9))
                } else {
                    Text("Test light state: unknown")
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.5))
                }

                // Test connection button
                Button {
                    Task {
                        await testHAConnection()
                    }
                } label: {
                    Text("Test Home Assistant connection")
                        .font(.headline)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 10)
                        .background(.white.opacity(0.2))
                        .clipShape(Capsule())
                }
                .padding(.top, 8)

                // Fetch state button
                Button {
                    Task {
                        await fetchTestLightState()
                    }
                } label: {
                    Text("Fetch test light state")
                        .font(.headline)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 10)
                        .background(.white.opacity(0.2))
                        .clipShape(Capsule())
                }
                .padding(.top, 4)

                // Toggle light button
                Button {
                    Task {
                        await toggleTestLight()
                    }
                } label: {
                    Text("Toggle test light")
                        .font(.headline)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 10)
                        .background(.white.opacity(0.2))
                        .clipShape(Capsule())
                }
                .padding(.top, 4)
            }
            .padding()
        }
    }

    // Simple async function that hits HA root API
    private func testHAConnection() async {
        guard let url = URL(string: haBaseURLString + "/api/") else {
            await MainActor.run {
                statusMessage = "Invalid base URL"
            }
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(haToken)", forHTTPHeaderField: "Authorization")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)

            guard let http = response as? HTTPURLResponse else {
                await MainActor.run {
                    statusMessage = "No HTTP response"
                }
                print("HA test: non HTTP response")
                return
            }

            print("HA test: status code", http.statusCode)

            if (200..<300).contains(http.statusCode) {
                if let text = String(data: data, encoding: .utf8) {
                    print("HA test response:", text)
                }
                await MainActor.run {
                    statusMessage = "Connected to Home Assistant (\(http.statusCode))"
                }
            } else {
                await MainActor.run {
                    statusMessage = "HA error \(http.statusCode)"
                }
            }
        } catch {
            await MainActor.run {
                statusMessage = "Request failed: \(error.localizedDescription)"
            }
            print("HA test error:", error)
        }
    }

    // Fetch the state of a single test entity
    private func fetchTestLightState() async {
        let urlString = haBaseURLString + "/api/states/\(testEntityId)"
        guard let url = URL(string: urlString) else {
            await MainActor.run {
                lightState = "invalid URL"
            }
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(haToken)", forHTTPHeaderField: "Authorization")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)

            guard let http = response as? HTTPURLResponse else {
                print("HA state: non HTTP response")
                await MainActor.run {
                    lightState = "no HTTP response"
                }
                return
            }

            print("HA state: status code", http.statusCode)

            guard (200..<300).contains(http.statusCode) else {
                await MainActor.run {
                    lightState = "error \(http.statusCode)"
                }
                return
            }

            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let state = json?["state"] as? String ?? "missing 'state'"

            await MainActor.run {
                lightState = state
            }
        } catch {
            print("HA state error:", error)
            await MainActor.run {
                lightState = "error: \(error.localizedDescription)"
            }
        }
    }

    private func toggleTestLight() async {
        // Make sure we know the current state; if not, fetch it first
        if lightState == nil {
            await fetchTestLightState()
        }

        guard let currentState = lightState else { return }

        let service = currentState == "on" ? "turn_off" : "turn_on"
        let urlString = haBaseURLString + "/api/services/light/\(service)"
        guard let url = URL(string: urlString) else {
            await MainActor.run {
                statusMessage = "Invalid service URL"
            }
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(haToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let body: [String: Any] = ["entity_id": testEntityId]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        do {
            let (_, response) = try await URLSession.shared.data(for: request)

            guard let http = response as? HTTPURLResponse else {
                print("HA toggle: non HTTP response")
                return
            }

            print("HA toggle: status code", http.statusCode)

            if (200..<300).contains(http.statusCode) {
                // After a successful toggle, refresh the state label
                await fetchTestLightState()
            } else {
                await MainActor.run {
                    statusMessage = "Toggle error \(http.statusCode)"
                }
            }
        } catch {
            print("HA toggle error:", error)
            await MainActor.run {
                statusMessage = "Toggle failed: \(error.localizedDescription)"
            }
        }
    }
}

#Preview {
    ContentView()
}
