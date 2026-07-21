# CasaGlow

A native iOS dashboard for [Home Assistant](https://www.home-assistant.io), built to look and feel like Apple Home — same tile grid, status pills, chip detail screens, and settings sheets, running against your own HA instance instead of HomeKit.

## Features

- **Status pill row** — Climate, Security, Lights, and Speakers & TVs, each opening into a full-screen "chip" with a room-grouped entity grid, matching Apple Home's own open/close morph and background blur.
- **Accessory tiles** — tap to open a light/fan/media detail with brightness, color, and color-temperature controls; drag to reorder; resize to a large tile.
- **Media players** — Now Playing card, transport controls, volume, source switching, an Apple TV/Google TV–style remote (D-pad + power), and Sonos EQ/mode controls where available.
- **Security** — alarm arm/disarm with a real keypad (rejects wrong codes using HA's own response), activity log backed by HA's logbook.
- **Climate** — aggregate temperature/humidity range, per-sensor breakdown with rename, room reassignment, and battery/illuminance readouts pulled from sibling HA entities.
- **Accessory settings** — rename, reassign room, Add to Home View / Favorites toggles (with a real Favorites section on the dashboard), linked automations, manufacturer/model/firmware info with tap-to-copy, and accessory removal.
- **Automations tab** — list, search, and toggle HA automations directly.
- **Live sync** — a persistent HA WebSocket connection keeps every tile current; optimistic updates roll back if HA rejects them.

## Requirements

- Xcode with the iOS 26 SDK (deployment target: iOS 26.1)
- A running Home Assistant instance reachable from your device/simulator
- A Home Assistant [long-lived access token](https://www.home-assistant.io/docs/authentication/#your-account-profile)

## Setup

1. Clone the repo.
2. Copy `CasaGlow/CasaSecrets.example.swift` to `CasaGlow/CasaSecrets.swift` and fill in your Home Assistant URL and access token. This file is gitignored — it never gets committed.
3. Open `CasaGlow.xcodeproj` in Xcode.
4. Build and run on a simulator or device.

## Project layout

| File | Purpose |
|---|---|
| `CasaGlowDashboardView.swift` | The dashboard — grid, pills, chips, accessory detail/settings, media player UI. |
| `CasaGlowHomeView.swift` | `CasaGlowHomeModel` — HA state, zones/accessories, live sync, all service calls. |
| `CasaGlowAutomationsView.swift` | Automations tab. |
| `CasaGlowClimateModel.swift` / `CasaGlowClimateView.swift` | Climate sensor/device models. |
| `HomeAssistantAPI.swift` | REST calls to HA (services, states, logbook). |
| `HAWebSocketClient.swift` | Authenticated WebSocket connection and live event stream. |
| `MDIIcon.swift` | Renders HA's Material Design Icons from the bundled font. |

## Notes

- Talks to HA directly over REST + WebSocket — no HomeKit, no cloud relay required beyond reaching your HA instance.
- `CasaSecrets.swift` holds your real credentials and is gitignored; use `CasaSecrets.example.swift` as the template.
