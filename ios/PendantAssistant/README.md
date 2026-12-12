# PendantAssistant

Keeper's AI model layer, phases 1a and 1b of [keeper-ai-design.md](../../docs/keeper-ai-design.md).

- **`PendantModels`** holds the `ModelProvider` protocol, the declarative provider config and its layered merge, the registry, the router, the Apple on-device provider and the `Assistant Library` file helper. Phase 1b adds the parts that hold no network code: the outbound gate (`OutboundGate`), API keys in the Keychain (`KeychainCredentialStore`), the usage ledger with worst-case reservations (`UsageLedger`), the text-free activity log (`ActivityLog`), the logging helper (`AILog`), and the wire formats: a byte-level SSE parser and request builders and stream decoders for Anthropic Messages and OpenAI-compatible Chat Completions.
- **`PendantModelsTransport`** is the AI networking module, the only Keeper code allowed to make network requests (rule 4 of [iphone-app-plan.md](../../docs/iphone-app-plan.md)). Its sources live in `Sources/PendantModels/Transport`; see the README there. It holds the `URLSession` stream, the network provider with retries and budget reservations, and model listing and "Test key" for AI settings. Built with `KEEPER_AI_NETWORK_DISABLED` it compiles empty.
- **`PendantAssistant`** holds what features build on the model layer, with no network code: the hand-off composer and Shortcuts handlers (phase 2b), passage retrieval (phase 3a), and Ask's engine (phase 3b-1): `AskEngine` (retrieval, the shared source check right before each request, the on-device model, streaming, Stop and Retry), `AskCitations` (citation checking), `AskPrompts` (starter prompts and "Summarize…" templates) and `AskStars`. See §14 of the design doc. Phase 4a-1 adds the to-do engine: its types and store protocol (`Todos.swift`), chunking and the checking of every model item (`TodoExtraction`), due dates read from the spoken words (`TodoDueDates`), the on-device-only model source (`OnDeviceTodoModel`) and the Reminders engine (`TodoBook`); see §16 of the design doc. Phase 4a-2 adds what the Reminders tab shows (`RemindersBoard.swift`: the list filter, Suggested, the day groups on the phone's day, Done, the badge, the empty states, each state's actions, source rows and the play route); see §17. Phase 4b-1 adds the morning recap and scheduled prompts: schedules and their due times (`Recaps.swift`), the on-device-only model path, the extractive recap and the prompt run (`RecapEngine.swift`) and the engine the screens use (`RecapBook`); see §18. Phase 4b-2 adds what the Recaps screens show (`RecapScreens.swift`: the pages, history rows, an entry's page, stale-read withholding, the schedule list and editor draft) and the opt-in recap alert's plan, wording and tap route (`RecapAlerts.swift`); see §19.
- **`PendantAssistantStore`** is Ask's history, `Assistant Library/assistant.sqlite3`: chats, questions, answers with their citations, and stars; from schema version 2 (phase 4a-1) also the to-dos, their lists and sources. From version 3 (phase 4b-1) also the recap and scheduled-prompt schedules and their history. It is backed up and never deleted; a damaged or newer file is set aside. It builds on Apple platforms only (SQLite3) and ships inside the `PendantAssistant` product.
- **`PendantHistory`** (phase 6a-1) reads the owner's own Limitless export folders (`api_export.py` layout) and keeps them as read-only **Limitless history**: a folder reader that never follows links, never writes to the folder and caps every read (`LimitlessExportFolder`); a content-addressed store of verified Ogg audio (`HistoryAudioVault`); and the store `Limitless History/history.sqlite3` (`LimitlessHistoryStore`), with day, phrase and audio-interval lookups. It is apart from the recording archive, the ledger and `Assistant Library`. Every item's source is `limitless-history/<sha256>` (`ImportedHistorySource` in `PendantModels`), which the outbound gate, the hand-off composer and the shared source check refuse off the phone whatever the marks say. From phase 6a-2 it also holds what Keeper's read-only history screens decide (`HistoryScreens.swift`: routes that only an imported ID can open, one import at a time, stale reads and searches dropped, an entry's page with its search hit, and the on-device source check every screen item passes) and how an import runs and is reported (`HistoryImportFlow.swift`: the chosen folder's access held for the import and ended on every path, and the text-free report in plain words). Keeper's Today opens the history (`KeeperHistory.swift`, `HistoryViews.swift`). From phase 6a-3 it also opens a window's audio for playback on the iPhone (`HistoryPlayback.swift`): `LimitlessHistoryStore.playbackAudio(for:)` checks the window still holds the audio its `HistoryAudioLink` names, opens the vault file by descriptor without following links and checks its single link, size, Ogg start and SHA-256 through that descriptor, and returns `HistoryPlaybackAudio`, which reads only that open file in pieces of at most 1 MiB and has no URL or path. `HistoryAudioRow` lists windows once each with the dates they need, and `audioDayNames(timeZone:)` names the days audio covers. Keeper plays it with `PendantAudio`'s Ogg Opus player (`HistoryAudioViews.swift`). From phase 6a-4 its phrase search can be bounded to segments starting in an interval, and each hit carries its entry's end, for on-device Ask. It has no network code and no logging. See §20 to §22 of the design doc.
- **On-device Ask over Limitless history** (phase 6a-4, `PendantAssistant/AskImportedHistory.swift`). `AskEngine` takes an optional `ImportedHistoryReading`, a narrow read-only protocol Keeper adapts from its one lazy history store (`KeeperHistoryAskSource`), so `PendantAssistant` never imports `PendantHistory`. `ImportedHistoryRetriever` reads the history with the question's words, date scope and person scope through the store's bounded phrase search, each read with a deadline, and only while the history is ready at one revision. `ImportedHistoryPrivacy` passes every segment through `SourceCheck.filter(…, destination: .onDevice)`, keeps only well-formed imported IDs, and, pending the owner's decision, leaves out any entry that touches a day marked Private (`PrivacyMarks.privateDayStretches`, nil meaning unknown and failing closed). History and recordings share the on-device budget, labelled "Limitless history" in the prompt, the answer and its rows; every request that carries history names its imported IDs, so it can't leave the iPhone. Citations open the history's entry at the cited segment (`AskHistoryLink`, `AskSourceLink`); they can't be played or starred. Each segment sent, cited or not, is recorded with its position, hash and span, and a follow-up sends an earlier answer again only while every one is unchanged and touches no Private day. See §23 of the design doc.
- **`PendantModelsTesting`** holds `ScriptedModelProvider`, a fake provider that replays scripted events, errors, pauses and hangs. Tests and future feature code use it. The app does not link it.

The package depends on no other package. It must never import `PendantCore` or `PendantAudio`. `BoundaryTests` enforces that, keeps `URLSession`, `Network` and sockets inside `Transport`, keeps every Transport file behind the build flag, and allows logging only through `AILog`, which takes static strings, numbers and enums.

## Config

`Sources/PendantModels/Resources/providers.default.json` lists providers, models, endpoints, prices and per-feature routes. The owner's `Application Support/Pendant Keeper/Assistant Library/providers.user.json` is merged over it by id. To add a model, add an entry, for example:

```json
{ "schema": 1,
  "providers": [{ "id": "mac", "models": [{ "id": "llama3.3", "context": 32000 }] }],
  "routes": { "ask": ["mac/llama3.3", "apple/system"] } }
```

A provider or model can be removed with `"enabled": false`. A user file with an error is ignored as a whole, reported in Archive › AI settings, and the shipped defaults stay in use. Keeper never rewrites a rejected file, a newer schema, a file that repeats a key, or a file it cannot rewrite with every other byte unchanged. A route or switch change edits only its own value, and is refused if the result would be too large or otherwise rejected when loaded. Model IDs and prices were checked against Anthropic's and OpenAI's pricing pages on 2026-12-03 (see `ModelConfig.swift`).

Off-phone models need a price to be used, even with no monthly budget set, since an unknown cost can never be counted. A server you run sets zero on its provider, as the shipped `mac` entry does:

```json
{ "schema": 1,
  "providers": [{ "id": "desk", "kind": "openai-chat-completions", "name": "Desk", "baseURL": "http://desk.local:8080/v1",
                  "auth": "none", "discoverModels": true, "price": { "in": 0, "out": 0 } }] }
```

Prices may have `tiers` for long requests: `{ "in": 0.10, "out": 0.50, "tiers": [{ "aboveInputTokens": 100000, "in": 0.50, "out": 2.50 }] }`.

`Assistant Library` must be a real folder in the support folder, and its files regular files. Keeper does not follow symlinks there.

Locality (on device, home network or cloud) is computed from the endpoint's host, never read from the config. Fallback only moves toward the phone.

## Keys, budgets and the activity log

- **Keys** are Keychain generic passwords, never synced, readable only while the iPhone is unlocked unless a feature may use the cloud in the background, which makes the keys of the providers that feature routes to readable after the first unlock. Each key is bound to the origin (scheme, host and port) it was entered for, so a config edit that points a provider at another host, port or plain http never sends it there. Keys never appear in config files, logs or the activity log.
- **Budgets.** Before a request starts, the ledger reserves its worst-case cost (input estimate plus the output cap, at the highest price tier the input could reach) against the provider's monthly budget, so concurrent requests cannot overspend. Usage reported by the provider replaces the reservation. A model with no price is refused. A ledger file that cannot be read pauses paid models.
- **Activity log.** One entry per request: time, provider, host, model, feature, attempt, passage count, token counts, estimated cost and outcome. It holds no text.

## Tests

```sh
swift test
```

Tests use synthetic text only and never contact a provider: the transport tests answer every request with a `URLProtocol` stub and recorded synthetic SSE fixtures (`Tests/PendantModelsTransportTests/Fixtures`), and use made-up keys. They run on macOS and on Linux (`swift:6.0-noble` in CI). FoundationModels code is behind `#if canImport(FoundationModels)` and an iOS 26 / macOS 26 availability check; the Keychain store and its macOS test, which uses a temporary file keychain, are behind `#if canImport(Security)`.

`PendantAssistantStore` and its tests are behind `#if canImport(SQLite3)`, so on Linux they compile empty. On macOS:

```sh
swift test --filter PendantAssistantStoreTests
```

Its fault harness injects a full disk and a kill at every write step, to-do writes and the version 1 upgrade included; with `PENDANT_ASSISTANT_SMALL_VOLUME` set to a small mounted volume, it also fills a real disk (CI attaches a 16 MB one).

`PendantHistory`'s folder reader, format, audio vault and screen tests (`HistoryScreensTests`) run on Linux too. Its store and import flow (`HistoryImportFlowTests`) need SQLite3 and are tested on macOS:

```sh
swift test --filter PendantHistoryTests
```

Every history test builds its own synthetic export folder; none reads a real export.

To check that the package also builds without networking, as the app's build without `KEEPER_AI_NETWORK` does:

```sh
swift build -Xswiftc -DKEEPER_AI_NETWORK_DISABLED
```
