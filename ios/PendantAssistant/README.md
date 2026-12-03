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

A provider or model can be removed with `"enabled": false`. A user file with an error is ignored as a whole, reported in Archive › AI settings, and the shipped defaults stay in use. Keeper never rewrites a rejected file, a newer schema, a file that repeats a key, or a file it cannot rewrite with every other byte unchanged. A route or switch change edits only its own value, and is refused if the result would be too large or otherwise rejected when loaded. Model IDs and prices are the design doc's starting points; phase 1b checks them against each provider's documentation.

Off-phone models need a price to be used, even with no monthly budget set, since an unknown cost can never be counted. A server you run sets zero on its provider, as the shipped `mac` entry does:

```json
{ "schema": 1,
  "providers": [{ "id": "desk", "kind": "openai-chat-completions", "name": "Desk", "baseURL": "http://desk.local:8080/v1",
                  "auth": "none", "discoverModels": true, "price": { "in": 0, "out": 0 } }] }
```

Prices may have `tiers` for long requests: `{ "in": 0.10, "out": 0.50, "tiers": [{ "aboveInputTokens": 100000, "in": 0.50, "out": 2.50 }] }`.

`Assistant Library` must be a real folder in the support folder, and its files regular files. Keeper does not follow symlinks there.

Locality (on device, home network or cloud) is computed from the endpoint's host, never read from the config. Fallback only moves toward the phone.

## Tests

```sh
swift test
```

Tests use synthetic text only. They run on macOS and on Linux (`swift:6.0-noble` in CI). FoundationModels code is behind `#if canImport(FoundationModels)` and an iOS 26 / macOS 26 availability check.
