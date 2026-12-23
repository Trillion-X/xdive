# Third-Party Notices — xDive Phone Control

`XdiveRoomKit/PhoneControl` incorporates components vendored under the Apache License, Version 2.0.

---

## 1. CellUseTunnel (`Sources/XdiveRoomKit/PhoneControl/Tunnel/`)

- **License:** Apache License, Version 2.0
- **Files:** `CellUsePacketTunnelProvider.swift`, `CellUseTunnelController.swift`, `LocalPacketRoute.swift`, `TunnelConfiguration.swift`
- **Modifications:** Integrated into the `XdiveRoomKit` Swift package module with platform guards for cross-platform compilation across macOS, iOS, and watchOS.

## 2. Stardive Core (`Sources/XdiveRoomKit/PhoneControl/Protocol/`, `RunnerClient/`, `ActionModels/`, `AgentLoop/`)

- **Origin:** `DanielOu1208/stardive` (`Core/StardiveProtocol`, `Core/RunnerClient`, `Core/ActionModels`, `Core/AgentLoop`)
- **License:** Apache License, Version 2.0
- **Modifications:**
  - Unified into the single `XdiveRoomKit` module and deduplicated `JSONValue`.
  - Replaced hardcoded vendor preset files with open-DATA `PhoneModelProfile` and `PhoneSecretStore`.
  - Extended `LocalCommand` and `AgentLoop` with deterministic single-intent `openApp(String)` routing while preserving full multimodal model routing for multi-step commands.
  - Added `PhoneControlSession` and `LocalOnlyActionModel` for host-app integration.

---

## Apache License, Version 2.0 (Summary)

Licensed under the Apache License, Version 2.0 (the "License"); you may not use these files except in compliance with the License. You may obtain a copy of the License at:

http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and limitations under the License.
