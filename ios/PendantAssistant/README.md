# PendantAssistant

Keeper's AI model layer, phase 1a of [keeper-ai-design.md](../../docs/keeper-ai-design.md). It is offline: no target contains network code.

- **`PendantModels`** holds the `ModelProvider` protocol, the declarative provider config and its layered merge, the registry, the router, the Apple on-device provider and the `Assistant Library` file helper.
- **`PendantModelsTesting`** holds `ScriptedModelProvider`, a fake provider that replays scripted events, errors, pauses and hangs. Tests and future feature code use it. The app does not link it.

The package depends on no other package. It must never import `PendantCore` or `PendantAudio`, and `BoundaryTests` enforces both that and the absence of network code.

## Config

`Sources/PendantModels/Resources/providers.default.json` lists providers, models, endpoints, prices and per-feature routes. The owner's `Application Support/Pendant Keeper/Assistant Library/providers.user.json` is merged over it by id. To add a model, add an entry, for example:

```json
{ "schema": 1,
  "providers": [{ "id": "mac", "models": [{ "id": "llama3.3", "context": 32000 }] }],
  "routes": { "ask": ["mac/llama3.3", "apple/system"] } }
```

A provider or model can be removed with `"enabled": false`. A user file with an error is ignored as a whole, reported in Archive › AI settings, and the shipped defaults stay in use. Model IDs and prices are the design doc's starting points; phase 1b checks them against each provider's documentation.

Locality (on device, home network or cloud) is computed from the endpoint's host, never read from the config. Fallback only moves toward the phone.

## Tests

```sh
swift test
```

Tests use synthetic text only. They run on macOS and on Linux (`swift:6.0-noble` in CI). FoundationModels code is behind `#if canImport(FoundationModels)` and an iOS 26 / macOS 26 availability check.
