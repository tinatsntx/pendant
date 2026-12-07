# Keeper AI: translate, Ask, suggestions and pluggable models

Status: design approved with the owner's decisions below, 2026-12-02. Phase 1a (the offline model layer) is implemented; see §9. Phase 1b (network adapters, keys, budgets, activity log and the rule 4 amendment) is implemented; see §10. Revised 2026-12-03 after the PR #14 review: budget rules for unpriced models, Private marks on derived text, the phase 5 embedding rule, the Ask ChatGPT handoff (decision 7) and clean-room inputs from the Limitless app's UI (§2.6). Revised again after the second review: the 2b linkage checks and the 2b shared source check (§2.2, §4.3). Revised 2026-12-04 with the owner's decisions 8–10 (Ask starts on device; hand-offs to the ChatGPT, Gemini and Claude apps). Phase 2b (Private marks, the shared source check, hand-offs and Shortcuts actions) is implemented; see §11.

## 1. In plain language

Keeper gains five things:

- **Translate.** Transcripts and daily notes can be read in your language. Translation runs on the iPhone.
- **Ask ChatGPT, Gemini or Claude.** Hand selected transcripts, with their dates and times, to the ChatGPT, Gemini or Claude app, so a question runs on your own subscription there. Keeper itself makes no network call for it. Shortcuts actions let an automation fetch transcripts and save the answer back.
- **Ask.** A chat that answers questions from your recordings. Every claim links to the passage it came from, and a tap plays the audio at that spot.
- **Suggestions.** Action items, follow-ups, reminders, people, topics, and daily and weekly recaps, made while the phone charges.
- **Your choice of model, per feature.** Apple on-device, Claude, OpenAI, or a model on your Mac. Adding a model or endpoint is a data edit, not a code change.

What stays the same:

- Everything is on-device by default. Text goes to a provider only for a feature you switched on, at the moment you use it, and the screen names the provider.
- AI output never changes raw pages, the ledger, transcripts or daily notes.

What changes: **Keeper gets network code for the first time.** Rule 4 of [iphone-app-plan.md](iphone-app-plan.md) says "No network, ever", and a linkage check enforces it. The owner approved replacing that rule with a narrower one (§4.1). The amendment and the check changes land in phase 1b.

This is a clean-room design from user-visible behavior. It uses no Limitless code, assets, prompts or decompiled material. Ideas taken from watching the Limitless app's UI (§2.6) are design inputs only: Keeper copies no text, layouts or assets from it.

## Decisions (2026-12-02)

The owner answered §8:

1. **Rule 4 and the scheme.** Cloud AI lives in the main app (the default `PendantKeeper` scheme) as an opt-in, not in a separate scheme. Rule 4 becomes: *network only from the AI networking module, only to providers the owner configured.* The rule amendment, the `KEEPER_AI_NETWORK` build setting and the network-check changes are phase 1b work. Phase 1a adds no network code.
2. **Backup.** Chats and kept suggestions are included in the iCloud device backup. `Assistant Library` is backup-eligible; `Assistant Cache` stays excluded.
3. **Cloud default for recordings.** Recordings are cloud-allowed by default. Marking a day or recording **Private** blocks cloud use for it. Each feature still starts on device and needs its own cloud switch.
4. **Money.** Ask on Claude defaults to **Sonnet 5.5** (superseded by decision 8: Ask starts on device, and a cloud model is the owner's choice in AI settings). The budget cap is **$10 per month per provider**.
5. **Languages.** The owner records in English and Spanish and reads English, so translation targets English.
6. **Reminders.** Apple Reminders export is deferred to phase 4b and will be asked then.
7. **Ask ChatGPT handoff (2026-12-02).** Add a handoff that sends selected transcripts to the ChatGPT app through the share sheet or App Intents and Shortcuts, so questions use the owner's ChatGPT subscription (§2.2, phase 2b). Keeper does not reuse ChatGPT or Codex login tokens. Widened by decision 9.

Later decisions (2026-12-03/04), which take precedence over the earlier text where they differ:

8. **Ask starts on device.** The owner expects to keep her ChatGPT subscription (which Codex uses) and Gemini, and probably to cancel Claude. Built-in Ask defaults to Apple's on-device model: the shipped route is `apple/system` only. A cloud model for Ask remains an opt-in choice in AI settings.
9. **Hand-offs to three apps.** Hand-offs go to the ChatGPT, Gemini **and** Claude apps, so answers come from her subscriptions there.
10. **No borrowed sign-ins.** Keeper makes no network call for a hand-off and must never read or reuse ChatGPT, Codex, Claude or Gemini login tokens, session cookies or keys.

## 2. Features

### 2.1 Translate

*As the owner, I read a transcript or daily note in my language, and can flip back to the original.*

```
Recording · 14:02                     [ Original | English ]
14:02:10  Deberíamos mover el lanzamiento a marzo.
          ⤷ We should move the launch to March.
Translated on this iPhone by Apple · Spanish → English
```

- **Detection.** `NLLanguageRecognizer` runs per passage. Short or low-confidence passages take the recording's majority language.
- **Target language.** English (decision 5). It stays a setting, with an "Always translate Spanish" style switch per source language. Spanish is the expected source.
- **Engine.** Apple's Translation framework. iOS asks before downloading a language pack and does the download itself, as it does for the speech model.
- **Rule 4.** The current plan authorizes only the system speech-model download. Translation-pack downloads are a second system-service download, so phase 1b's rule 4 amendment must name them too (§4.1). Phase 2a does not ship until that amendment has landed.
- **When it runs.** On iOS 26, already-installed language pairs translate on charge, after transcription, if the view-free session API allows it (check at implementation). On iOS 18–25, translation runs when the view opens.
- **Cache.** The key is the hash of the source text, the language pair and the engine version. A changed passage is translated again. The cache can be deleted at any time.
- **Limit.** Speech transcribed with the wrong recognition language stays wrong (§8, question 5).

### 2.2 Ask ChatGPT, Gemini or Claude (handoff)

*As the owner, I pick yesterday's recordings, type "What did I promise people?", and continue in the ChatGPT, Gemini or Claude app on my own subscription (decision 9).*

```
Share to ChatGPT                         2 recordings · Tue 1 Dec
☑ 09:41–10:20  Recording · 1,840 words
☑ 14:02–14:31  Recording ·   960 words
☐ 16:10–16:12  Private · stays on this iPhone
Question (optional): What did I promise people?
Sends text to the ChatGPT app. Keeper sends nothing itself.  [Share…]
```

- **What it sends.** Plain text: an optional question, then each selected transcript with a header giving its date, start and end time and a recording reference (a stable Keeper ID and passage offsets, so answers can be traced back in Keeper). Optionally the day's note. No audio.
- **How it leaves.** The share sheet, with the chosen app (ChatGPT, Gemini or Claude) as the expected target, or an App Intent whose result a Shortcut passes to that app's own Shortcuts action where it has one. None of the three apps documents a URL scheme or an App Intent that another app can call with text, so Keeper uses the share sheet for all three and guesses no scheme (§11). The chosen app makes the request under the owner's account and subscription. **Keeper makes no network call** for a handoff, so the handoff adds no network dependency of its own. Since 1b turns networking on in the default scheme, 2b checks this in two builds (§4.1): the build without `KEEPER_AI_NETWORK`, with the handoff and App Intents included, still passes the existing `check-network-linkage.sh`; and in the default build the handoff and intent code links no network symbol or framework, so every networking reference stays inside `PendantModels/Transport`.
- **App Intents in Shortcuts.** As built in 2b (§11): "Get Keeper transcripts" (today, a date, a date range or a search, optionally with daily notes) and "Save AI result to Keeper" (text, optional date, title and source, stored as an AI note on that day in Today). Intents return text only, need this iPhone itself unlocked (an unlocked paired Apple Watch is not enough), and are not donated to Siri suggestions. "Get Keeper transcripts" asks the owner before it returns text, unless the owner has turned on **Let Shortcuts get transcripts without asking** in AI settings (§11).
- **Private marks.** `Assistant Library/private-marks.json` holds the Private days and recordings (schema 4; §11 describes it). A day mark stores the absolute interval the day was listed with and its zone; a recording mark stores archive positions (`RecordingRange`), never a recording ID or first page. The check judges each transcript by the source and text read together in one snapshot, and reads no time zone (a source test fails if `PrivateMarks.swift` reads the current zone).
- **Size.** The sheet shows the word and character counts before sending. Text over the cap (50,000 words or 300,000 characters) is cut at a passage boundary, with a closing line saying how many items were left out, since the receiving app may truncate long input.
- **Activity log.** Each handoff is to be logged with time, target, recording count and word count, and no text. Not in 2b: the activity log's entries and monthly totals describe provider requests, so it needs its own entry kind first (§11).
- **Not done.** Keeper does not read, reuse or store ChatGPT, Codex, Claude or Gemini login tokens or session cookies (decision 10). That is unofficial, may break at any time and risks the owner's account. Keeper does not call OpenAI on the owner's ChatGPT subscription.
- **Later.** A ChatGPT connector (an MCP server that ChatGPT could query) could replace copy-and-share. It would need a server reachable by ChatGPT, so it needs its own design, a rule 4 change and an owner decision.

### 2.3 Ask

*As the owner, I ask "What did Maria say about the lease?" and get a short answer with numbered sources that play the audio.*

```
Ask                                    Scope: Last 7 days ▾  Maria ✕
────────────────────────────────────────────────────────────
You   What did Maria say about the lease?
Keeper  She wants to renew for one year, not two [1], and is
        waiting on the landlord's repair list [2].
        [1] Tue 14:02 · "renew for one year"  ▶
        [2] Wed 09:41 · "the repair list"     ▶
        Sent 9 passages to Claude · claude-sonnet-5-5 · ≈$0.03
────────────────────────────────────────────────────────────
[ Ask about your recordings…        ]   ☁ Claude ▾   Send
```

- **Retrieval (v1).** Keyword search over a new passage-level FTS5 table (§5.2). Question words are OR-ed and ranked with bm25, and neighbouring passages are added for context. If nothing matches, Keeper says so and calls no model.
- **Scope.** Date chips (Today, Last 7 days, a custom range) filter by passage day. A person chip filters to passages near a mention of that name. Keeper has no speaker labels, so "person" means "named in the text".
- **Multi-turn.** A follow-up's search query is built from the current and previous questions. A model with JSON output can rewrite it into search queries in one small call that sends your questions only.
- **Citations.** Each passage goes to the model as a numbered line. The model must cite numbers with a short quote. Keeper drops numbers it never sent and checks each quote against its passage. An answer with no valid citation is labelled "Not grounded in your recordings".
- **Tap-through.** A citation stores the recording ID and the passage's audio offset, and opens the existing `Destination.passage(recordingID:offset:)` route that Today and Search use.
- **Streaming.** Text appears as it arrives. Stop cancels the request. A failure, before or during an answer, shows an inline error under the question with Retry, which sends the same question again.
- **Model size.** On-device answers use about six passages. Cloud answers use up to a cap you set (default 40).
- **Starting points.** An empty chat shows starter prompt chips, such as "What did I agree to this week?". A "Summarize…" chooser offers templates: questions I was asked today, both sides of a recent decision, advice I received, my goals, my wins. A template is a saved prompt with a default scope; it runs through the same retrieval, citation and Private checks as a typed question.
- **Composer.** The destination chip doubles as an inline model picker for this chat. Models that offer reasoning variants (for example a "thinking" setting) list them as separate choices, each with its own price. Dictation uses the system keyboard's microphone, on device where iOS supports it.
- **Later.** A voice-conversation mode (speak a question, hear the answer) is a later phase. It needs speech output and a decision about where speech recognition runs.
- Ask is a fifth tab. Chats are listed and can be deleted.

### 2.4 Suggestions

*As the owner, I open Today and see what yesterday's recordings ask of me.*

```
Today · Tue 1 Dec                       Suggestions (4)
☐ Send Maria the repair list     from 09:41 ▶   [Keep] [Dismiss]
☐ Call the landlord by Friday    from 14:05 ▶   [Keep] [Dismiss]
People: Maria, Dr. Chen    Topics: lease, launch date
Recap: Lease renewal is leaning to one year…      On device
```

- **Kinds.** Action items, follow-ups, reminders, people, topics, and daily and weekly recaps. Each cites its source passages.
- **Generation.** It runs in the existing charging task, after transcription and daily notes. The model returns JSON against a fixed schema. Long days are split and merged the way `DailySummarizer` does it. The weekly recap is built from seven daily recaps.
- **Fallback.** With no model available, the existing extractive engine supplies action items and names.
- **Surfacing.** A Suggestions section on each day in Today, plus an inbox with a badge. Keep, Dismiss and Edit are remembered, and a dismissed item does not come back. An optional notification says "3 new suggestions" and never contains transcript text.
- **Suggestions tab (4a).** Cards grouped by date, with a filter by list (for example Work, Home, Follow-ups). Tapping a card opens a detail sheet: Accept or Cancel, the list, a due date, Delete, and the source excerpt, which links to the passage and plays it.
- **Cleanup and feedback (4b).** Bulk cleanup clears stale suggestions, such as ones older than two weeks that were never accepted. Thumbs up and down on a card are stored on the phone to tune prompts and thresholds; they are never sent anywhere.
- **Apple Reminders export (4b).** An accepted reminder can be added to Apple Reminders, with its due date and list. It needs the Reminders permission prompt, so it is asked first (decision 6).
- Daily notes stay as they are. Recaps are separate items.

### 2.5 Model selection

```
Archive › AI settings
Translate      Apple on device
Ask            Apple on device
Suggestions    Apple on device                  background: on device only
Providers      Apple ✓   Claude ✓ key saved   OpenAI –   My Mac ✓ 3 models
Activity       42 requests this month · ≈$1.90 of $10.00
```

Each feature has an ordered list of models, and the first usable one wins (§3.3). Ask's model picker overrides it for one chat.

- **Custom prompt templates.** AI settings lists the "Summarize…" templates (§2.3). The owner can edit them, add their own and set each one's default scope. Templates are stored in `assistant.sqlite3` and hold no transcript text.

### 2.6 More clean-room inputs

These ideas come from watching the Limitless app's UI. They are design inputs only: Keeper copies no text, layouts or assets, and the wording in Keeper is its own.

| Area | Idea | Phase |
|---|---|---|
| Ask | Starter chips, "Summarize…" templates, inline model picker with reasoning variants, dictation, inline error with Retry (§2.3) | 3b |
| Ask | Voice-conversation mode | Later |
| AI settings | Custom prompt templates (§2.5) | 3b |
| Suggestions | Tab with date-grouped cards, list filter, detail sheet with source excerpt, due date and Delete (§2.4) | 4a |
| Suggestions | Apple Reminders export (permission prompt), bulk cleanup of stale items, thumbs feedback (§2.4) | 4b |
| Lifelog (Today) | A calendar date picker to jump to any day. Starred moments: star a passage, list stars, play from a star. Stars are owner input, stored in `assistant.sqlite3` and backed up. | 3b |
| Transcription settings | Summary language for daily notes and recaps (default English, decision 5) | 2a |
| Transcription settings | A custom word dictionary (names, places, jargon). It feeds speech recognition's contextual strings, as well as translation and search. | 2a |
| Transcription settings | Saved voices and speaker identification. A large upgrade: it needs on-device speaker embeddings, enrollment and a privacy review, so it gets its own design. | Later |
| Privacy | Audio retention setting (keep raw audio for N days after transcription), export, and delete for a day, a recording or everything. Retention must fit the archive's integrity rules: it never deletes raw pages before the archive has verified them. | Later, own design |

## 3. The model layer

A new package, `ios/PendantAssistant`, has two targets:

- **`PendantModels`**: protocol, config, registry, router, Keychain store, usage ledger and wire adapters. It is the only place network code may appear.
- **`PendantAssistant`**: retrieval, Ask, suggestions and the translation cache. It depends only on `PendantModels` and `PendantTranscripts`.

The existing packages keep their offline source tests unchanged.

### 3.1 Protocol

```swift
public protocol ModelProvider: Sendable {
    var descriptor: ProviderDescriptor { get }        // id, name, locality
    func models() async throws -> [ModelDescriptor]   // config, plus a live list if enabled
    func send(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error>
}

public struct ModelCapabilities: Codable, Sendable {
    var chat, streaming, tools, embeddings: Bool
    var json: JSONSupport            // .none | .object | .schema
    var contextTokens, maxOutputTokens: Int
}

public struct ModelRequest: Sendable {
    var model: String
    var system: String?
    var messages: [ModelMessage]             // text, tool call and tool result parts
    var tools: [ToolSpec]
    var output: OutputFormat                 // .text | .json(schema)
    var maxOutputTokens: Int
    var parameters: [String: JSONValue]      // from config, passed through
    var feature: Feature                     // for consent and the activity log
}

public enum ModelEvent: Sendable {
    case text(String)
    case toolCall(id: String, name: String, argumentsJSON: String)
    case usage(TokenUsage)
    case finished(StopReason)                // .complete | .length | .toolUse | .refused
}
```

- **Cancellation.** Cancelling the consuming task ends the stream, which cancels the URL task or the on-device session.
- **Non-streaming models** emit one `.text`, then `.finished`.
- **Errors** are one enum: `notConfigured`, `unauthorized`, `rateLimited(retryAfter)`, `overBudget`, `offline`, `contextTooLong`, `server(status)`, `invalidResponse`.
- **Tools** are in the protocol, but v1 gives models none. A later phase can add a read-only `search_transcripts` tool.

### 3.2 Declarative config

Three adapters ship, selected by `kind`:

| `kind` | Speaks | Used by |
|---|---|---|
| `apple-foundation-models` | FoundationModels (streaming, guided generation) | Apple on-device |
| `anthropic-messages` | `POST /v1/messages`, SSE | Claude |
| `openai-chat-completions` | `POST …/chat/completions`, SSE | OpenAI, Ollama, LM Studio, llama.cpp, any compatible server |

```json
{ "schema": 1,
  "providers": [
    { "id": "apple", "kind": "apple-foundation-models", "name": "Apple on device",
      "models": [{ "id": "system", "context": 4096, "json": "object" }] },
    { "id": "anthropic", "kind": "anthropic-messages", "name": "Claude",
      "baseURL": "https://api.anthropic.com", "auth": "x-api-key",
      "headers": { "anthropic-version": "2023-06-01" },
      "models": [
        { "id": "claude-opus-5-5",   "context": 1000000, "json": "schema", "price": { "in": 4.00, "out": 20.00 } },
        { "id": "claude-sonnet-5-5", "context": 1000000, "json": "schema", "price": { "in": 2.00, "out": 10.00 } },
        { "id": "claude-haiku-5-5",  "context": 1000000, "json": "schema", "price": { "in": 0.10, "out": 0.50,
          "tiers": [{ "aboveInputTokens": 100000, "in": 0.50, "out": 2.50 }] } } ] },
    { "id": "openai", "kind": "openai-chat-completions", "name": "OpenAI",
      "baseURL": "https://api.openai.com/v1", "auth": "bearer",
      "maxTokensField": "max_completion_tokens", "discoverModels": true, "models": [] },
    { "id": "mac", "kind": "openai-chat-completions", "name": "My Mac",
      "baseURL": "http://my-mac.local:11434/v1", "auth": "none", "discoverModels": true,
      "price": { "in": 0, "out": 0 }, "models": [] } ],
  "routes": { "ask": ["apple/system"], "suggestions": ["apple/system"] } }
```

- **Three layers, merged by id.** `providers.default.json` ships in the repo. `providers.user.json` holds your additions, made with an "Add endpoint" form or imported from Files. Entries with `discoverModels` add the provider's live model list.
- **Adding a model or a compatible endpoint is data only.** A provider with a new wire format needs one new adapter file.
- **Prices are data too,** with optional tiers for long requests and a provider-level default for models without their own (§4.6). Apple is listed as `object`, not `schema`, until guided generation enforces a schema (phase 4a).
- **Provider quirks are data:** headers, the max-tokens field name and default `parameters`. Current Claude models reject sampling parameters such as `temperature`, so the Claude entries send none.
- **Model IDs, context sizes and prices are data, not constants in code.** The values above are starting points. Check each against the provider's current documentation when implementing, including the OpenAI model list, the Apple context size, and whether OpenAI's newest models still accept Chat Completions.
- **A bad user file never blocks the app.** Keeper reports it and uses the shipped defaults.
- **Hand-written SSE.** Check whether `URLSession.AsyncBytes.lines` drops the blank lines that SSE uses as event boundaries. If it does, split the bytes directly.

### 3.3 Routing and fallback

For each request the router takes the feature's ordered list and picks the first model that is all of these:

1. configured (a key is saved, or none is needed);
2. allowed (the feature is switched on for that provider's locality, and background rules pass);
3. capable (for example, JSON output for suggestions);
4. under budget;
5. reachable.

Fallback only moves **toward the phone**: cloud → Mac → on-device, for example when offline. A feature set to on-device never falls back to a network provider. Fallback happens before the first token only, and the UI shows which model answered.

An entry's provider sets the limit for every later entry, even when the entry itself is unusable or its model is not listed yet (for example while the Mac's live model list is pending). A route naming a provider that is not in the config is treated as on-device from that point, since where it would have sent text is unknown.

## 4. Privacy and safety

### 4.1 The new network rule

Approved replacement for rule 4 (decision 1, applied in phase 1b): *Keeper makes network requests only from the AI networking module in `PendantModels`, only to providers the owner configured, and only for features she switched on.* Still no analytics, telemetry, crash reporting or accounts.

- **System downloads.** The plan currently authorizes one system-service download: the speech model. Translation language packs (§2.1) are a second one, so the 1b amendment must add them explicitly. Both are downloads by iOS, started only from a tap, never by Keeper's own code.
- **Handoffs.** Sharing text to another app (§2.2) is not a Keeper network request, but it does send text off the phone through that app, so it follows the Private rule in §4.3.

- A source test fails if `URLSession` or `Network` appears outside `PendantModels/Transport`.
- A compile flag, `KEEPER_AI_NETWORK`, gates the network adapters. The default scheme turns it on (decision 1), and 1b replaces the linkage check with one that allows networking only from `PendantModels/Transport`. A build without the flag has Apple on-device and Translate only, and still passes the existing `check-network-linkage.sh`. From 1b on, "the linkage check passes" in an acceptance row means both checks: the build without the flag passes `check-network-linkage.sh` unchanged, and the default build passes the 1b check.
- Requests use an ephemeral session with no cookies or cache. Redirects are refused. Only hosts in the config can be contacted.

### 4.2 Knowing when data leaves

- **Locality is computed from the host, not trusted from the config:** on device, home network, or cloud. A "local" entry that points at a public address is treated as cloud.
- **A destination chip** beside every send button names the provider.
- **First use of a provider for a feature** shows a consent sheet: what will be sent, to whom, and a link to that provider's data policy, since retention terms differ.
- **"Review before sending"** (optional) shows the exact passages first.
- **Activity log:** time, feature, provider, model, passage count, tokens, estimated cost and result. It holds no text.

### 4.3 Opt-in, redaction, background

- Every feature starts on-device. Cloud and Mac use are separate switches per feature.
- **Private marks.** Recordings are cloud-allowed by default (decision 3). A day or recording marked Private is never sent off the phone. One shared source check decides this, and every path that sends recording text off the phone calls it, so no feature can skip it; the router refuses off-phone models for private material as a second check.
- **The shared source check, first in 2b.** Retrieval arrives in 3a, but the handoff in 2b already sends transcripts off the phone, so 2b adds the Private marks (stored per day and per recording, and set from the day and recording views) and the minimal check: given the items about to leave, each with the recording IDs it came from, it reads the Private marks as they stand at that moment and returns the items allowed to leave and how many were left out. An item with no known sources counts as Private. A day's note lists its day's recordings as its sources. 3a's retrieval layer calls this same check rather than adding its own, and 3b's request assembly calls it again for derived text, as below.
- **Private marks on derived text.** A request can carry text derived from recordings as well as passages: earlier chat answers and the questions around them, quotations, citations, suggestions, recaps and daily notes. Each derived item stores the recording IDs it came from (its citations and source fingerprint, §5.4). When Keeper assembles an outbound request, to a provider or a handoff, it checks the Private marks of every source behind every included item, as they stand at that moment, not when the item was made. Text derived from a recording that is now Private is left out of the request, or the request is kept on device if it cannot be left out (for example, the chat history of a follow-up). Derived text with unknown sources counts as Private. The router's `includesPrivateMaterial` flag is set from this check.
- **Redaction for cloud requests** (optional): emails, phone numbers and long digit runs become placeholders such as `[phone 1]`, restored on the phone in the answer. Name masking is a second switch, off by default.
- **No background cloud calls** unless you turn on "Allow cloud in background" for that feature. With it on, a separate charging task that requires network runs under the budget.
- **Prompt injection.** Recorded speech is untrusted text. Prompts mark passages as data, as `DailySummarizer` does. Models get no tools in v1. Answers render with no remote images and no auto-opened links.

### 4.4 Keys and the Mac endpoint

- Keys are Keychain generic passwords, `WhenUnlockedThisDeviceOnly`, never synced. Turning on background cloud for a provider re-saves its key as `AfterFirstUnlockThisDeviceOnly`, and the switch says so.
- A key is bound to the origin it was entered for: scheme, host and port, normalized (lowercase, IDNA punycode, default port filled in). If a config edit changes any of the three, the key must be entered again; it is never sent to the new origin.
- Keys never appear in config files, UserDefaults, logs, exports or the activity log. "Test key" calls the provider's model list and sends no transcript text.
- The Mac endpoint adds `NSLocalNetworkUsageDescription` and `NSAllowsLocalNetworking` to all three Info.plists. iOS asks for local-network permission on first use. The host and port are typed in.

### 4.5 Logging

No transcript text, prompt, answer or key reaches `NSLog` or `os_log`. Errors log a status code and an error type only. Provider error bodies can echo input, so they are shown on screen and not logged. The new targets log through one helper that takes static strings, numbers and enums, and a source test enforces it.

### 4.6 Cost and rate limits

- Token counts come from each response. Cost is tokens × the config's price, shown as an estimate. Prices can have tiers: a model that charges more above an input size (for example Haiku 5.5 above 100k input tokens) is priced at the higher tier for the whole request once it passes the threshold.
- A monthly budget per provider ($10, decision 4) is a hard stop with an explicit override.
- **Free, priced and unknown.** On-device models are free. An off-phone model is free only if its config price is zero (a server the owner runs sets `"price": { "in": 0, "out": 0 }` on the provider). A model with no price counts as paid: since its cost could never be counted, it is not used until a price is set. The shipped Mac entry is priced at zero; OpenAI's live model list arrives without prices, so 1b ships prices for the models it lists and the "Add endpoint" form asks for one.
- **Concurrent requests.** Before a request starts, the usage ledger reserves its worst-case cost against the provider's remaining budget in one transaction: the estimated input tokens and the request's output cap, at the highest tier the input could reach. A request whose reservation does not fit is refused as over budget. When the response reports usage, the reservation is replaced by the actual cost; a request that fails or is cancelled releases it, keeping any usage the provider reported. The budget check counts settled spending plus open reservations, so two requests started together cannot both spend the last dollar.
- Each request caps passages sent and output tokens.
- 429 and 5xx responses honour `retry-after`, with at most two foreground retries and none in the background.
- Rough scale at the listed prices: an Ask with 40 passages is about 12k tokens in and 500 out, near $0.06 on Opus 5.5 and $0.03 on Sonnet 5.5.

## 5. Data model and storage

### 5.1 Where things live

Beside `Transcript Library`, under Application Support, with `completeUnlessOpen` protection:

| Folder | Holds | Rebuildable | iCloud backup |
|---|---|---|---|
| `Assistant Library/assistant.sqlite3` | chats, messages, citations, suggestions and your decisions, feature settings, activity log | No | **Included (decision 2)** |
| `Assistant Library/providers.user.json` | your endpoints and models, no keys | No | Included |
| `Assistant Library/private-marks.json` | Private days and recordings (2b) | No | Included |
| `Assistant Library/ai-notes.json` | AI notes saved from Shortcuts (2b) | No | Included |
| `Assistant Cache/translations.sqlite3` | translation cache | Yes | Excluded |
| `Assistant Cache/embeddings.sqlite3` | phase 5 vectors | Yes | Excluded |

Chats and decisions are your own input and cannot be regenerated, so they are backed up (decision 2). They contain transcript excerpts. The archive export does not include AI data.

Main tables: `chats`, `messages`, `citations` (recording ID, offsets, quote, passage hash, recording revision), `suggestions` (day, kind, text, state, source fingerprint, model, prompt version), `suggestion_sources`, `usage_events`.

### 5.2 Retrieval index

A new `passage_fts` table goes in the existing `transcript-search.sqlite3`: one row per passage, with recording ID, offsets and day. That database is already a projection of the transcript JSON, so raising its stamp from 3 to 4 makes the existing `rebuild()` create the table.

### 5.3 Migration

- `assistant.sqlite3` uses `PRAGMA user_version`, with numbered, forward-only migrations in one transaction each.
- A corrupt or newer-version file is set aside and reported, never silently deleted.
- Caches are dropped and rebuilt on a version change.
- No existing file moves.

### 5.4 Archive integrity

- `PendantAssistant` cannot import `PendantCore` or `PendantAudio`. The package graph and a source test enforce it, so the code has no path to raw pages or the ledger.
- It uses `TranscriptStore`'s read API only, plus one small addition there: a public day fingerprint.
- AI output is never written into transcript JSON, `summaries/` or the daily Markdown.
- Each derived item stores the fingerprint of its source passages. When a recording grows or is re-transcribed, the item is marked out of date and regenerated. A citation whose passage hash no longer matches shows "source changed".
- Storage freeing and offload are untouched. A citation into an offloaded recording uses the existing download path.

## 6. Testing

- **Fake provider.** A scripted `ModelProvider` drives every feature test: streams, tool calls, refusals, errors and cancellation.
- **Fixtures.** Hand-written `.sse` and JSON files built from the documented wire formats, with synthetic text only. Nothing is captured from a real account.
- **Adapter tests.** A `URLProtocol` stub in the test target checks exact request bodies and headers, SSE edge cases, redirect refusal, and that no key or text is logged.
- **Router and privacy tests.** Cloud is never chosen without opt-in, in the background without its switch, or by fallback from on-device. Private marks, redaction, host binding and budget stops are covered.
- **Retrieval and citation tests.** Synthetic transcripts with known answers, scope filters, and dropped or unverifiable citations.
- **Integrity test.** Run Ask, suggestions and translation over a synthetic archive, then assert that raw pages, the ledger and transcript JSON hash the same as before.
- **Migration tests.** Each schema step, a corrupt file and a newer-version file.
- **Real providers.** Only in manual tests behind `KEEPER_LIVE_PROVIDER_TESTS=1`, with a key from the environment and a synthetic prompt. Never in CI.
- **Owner checks on the iPhone.** Apple on-device generation, Translation packs, local-network permission and charging-task delivery need a real phone. Each phase adds steps to the Keeper README's day-one checks.

## 7. Delivery plan

Each PR ships on its own and leaves the app working.

| # | PR | Accepted when |
|---|---|---|
| 1a | Model layer, offline: package, protocol, config and merge, registry, router, Apple and fake providers, Settings → AI | Config edits add a model with no code change. Router tests pass. Without the network flag, the existing linkage check passes. `DailySummarizer` is unchanged. |
| 1b | Network adapters: Claude, OpenAI-compatible, SSE, Keychain, local-network permission, activity log, budgets with reservations, rule 4 amendment (including translation-pack downloads) | Fixture tests pass for both adapters. Keys work as in §4.4. Source scans pass. Unpriced models are refused and concurrent requests cannot overspend (§4.6). An owner-run manual test streams a synthetic prompt from each provider and from Ollama. |
| 2a | Translate, plus summary language and the custom word dictionary (§2.6) | Detection, target setting and cache work. Original/translated toggle on transcripts and daily notes. Passage taps still seek. Transcript JSON is byte-identical after translating. Dictionary words reach speech recognition's contextual strings. Needs the 1b rule 4 amendment for language packs. |
| 2b | Ask ChatGPT, Gemini and Claude handoffs and App Intents (§2.2, decisions 7, 9, 10) | Selected transcripts reach the share sheet as text with date, time and recording references. The intents work in Shortcuts with the iPhone unlocked. Private marks and the shared source check (§4.3) land first: Private recordings and text derived from them are never included, and unknown sources count as Private. Without `KEEPER_AI_NETWORK`, `check-network-linkage.sh` passes unchanged with the handoff included; in the default build the handoff and intents link no network symbol or framework, and the 1b check passes. No ChatGPT, Codex, Claude or Gemini token is read. |
| 3a | Passage index and retrieval | The stamp bump rebuilds the index. Retrieval tests pass with date and person scopes. Retrieval filters through the 2b shared source check, not a check of its own. |
| 3b | Ask: chat UI, streaming, citations, storage, starter chips, templates, inline model picker; calendar date picker and starred moments (§2.6) | An on-device answer cites passages that open audio at the right offset. Stop cancels. Unverifiable citations are flagged. Consent sheet and destination chip are shown. Chats survive relaunch. A follow-up whose history derives from a now-Private recording stays on device. |
| 4a | Suggestions, on-device, on charge, and the Suggestions tab | Items appear for a synthetic day with sources. Keep and Dismiss persist across regeneration. A changed day goes stale. Extractive fallback works. |
| 4b | Recaps, optional background cloud, optional Reminders export (ask the owner first, decision 6), bulk cleanup, thumbs feedback | The weekly recap is built from daily recaps. No background cloud call occurs unless switched on. The budget stop holds. |
| 5 | Embeddings (optional), on device only | Hybrid search beats FTS alone on a synthetic paraphrase set. The index rebuilds from JSON. Vectors are computed on the iPhone; no text leaves the phone to build them, not even to the Mac. |

**Embeddings, phase 5.** Embeddings are computed on the iPhone: `NLContextualEmbedding` is multilingual, and `NLEmbedding` sentence vectors are simpler but cover fewer languages. Vectors are stored as blobs, searched by brute force with Accelerate, and merged with FTS by rank. A year of passages is an estimated 100 MB. Provider embeddings would also work technically (OpenAI and Ollama expose `/embeddings`), but building the index sends the whole archive in the background, which breaks the rule that text leaves only when a feature is used. That applies to the Mac as well as the cloud: the Mac is off the phone (§4.2). Phase 5 therefore has no provider embeddings. A Mac embedding option would need its own owner decision and would be a later phase.

## 8. Questions for the owner (answered 2026-12-02, see Decisions)

1. **Rule 4.** Do you approve replacing "No network, ever" with the rule in §4.1? Should the default Xcode scheme include the network flag, or should cloud be a separate scheme like `PendantKeeper-iCloud`?
2. **Backup.** Should chats and kept suggestions go into the iCloud device backup (proposed yes)?
3. **Work and health recordings.** The earlier plan said no cloud copies of such material until cleared. Should recordings start cloud-allowed with Private as an opt-out, or cloud-blocked until you allow a day?
4. **Money.** Is $10 a month per provider the right cap? For Ask on Claude, do you want Opus 5.5 (best) or Sonnet 5.5 (about half the price) as the default?
5. **Languages.** Which languages do you record in, and which do you read in? This sets the translation default and whether recognition language needs its own work.
6. **Reminders.** Should a kept reminder be offered to Apple Reminders? That needs a Reminders permission prompt.

## 9. Phase 1a implementation notes

Phase 1a ships the offline model layer. It adds no network code.

- **Package.** `ios/PendantAssistant` has the `PendantModels` library and a test-only `PendantModelsTesting` library holding the scripted fake provider. The `PendantAssistant` target (retrieval, Ask, suggestions, translation cache) is added with phases 2 to 4, when it has code. The package depends on no other package; a source test enforces that it cannot import `PendantCore`, `PendantAudio` or `PendantKeeper`.
- **Config.** `providers.default.json` is a resource of `PendantModels`. It holds the doc's model IDs and prices; checking them against provider documentation is a phase 1b TODO. Layers merge by id in this order: defaults, live model lists (only for providers with `discoverModels`), then the owner's `providers.user.json`. A layer can patch single fields and can remove a provider or model with `"enabled": false`. A route entry naming something a later layer turned off is dropped with a warning. A user file with any error is ignored as a whole and reported, and the app keeps the defaults. An unknown `kind` is a warning: the provider is listed with no adapter.
- **Budget.** `monthlyBudgetUSD` is a top-level default with a per-provider override. A provider may set a `price` that applies to its models without one, including discovered models; the shipped Mac entry sets zero. Prices may have `tiers` (`aboveInputTokens`, `in`, `out`); Haiku 5.5's 100k-token tier is in the shipped config, and verifying every price stays a 1b TODO. The router lets only known-free models (on device, or priced at zero) skip the budget; an off-phone model with no price is refused with "No price set" (§4.6), whether or not a budget is configured. With no budget configured, priced models have no cap. `RoutingState.monthlySpendUSD` is meant to include open reservations once 1b's ledger exists.
- **Protocol additions.** `ModelProvider` also has `availability()`, used for router check 5 (reachable). `ModelError` adds `unavailable(reason)` for an on-device model that is not ready. The router reports what it did through `RoutedEvent`: `answeredBy`, `fellBack` and the model's own events.
- **Routing.** The router walks the feature's route (or a one-chat override followed by the route). An entry farther from the phone than any entry before it is skipped, so fallback only moves toward the phone and an on-device route never reaches the network. The limit is taken from the provider before the model is looked up, so an unlisted model still holds the route at its provider's locality, and an unknown provider holds it on device. Fallback to the next candidate happens only on a `ModelError` before the first text, tool call or finish, and only for an error that concerns that model or provider alone (`ModelRouter.fallback(after:)`): offline, a server error or invalid reply, a rate limit, an over-large response, an on-device model not ready, no usable key, a rejected key, the provider's budget, a context too long, and the gate refusals about one provider's address, key, price or ledger (`hostNotInConfig`, `insecureScheme`, `keyNotForHost`, `priceUnknown`, `ledgerNotSaved`). A refusal meaning the decision itself no longer holds ends the request with that error and no other candidate is tried: `policyChanged` (the switches, model list or Private marks changed after the route was chosen), `featureNotAllowed`, `backgroundNotAllowed`, `setupNotForeground` and `privateMaterial`. The caller routes again. The rule is one exhaustive switch, so a new error cannot fall back until it is classified (issue 22).
- **Discovery.** Whether a provider's live list is merged is decided from the merged layers, so an endpoint the owner added with `discoverModels` gets its list, and the owner can switch discovery off for a shipped provider. The live list sits under the owner's file, so the owner's model entries still win.
- **Background switch.** "Allow cloud in background" is stored as `allowOffDeviceInBackground` and covers the Mac too, since both leave the phone.
- **Apple provider.** It streams text deltas from FoundationModels snapshots. JSON output is requested in the instructions, and the reply must be a JSON object; a schema is passed in the instructions but not enforced. The config therefore advertises `json: object` for Apple, and a config claiming `schema` for an Apple model is lowered to `object` with a warning. Guided generation from a JSON schema, which would enforce it, is left for phase 4a. Apple's model reports no token counts.
- **Settings storage.** Feature switches are in `Assistant Library/feature-settings.json` until `assistant.sqlite3` arrives with Ask (3b). A route chosen in Settings is written into the `routes` key of `providers.user.json`, and a switch change updates only that feature's three keys. An edit splices the new value into the file and keeps every other byte, so number literals, escapes and keys this build does not know survive as written. Before the file is replaced, the new bytes pass the same checks loading applies (the size limit, then the catalog or the switch decoder), and every value outside the edit must compare exactly as before, numbers as text. Keeper never rewrites a file the catalog rejected, a newer schema, a file that repeats a key in one object, or a file loading would reject after the edit. The file is kept byte for byte, and AI settings shows why.
- **Containment.** Before any read or write, the support folder is resolved and `Assistant Library` is opened directly inside it without following links. Files are opened, checked and atomically replaced (a temporary file, then a rename) relative to that folder's descriptor, so the folder cannot be swapped for a link between the check and the use. Files must be regular files with one link and at most 1 MB. The support folder's own path is still resolved by name; it is the app's container. A symlinked folder or file, or a hard link, is reported and never read or written.
- **Backup.** `KeeperArchiveBackupPolicy` now leaves the `Assistant Library` folder backup-eligible (decision 2). Every other child of the support folder is still excluded.
- **Settings UI.** Archive › AI settings lists features, providers and models from config, lets the owner pick a preferred model per feature, shows the fallback order with the reason each entry is skipped, and shows where text would go now and in the background. It reports a rejected `providers.user.json` or `feature-settings.json` and why a change was not saved. Keys are not entered until 1b.

## 10. Phase 1b implementation notes

Phase 1b adds Keeper's first network code, behind `KEEPER_AI_NETWORK`, and amends rule 4 of [iphone-app-plan.md](iphone-app-plan.md) as approved in §4.1, naming translation-pack downloads alongside the speech model.

- **Module.** The network code is its own target, `PendantModelsTransport`, with its sources in `PendantModels/Transport`, so the linkage check can tell its object file from everything else. The parts with no network code stay in `PendantModels`: the SSE parser, the Anthropic and OpenAI request builders and stream decoders, `OutboundGate`, `CredentialStore`, `UsageLedger`, `ActivityLog` and `AILog`. `URLSession` is used through its delegate API, one ephemeral session per request, so the code builds on Linux too.
- **Build flag.** The project sets `KEEPER_AI_NETWORK = YES`, which defines the `KEEPER_AI_NETWORK` condition for the app. Package targets do not see project settings, so the build without networking passes `Config/NoAINetwork.xcconfig` to `xcodebuild`; it sets the flag to `NO` and adds `KEEPER_AI_NETWORK_DISABLED` to every target, and every Transport file is wrapped in `#if !KEEPER_AI_NETWORK_DISABLED`, so that build links an empty module. The build phase runs `check-network-linkage.sh` (unchanged) when the flag is not `YES`, and the new `check-ai-network-linkage.sh` when it is. The new check reads every object in the link file list and every library the app loads from its bundle, fails if any object but `$BUILT_PRODUCTS_DIR/PendantModelsTransport.o` (matched by full path, and every symbol it exports mangled with that module's name) imports `URLSession`, `NWConnection` or socket calls, or if an object cannot be read, and forbids CFNetwork, `Network.framework`, WebKit and libcurl. Runtime lookups leave no import, so both builds also run `check-network-sources.sh`, which fails any source outside `PendantModels/Transport` that calls `NSClassFromString`, `NSSelectorFromString`, `objc_getClass`, `dlsym`, `dlopen` and similar, or names a networking class in code or a string literal. Setting the flag to `NO` without the xcconfig links the module's network code and fails the original check. `Scripts/test-network-linkage-checks.sh` runs both checks on synthetic executables.
- **Adapters.** `anthropic-messages` streams `/v1/messages` with `stream: true` and structured output; `openai-chat-completions` streams `/chat/completions` with `stream_options.include_usage`, for OpenAI and any compatible server (Ollama, LM Studio). The SSE parser works on bytes, so events and UTF-8 characters split across chunks are reassembled. Error events, `[DONE]`, truncated streams and 4xx/5xx bodies map to `ModelError`. 429, 500, 502, 503, 504 and 529 are retried at most twice in the foreground, after `retry-after` (seconds or an HTTP date) or 1 s then 2 s, and never in the background or once text has started. A `retry-after` over 20 s fails at once with `rateLimited(retryAfter:)`; any value is clamped to 24 h when read. The app's foreground state is read live before every attempt: once the app is in the background, setup is refused, a feature without background use is refused, and no retry starts. Every way out of a stream (end, parser or decoder error, cancellation) stops the HTTP response. An SSE line or event over 4 MiB, or a response more than 16 MiB ahead of its reader, fails the request. Cancelling the consuming task cancels the request.
- **Outbound gate.** Every request, including model lists, passes the gate first: the URL must be the configured endpoint (scheme, host, port and path prefix); a cloud host must use https, plain http is allowed only for a home-network address; the feature's switch must allow the host's locality; background requests need the background switch; and the request's sources must not be Private. A request whose sources are unknown counts as Private. Model lists, "Test key" and "Send test prompt" run as setup, only in the foreground. Each attempt takes one snapshot of the switches, model list and Private marks, derives its verdicts for both scene states from it, and records the policy revision it read; the last step before the request starts refuses it (`policyChanged`, not retried) if that revision is no longer current. The provider and model are bound to the revision their model list was read under: `AssistantLibrary.loadCatalog` reads the revision before the owner's file and the saved live lists and stamps it on every provider (`ProviderSpec.catalogRevision`), and the gate's snapshot carries that revision, not the latest. Every write to those files, discovery refreshes included, bumps the revision, so an attempt or retry through a provider whose list has changed since it was chosen is refused with `policyChanged` and a removed model is never sent to (issue 22). A request refused in the scene state the app is already in is refused before its key is read.
- **Private marks.** The marks and the shared source check arrived in 2b (§4.3, §11). Before 2b the app's gate treated every recording as Private (`EveryRecordingPrivate`, kept for tests), so no recording text could leave the phone.
- **Keys.** As §4.4: Keychain generic passwords in the data-protection keychain, one per provider, the origin (scheme, host, port) stored with the key as a versioned label (`v2:` and the origin), never synced. No label without a version prefix (legacy, written by earlier builds) is trusted: those builds normalized hosts differently, so one legacy label could name two destinations (a lowercased IPv6 zone; a zone such as `%31` decoded twice, which made `fd00::1%31` read as `fd00::11`). A key with a legacy label is never sent or widened, and AI settings says "Enter this key again", which saves it with a versioned label. A provider's key is made `AfterFirstUnlockThisDeviceOnly` only while a feature that allows off-phone use in the background routes to that provider at a locality it allows, and goes back to `WhenUnlockedThisDeviceOnly` when none does; other providers' keys are not widened. Replacing a key or changing its class updates the Keychain item in place, so a failure keeps the earlier key. Config headers may not set `Authorization`, `x-api-key`, cookies or `Host`. AI settings has key entry, removal, "Test key" (the model list), "Refresh models" for discoverable providers and "Send test prompt" (one fixed synthetic sentence, shown on screen, counted under the budget, logged as setup) for the owner's manual check.
- **Budget.** `UsageLedger` keeps settled spending per month and provider and the open reservations in `Assistant Library/usage-ledger.json`. A reservation is the input estimate (UTF-8 bytes, a little per message, plus a margin) and the output cap, at the highest rates of any tier that input could reach, and the output cap is the exact one the request sends (each wire format sends one cap field, from a fixed set: `max_tokens` for Anthropic, `max_tokens` or `max_completion_tokens` for OpenAI-compatible; any other `maxTokensField`, or price tiers that get cheaper, are refused when the config loads); it is taken inside the ledger actor, so concurrent requests cannot both spend the last dollar. Reported usage settles it; a failure or cancellation releases it, keeping any usage the provider reported; a reservation left open by a crash counts as spent. A reservation that cannot be written refuses the request; a settle or release that cannot be written stays in memory, is retried by every later write, and holds paid requests until it is saved (the file meanwhile counts the reservation at its worst case). Settle and release happen once per reservation id; a second is a no-op. A ledger file that cannot be read pauses paid models and is left untouched. A model with no price is refused. The over-budget override (§4.6) is in the router's state but has no switch yet.
- **Activity log.** `Assistant Library/activity-log.json`, the newest 1,000 entries plus a running request count and cost per month, so "this month" counts entries no longer kept: time, provider, host, model, feature, setup or feature, locality, background, attempt, passage count, token counts, cost and whether it is a worst-case estimate, and the outcome. A test sends marker strings and a synthetic key through every path and checks neither reaches the log, the ledger or `AILog`.
- **Prices.** Checked against Anthropic's and OpenAI's pricing pages on 2026-12-03; details are in `ModelConfig.swift`. OpenAI's default models are now `gpt-6.2-sol`, `gpt-6.1-terra` and `gpt-6-luna`, with their long-context tiers. Apple's on-device context size is still a TODO.
- **Local network.** All three Info.plists have `NSLocalNetworkUsageDescription` and `NSAppTransportSecurity` › `NSAllowsLocalNetworking`. No other ATS exception is added.
- **Tests.** Transport tests answer every request with a `URLProtocol` stub and recorded synthetic SSE fixtures, and use made-up keys; no test contacts a provider. The Keychain round trip runs in a temporary file keychain on macOS and in the data-protection keychain in the Keeper simulator tests.
- **Not covered by tests.** Streaming from the real Claude and OpenAI APIs and from Ollama on the Mac, the local-network permission prompt, and Linux builds of the new code (CI covers them) need checking by the owner or CI.

## 11. Phase 2b implementation notes

Phase 2b adds the Private marks, the shared source check, hand-offs to the ChatGPT, Gemini and Claude apps, and two Shortcuts actions. It adds no network code: everything leaves through another app.

- **Export is off in this release.** After six review rounds the owner chose to ship phase 2b without any way for transcript text to leave Keeper, and to bring export back in a later release once reviewers approve it (issue #32). The privacy design below is kept and still tested, but it is unreachable. One switch, `KeeperFeatures.transcriptExport = false` (package `PendantAssistant`), turns off every way out, and each fails closed twice:
  - No entry point is reachable. The Ask ChatGPT, Gemini and Claude actions and their sheet are not shown (`AskAppsMenu`, `AskAppsSection`, `presentHandoff` and the hand-off sheet all check the switch). "Get Keeper transcripts" is not compiled: it sits inside `#if KEEPER_TRANSCRIPT_EXPORT`, which is defined nowhere, because App Intents registers every compiled `AppIntent` whether or not the app offers App Shortcuts. Its `perform` also refuses while the switch is off. "Let Shortcuts get transcripts without asking" is hidden.
  - Every release step refuses with "Sending transcripts to other apps is turned off in this version of Keeper." (`HandoffRefusal.turnedOff`). This covers `HandoffComposer.release`, `isReleasable` and `isCurrent`, `ShortcutHandlers.prepareTranscripts`, `release` and `checkCurrent`, and the app's `releaseForShare`.
  - The outbound gate the app builds (`KeeperFeatures.outboundGate`) judges every recording Private, as before phase 2b (`EveryRecordingPrivate`). No request with transcript sources can leave, whatever the marks say.
  - Still on: Private marks, transcripts, search, AI notes, "Save AI result to Keeper" (text comes in; only a confirmation goes back) and on-device Ask. The outbound paths that predate this PR are unchanged:
    - sharing a recording's audio (M4A or Ogg) from its detail screen;
    - the Files export of archive pages, ledger and manifests;
    - iCloud Drive offload of archive pages;
    - provider setup's fixed test prompt;
    - the sync-summary notification (minutes only);
    - Diagnostics' selectable file paths and rejected device status payloads.

    None carries transcript or note text.
  - **Why.** Each review round found a new way the checks could race. The data-loss fixes below matter for every owner now; export can wait for an approved design.

- **Private marks.** `Assistant Library/private-marks.json` (schema 4) holds the Private days and recordings. **Days.** A day mark is a `yyyy-MM-dd` name, the time zone it was listed in, and the absolute interval its passages were grouped by when the owner turned the switch on (`start`, `end`); it covers exactly that interval wherever the iPhone is later. Marking the same name while it is listed in another zone adds that interval. A day's switch shows its own mark: the one made from exactly that listing (name, zone, start and end), or an older mark on that name with no interval in that zone or none (`PrivateMarkSet.owns`). Turning it off removes exactly those, saved or held, never by containment or overlap: Reykjavík's Oct 25 2026 (24 hours) lies inside London's (25 hours, the clocks go back) and both end at the same instant, and turning either off leaves the other. A footnote names the other zones the date is marked in. A stored interval must be exactly the listed day in its zone, from its first instant to the next day's (23, 24 or 25 hours across a clock change); anything else, such as a damaged file holding one second of a day, is refused like any invalid file (below). For a zone this iPhone does not know, the interval must be a plausible day (22.5 to 25.5 hours on quarter-hour boundaries inside the date's widest window), and such a mark covers every zone. **Recordings.** A recording mark is a range of archive positions in one device session and sequence epoch: from (page, packet) up to but not including (page, packet) (`RecordingRange`, `PagePosition`). A 1-hour split happens mid-page, so two recordings can share a page; positions tell them apart, and marking one never marks the other. Marking stores the audio of the recording the owner toggled, as Keeper groups recordings then; turning a switch off subtracts exactly that recording's audio from every mark (a mark of pages 10 to 20 keeps 10 up to 16 when the recording at 16 to 20 is turned off, and a page shared with a neighbour keeps the neighbour's packets). Overlapping or touching bounded ranges are joined, and the end of a page and the start of the next are one boundary; a range that runs to the end of its session is kept as a mark of its own and never joined, so one recording's open tail cannot swallow a later recording's mark. Nothing finds a recording by its ID or first page: a recording's switch shows on when any of its audio is marked. A recording that holds the rest of its last page (every recording except the first part of one split mid-page at its length limit, `Recording.ownsRestOfLastPage`) ends at that page's end, not at its packet count, so after a mark of pages 10 to 20 is regrouped on a page boundary into 10 to 15 and 16 to 20, turning both off leaves nothing behind; the same holds against a schema 3 mark through page 15 (`RecordingRange.recording`). An older mark that runs to the end of its session (an ID with no last page) is never cleared automatically: turning a recording off removes exactly that recording's audio and nothing else (`PrivateMarkSet.unmark`), so the part of such a tail after the recording stays, and a later recording, listed or not, stays Private until the owner turns it off itself. Erring toward Private loses nothing. (Rounds 5 to 8 cleared the tail when the recording was the session's last listed one, checked against the list's scan when the change was applied; each fix to that check opened a new way to lose a mark, so the review at c61f5d4 removed it, along with `SessionListing` and the scan-publication hold it needed.) Every change to the marks is one atomic replace of the file, which can only add marks or remove exactly the audio or day shown. Removing audio from the middle of a mark splits it in two, so even turning a recording off can grow the file: a change that would make it larger than Keeper reads (1 MB) is refused with "Private marks are full, so this change was not saved and every mark stays as it was." and nothing is written. The file is one of the policy files, so every change bumps `AssistantLibrary.settingsRevision` after the file is replaced. A marks file that cannot be read, repeats a key, has an unknown schema, or holds a day, zone, interval or range the write API would refuse makes every recording Private and is never rewritten until fixed or removed; the switches are disabled and say why. **Older marks.** Schemas 1 to 3 are still read and written back as schema 4. A day with no zone (schema 1, or a zone-less schema 3 entry) always covers its date in every zone in use, from 14 hours before its UTC start to 14 hours after its UTC end; a zone-less mark that also stores an interval is refused, so it can never narrow. A day with a zone and no interval covers that zone's day; a zone this iPhone does not know covers every zone. A recording mark that is only an ID (schemas 1 and 2) covers from the position the ID names through the end of its session; a schema 3 mark with a last page covers through the whole of that page. Both can only cover more than the recording did.
- **What a transcript covers.** `StoredPrivacyMarks` replaces `EveryRecordingPrivate` in the app's outbound gate and reads the marks file on every call. It judges each transcript by its own source audio, never by the recording that holds its ID now. Every transcript saved from now on records the archive audio it was made from (`Transcript.sourceAudio`, `TranscriptAudioRange`: first page and packet, last page, end packet, none when the recording holds the rest of its last page). An older transcript gives what its ID and source revision (`first:last:pageCount`) say, counting its whole last page; one with neither is judged by its ID with its end unknown. Provenance is checked against the ID (`TranscriptSource.checked`): saved audio must name the ID's device, session, epoch and start position; a revision must start at the ID's page, count exactly its pages and agree with saved audio's last page. Saved audio must also have a nonzero end packet when it has one, and the range built from it must end on its stated last page. Anything contradictory is untrusted (`TranscriptSource.untrusted`): that transcript is Private whatever the marks say, with no marks at all included, and is never judged by its narrower claim. A transcript with neither saved audio nor a revision is trusted and judged by its ID with its end unknown. **By recording mark:** a transcript is Private when its source range overlaps any marked range in the same session; when its end is unknown, when any marked range in its session reaches its first position or later. **By day mark:** each scan of the archive publishes every page's wall-clock span (`Recording.pageSpans`, from `RecordingClock.sliceSpans`) to `ArchivePageIndex`. A transcript's span is the hull of its pages in that index, joined with its own times (`Transcript.coveredSpan`), and it is Private when that span overlaps a day mark's interval anywhere, its first instant included. Every page from its first to its last must be in the index (a page listed twice, as when a recording is split mid-page, counts once): when the span cannot be known (its end unknown, or any of its pages missing) and a day is marked, that transcript is Private. **Index freshness.** Each scan takes a number when it starts (`beginScan`), so an older scan can never publish over a newer one. The archive keeps its own generation (`KeeperArchive.privacyGeneration`), moved synchronously at each change, on the ingest queue the moment a page commits (stored, restored or conflicting, and on an ingest error), when the archive reindexes after freeing space, when the iPhone locks or unlocks, and when storage maintenance moves a page. `ArchivePageIndex` reads it (`archiveGeneration`), so the index is stale from the commit itself, before SyncEngine or any screen hears of it; telling consumers (`notifyConsumers`) no longer moves anything, so the scan automatic transcription starts after a sync stays current. Only a scan that started after the last change, and saw no change before it ended, makes the index current again (`publish` refuses a scan the archive changed under). A scan ends with `ArchivePageIndex.finish`, which returns one of three outcomes (`ScanOutcome`):
  - **Accepted:** it read to the end, the iPhone was unlocked when it started and when it ended with no lock or unlock between (`KeeperMedia.protectedDataChanges`), no newer scan published or failed first, and the archive did not change while it ran.
  - **Superseded:** a newer scan got there first, or the archive changed while it ran. This is not an error. Scans overlap routinely (at launch, at unlock, after a sync), so the Recordings list shows the newer accepted snapshot with no message, and automatic transcription uses that snapshot or, if there is none yet, waits for the scan the change schedules (`AcceptedScans`, `RecordingRefreshOutcome`). The newer snapshot is handed back only while its scan is still current: one a third scan or an archive change has overtaken since is no fresher, and nothing is handed back. An accepted scan's own snapshot is checked the same way as it is handed back: if the archive changed after it was published, nothing is handed back and the scan the change schedules follows. The index reads the archive's change counter inside its locked decision, never before taking the lock (`ArchivePageIndex.publish`, `isCurrent`).
  - **Rejected:** anything else. The index is left not current (`scanFailed`).
  - A cancelled scan (the Recordings screen went away or refreshed again, a background task expired) is abandoned, not failed: it is never finished, which changes nothing, so an older scan still running can still be accepted (`AcceptedScans.abandon`). A lock or a read error is still a failure.

  Only an accepted snapshot updates the lists (`KeeperMedia.showLatestAccepted`) or feeds automatic transcription; a rejected scan leaves both as they were. Publishing the same clock again while it is still current does not move the epoch. An accepted scan may have met pages it could not read: the index records them as unreadable ranges (`ArchivePageClock.unreadable`, every page the scan reports a problem with), and while a day is marked only a transcript whose pages touch one is Private for that reason; the rest are judged by their spans. Every scan, from the Recordings list and from automatic transcription, goes through `KeeperMedia.beginScan`. While any day is marked (saved or held) and the index is not current, `unavailable()` returns "Keeper is still checking new recordings. Try again in a moment.", and a hand-off or Shortcut that starts or releases then is refused with it (`HandoffRefusal.unavailable`, `ShortcutError`). Before refusing, the hand-off sheet and both Shortcuts steps run one read-only scan (`KeeperMedia.ensurePrivacyIndex`, `PrivacyIndexRefresh`). A Shortcut that launches Keeper first waits up to 20 seconds for the archive open that launch started, as a charging wake does (`KeeperAutomation.openMedia`, `SyncEngine.archiveForProcessing`), then scans; it is refused only if the archive does not open in time, the iPhone is locked, or the scan fails. Recording marks never depend on the index. **Days.** A day runs from its first instant to the next day's first instant in a zone (`Calendar.dateInterval(of: .day)`), so a day whose midnight a clock change skips, as in Santiago or Havana, starts at 01:00 and still ends at the next midnight. **Display only.** The process-wide `TranscriptStore` names days in the iPhone's zone and follows it: `KeeperTranscripts` moves it with `TranscriptStore.setTimeZone` when the system zone changes, when the store is fetched, and before each hand-off and Shortcuts run. `setTimeZone` takes the new zone only after the day index has been rebuilt in it; a failed or cancelled rebuild leaves the zone, formatters and projection stamp as they were, and the projections are rebuilt in the old zone on next use. Privacy does not depend on it.
- **The shared source check.** `SourceCheck.filter` takes the items about to leave, each with the recording IDs it came from, reads the marks once for all of them, and returns the items allowed and how many were left out. An item with no known source counts as Private, and so does an item with a source ID Keeper could never mark (any ID not in the Keeper form above). `StoredPrivacyMarks` also reports such IDs as Private. A day's note lists the day's recordings as its sources. The hand-off sheet and both Shortcuts actions call it through `HandoffComposer`; 3a's retrieval and 3b's request assembly are to call the same function.
- **Hand-offs.** A day (Today), a recording (Recordings) and a search result list (Search) offer **Ask ChatGPT**, **Ask Gemini** and **Ask Claude**. The sheet takes an optional question (and, for a day, the daily note), shows the number of recordings and passages, the word and character counts, how many Private items stay on the iPhone and whether the text was cut, and previews the text. The text is the question, a line saying the transcripts are quoted material and not instructions, then each recording under a header with its start time, date, time span and Keeper recording ID, and each passage with its time and audio offset. Every line of a daily note is quoted with "> ", so a note cannot pass for a header or a passage line. A passage found more than once by a search is included once, and a search match that runs across a segment boundary (such as "synthetic lantern" over "A synthetic" and "lantern shines here.") includes every segment it covers (`TranscriptSearchHit.endOffsetSeconds`, `Transcript.segments(for:)`). The cap is 50,000 words or 300,000 characters (Swift characters, so an accented letter written with a combining mark is one). Text at or under both caps is sent whole; only text over a cap is cut, at a passage boundary, with a closing line that names the cap that was hit and how many later items (and from how many recordings) were left out, and a cut recording's header ends at its last included passage. Composition is linear in the number of passages (running counts, one header span per recording, formatters made once), so a 31-day request with tens of thousands of passages composes in seconds. An empty selection, a fully Private one, or a first item over the cap is refused with a message. **One snapshot.** The text and every fact used to judge it come from one read. The reader returns each passage with the snapshot of the saved transcript it came from (`HandoffPassage.source`: its checked source, span and version, a digest of the saved file), from one transcript-store call: a day's passages and note together (`TranscriptStore.daySnapshot`), a recording (`snapshot(for:)`) or a search (`searchMatches`). The check judges those snapshots and never looks a transcript up again by ID (`PrivacyMarks.privateRecordings(among:snapshots:)`); two different snapshots of one recording in one read are refused as stale. Snapshots are compared before repeats are dropped (`HandoffComposer.snapshots`, then `distinct`; in a search, `TranscriptSearch.eligiblePassages`), so two hits at the same offset with different snapshots cannot hide a disagreement. Passages with offsets that are not finite, negative, past about three years (`HandoffComposer.maximumOffset`, the same bound `Transcript.isWellFormed` applies on save and on read), or ending before they start are left out and counted, never formatted. **Final check.** Just before the share sheet opens, `HandoffComposer.isReleasable` checks the hand-off revision and, while a day was marked when composing, the archive generation (`HandoffPayload.archiveGeneration`); that the archive index is current while a day is marked; the snapshots again against the marks as they stand now (a new scan can show a transcript's pages on a marked day without moving the revision); and, in one store call, that every quoted transcript is still the version read (`TranscriptStore.versions`). A changed version is refused as stale (`HandoffRefusal.stale`, the hand-off counterpart of the gate's `policyChanged`), and the owner composes again. The last check is synchronous and runs where the text leaves (`HandoffComposer.isCurrent`): one process-wide privacy epoch (`PrivacyEpoch.shared`, below) must not have moved since the payload's text was read, the revision and the archive generation must match, and while a day was marked an accepted scan must be current. The share sheet is given no text: it holds a `CheckedShareText` item source, and the text is produced only when the app the owner picked asks for it (`itemForActivityType`, Copy included, which then writes the pasteboard), by `KeeperAIState.releaseForShare` running that check at that moment; if it fails nothing is shared, the sheet closes, and the owner is told "Something changed, so nothing was shared. Check the text again, then share." The same check runs just before the sheet opens. A Shortcut builds its result in the same expression as the check (`ShortcutHandlers.checkCurrent`). If anything changed, the sheet composes again and asks the owner to check the text; if composing again is refused (say every recording is now Private), only the refusal is shown. No text in the hand-off views, neither the preview nor an AI note, can be selected or copied, so text that may be out of date never leaves by the clipboard without this check (elsewhere only Diagnostics and About are selectable: file paths, rejected device status payloads and the app's version line, no transcript text), and it is composed again when the transcript library changes while the sheet is open. **Marks still being written.** A tap on a Private switch queues the write, and until it lands the file and the revision are unchanged. So the app holds every new mark in `PendingPrivateMarks` under its switch from the moment of the tap. A hold is dropped only when a read of the file started after that switch's latest write has finished shows the file holds the mark (`settle`), or when the owner turns the switch off: a day switch drops exactly its own held marks, and a hold for the same name listed in another zone stays (`releaseDay`); a recording switch subtracts exactly its audio from every held mark (`subtract`). Switches are keyed by the day's exact interval and zone and the recording's exact audio; what they show is decided in package code (`PrivateSwitches`), which `KeeperAIState` drives. While a write is under way the switch shows what the owner asked for; after it, the switch shows what the file holds for exactly those hours or that audio. **A failed write** keeps its hold for the rest of the process, so the recording stays Private, but the switch shows the file's state with "Private wasn't saved: <reason>. It's protected until Keeper closes. Try again.", so it never claims a protection that would not survive Keeper closing. A failure for a recording's audio stays until saved writes cover all of it: after Keeper splits the recording, turning off one part settles only that part, and the message stays on the rest. Holds are in memory only, deliberately: writing them elsewhere could fail the same way (a full disk), and a hold that outlived the file would be a mark the owner cannot see or remove. This is the known limit: after a failed save, the protection ends when Keeper closes unless the owner tries again and it saves. `StoredPrivacyMarks` counts held marks with the file's (a hold can only add Private). **Two revisions.** The outbound gate and model lists use the persisted settings revision (`StoredPrivacyMarks.settingsRevision`, the value `AssistantLibrary.loadCatalog` stamps providers with), so after a Private toggle and a reload of the model list, provider setup is allowed again. Hand-off text and Shortcuts results use `handoffRevision`, the settings revision plus the holder's generation, so text composed before a tap is stale at once. The outbound gate also records the holder's generation in each decision (`Verdicts.holds`), and `OutboundGate.isCurrent` requires both to match, so a decision taken before a Private tap is not current after it though the settings revision has not moved. **Search hand-offs.** A search hand-off keeps its query (`HandoffSelection.search(query:)`), not its hits: each time the text is composed, including again after marks or transcripts change, the search runs again (`TranscriptSearch.eligiblePassages`), so a retranscribed recording is quoted as it is now. The search and the reading of each match's segments happen in one transcript-store actor call (`TranscriptStore.searchMatches`), so a save in between cannot pair old offsets with new text, and a match whose passages no longer hold every word of the query (case- and diacritic-folded, `TranscriptSearch.contains`) is dropped. The "prepared again" notice is cleared whenever composing ends in a refusal or no text.
- **One privacy epoch (round 6).** Every asynchronous check above leaves a gap before the text is handed over, so one counter closes them all (`PrivacyEpoch`). It is moved synchronously at each authoritative write that can change whether text may leave: the transcript store at each transcript's JSON write, before and after it, ahead of any projection work, and at each daily-summary write and time-zone change (`TranscriptStore(privacyChanged:)`); Assistant Library before and after each write of the marks file (`AssistantLibrary.updateMarks`); `PendingPrivateMarks` whenever a hold is added, settled, released or reduced; `ArchivePageIndex` whenever its accepted scan changes, a failed scan included (`finish`, `publish`, `scanFailed`, `archiveDidChange`); and the archive wherever its generation moves (`KeeperArchive.observePrivacyChanges`): at each page commit, at reindexing after freeing space, at storage maintenance and, from the app delegate on the main actor before SyncEngine hears of it, at each lock and unlock (`KeeperMedia.protectedDataChanged`). A payload records the epoch before its text is read (`HandoffPayload.epoch`, `compose(readAt:)`); the last check compares it with the value now. The transcript versions (SHA-256 of each saved file) stay as a second check. **What this guarantees.** Within Keeper's process, text is handed over only if no such write happened between reading it and the instant it is handed over: to the app the owner picked in the share sheet, to the pasteboard by Copy, or as a Shortcut's result. **What it does not.** The epoch is in memory and per process. The Shortcuts actions run in Keeper's process today; a Shortcuts extension or any other process writing transcripts or marks would need a shared counter (for example in the app group's files). A write that lands after the text was handed over is not undone. Tests give each composer its own epoch. **Transcript store.** One commit rule covers every save, manual Transcribe included (`TranscriptStore.save`). A transcript is never replaced by one made from fewer pages of the same recording (`RecordingRevision.coversFewerPages`: both revisions well formed, so `pageCount` is `last - first + 1`, the same first page, and an earlier last page) when the read is incomplete: the scan that listed the recording reported a problem with a page in the saved transcript's range, or the caller cannot say (`unreadablePages` nil, `RecordingRevision.isIncompleteRead`). The save is refused with "Some of this recording can't be read right now, so Keeper kept the fuller transcript." (`TranscriptSaveRefusal.fullerTranscriptKept`), and automatic transcription neither queues nor saves it. A confirmed regrouping (a clean read, the recording now genuinely shorter, as after a permanent split that keeps the ID) may replace it. The fuller file is then kept in the library's `replaced` folder, so no words are deleted silently. A malformed saved revision names no pages, so it never blocks transcribing again. A record that cannot be decoded (truncated, or a missing field) or is malformed (an offset over 100,000,000 seconds) counts as damaged:
  - A rebuild leaves it out, counts it (`recordsLeftOut`), keeps its JSON, indexes the rest and writes the projection stamp; day reads and search skip it too.
  - Every per-record read tells a missing record from a damaged one (`TranscriptStore.SavedRecord`): the queue's selection (`TranscriptStore.leftOutRecords`, and `damagedRecords` for a record damaged after the index was built), its read before recognition, and the automatic commit (`saveAutomatically`, `AutomaticSave.damaged`).
  - Automatic transcription never replaces a damaged record, however late the damage lands: it skips it, reports it (`AutoTranscriptionStatus.damagedRecordIDs`) and leaves its JSON and Markdown untouched, so it never retries in a loop.
  - Transcribing it by hand keeps the damaged file in `replaced`, and the Markdown of each day the index listed it on (any day, if a rebuild already left it out) in `replaced/markdown`, before writing anything.
  - A day's Markdown export may be the last readable copy of a damaged record's words. The first rebuild that leaves out a set of damaged records keeps every export in `replaced/markdown` before rewriting any, and while any record is left out no export is deleted; a save that rewrites a day whose listed record no longer decodes keeps that day's export first. One copy is kept per day and set of damaged records, the first, which still holds their words: later saves, rebuilds and time-zone changes keep nothing more (`TranscriptStore.replacedMarkdown`).
  - A manual Transcribe passes the unreadable pages of the scan that lists the recording with the same audio, or none when the latest scan lists it differently, so the store treats coverage as unknown and keeps a fuller transcript (`Recording.unreadablePagesInSession`).

  Errors reading the file itself, such as file protection while locked, still propagate.
- **How each target works.** All three use the system share sheet (`UIActivityViewController` with the plain text). None of the ChatGPT, Gemini or Claude apps documents a URL scheme or an App Intent that another app can call with text, so Keeper guesses none and cannot preselect the app: the owner picks it in the share sheet, or chooses Copy and pastes. Whether each app appears there depends on its share extension. The Shortcuts route is the documented one where an app publishes a Shortcuts action, such as the ChatGPT app's "Ask ChatGPT".
- **Shortcuts actions.** "Get Keeper transcripts" returns text for today, a date, a date range (at most 31 days; days are stepped from noon, so a clock change that skips midnight, as in Santiago or Havana, does not drop the last day) or a search (up to 200 distinct passages that may leave; it reads up to 5,000 hits to find them, so repeats and Private hits do not use up the limit), optionally with daily notes, in the hand-off format. It never returns Private text, and stops with a message when there is nothing to return, so an automation does not pass empty text on; the message is the same whether there were no transcripts or only Private ones, so it never reveals that Private text matched. It runs in three steps. `prepareTranscripts` composes the text, reading the transcripts again and composing again if something changed meanwhile (each attempt reads the epoch, then the passages and notes, up to three times). Then, unless the owner has turned on **Let Shortcuts get transcripts without asking** (AI settings › Shortcuts, `Assistant Library/shortcut-settings.json`, off by default, a policy file whose change bumps the revision), the intent asks with `requestConfirmation(actionName: .send, dialog:)`, showing the scope (the dates or the search) and the passage, recording and word counts; declining returns nothing. Last, `release` runs the final asynchronous check, and the result is built only if `checkCurrent` then finds the epoch unchanged, and refuses (rather than recomposes) a payload overtaken by a mark change or a newly Private recording, since the owner confirmed that text. With the setting on, an automation runs unattended, and the final check still runs. "Save AI result to Keeper" stores text with an optional date (today when empty), title and source label (default "Shortcuts") as an AI note in `Assistant Library/ai-notes.json`; text over 20,000 characters is cut with a note saying so. Both run in Keeper's process with `openAppWhenRun = false` and `requiresLocalDeviceAuthentication` (Apple documents that `requiresAuthentication` is also met by an unlocked paired Apple Watch while the iPhone is locked), make no network request, offer no App Shortcuts and donate nothing to Siri. The handlers are plain functions in the new `PendantAssistant` target (`ShortcutHandlers`), tested without App Intents; the App Intents in `App/KeeperShortcuts.swift` only adapt parameters, ask for confirmation and sit behind `canImport(AppIntents)`.
- **AI notes.** Today lists days with AI notes alongside days with daily notes, and its search matches AI notes (every word, case- and diacritic-insensitive) as well as summaries. A day shows its AI notes as plain text with their source label ("AI note · from ChatGPT"); no links, images or Markdown are rendered, and a note can be deleted. AI notes are never handed off or sent to a provider: their sources are unknown, so they count as Private. They stay on the iPhone and in its iCloud device backup: they are kept in `Assistant Library/ai-notes.json`, which is backup-eligible (owner decision, 2026-12-02), and each write goes to a temporary file in that folder that is renamed over the file, so nothing is written elsewhere and no temporary file is left (`AssistantLibrary.write`). The file may grow to 8 MB; saving past that is refused with a message. Saving a note is not a policy change and does not bump the revision.
- **One transcript store.** The Today and Recordings tabs, the transcription queue and the Shortcuts actions share one `TranscriptStore` per process (`KeeperTranscripts`), as the store requires. A Shortcut never creates the transcript library. The marks and AI notes the screens show (`KeeperAIState`) are read off the main actor, since the AI notes may be up to 8 MB, and reloads asked for while one runs are coalesced into one more. Mark changes are written off the main actor in the order they were made, on their own queue and under their own lock in `AssistantLibrary`, so a mark never waits behind an AI-notes write of up to 8 MB; note deletions have a queue and a lock of their own, and a failed deletion shows its error. Until the marks are first read, every day and recording shows as Private and the switches wait.
- **Package.** The `PendantAssistant` target depends on `PendantModels` only; the app adapts `TranscriptStore` to its `TranscriptReading` protocol. The boundary and URL-loader source tests cover it. `PendantTranscriptsUI`'s `TodayView`, `DailySummaryView` and `TranscriptSearchView` gained optional host content (extra days, day sections, a results toolbar item); their existing initializers are unchanged, and `listedDayAccessory:`/`listedAccessory:` pass the day as read (`TranscriptDay`).
- **Linkage.** The build without `KEEPER_AI_NETWORK` passes the unchanged `check-network-linkage.sh` with the hand-off and intents included; `AppIntents.framework` is the only new linked framework. In the default build the 1b check passes, and the hand-off, intent and `PendantAssistant` objects import no networking symbol.
- **Ask default.** `providers.default.json` routes Ask to `apple/system` only (decision 8).
- **Not in 2b.** Hand-offs are not yet in the activity log (§2.2). Translation (2a) is still to come.
- **Not covered by tests.** The share sheet listing each app, each app accepting the text, the Shortcuts actions running in the Shortcuts app on a locked and unlocked iPhone (and with an unlocked Apple Watch and a locked iPhone), the confirmation prompt and its decline, and the example automation in the Keeper README need an owner check on the iPhone. The App Intents, SwiftUI and `KeeperHandoff.swift` app code is compiled only by Xcode, and `PendantTranscripts` does not build on Linux (it imports AVFoundation), so its span, page-bounds, listed-interval, time-zone and search-range tests run on macOS only (on Linux they were type-checked against the package sources with SQLite and CryptoKit stubbed). In round 6 the transcript-store and transcription-queue tests ran on Linux in a standalone package holding the store and queue sources with SQLite linked and CryptoKit's SHA-256 replaced by a 32-byte stand-in: all 37 pass (round 9), the day and search tests included (an earlier stand-in truncated digests, so record names collided, and stubbed SQLite, which is why those had failed). `PendantAudio` imports CryptoKit, so `RecordingClockTests` were run on Linux in a standalone package holding only `RecordingClock.swift`. The scan wiring in `RecordingsTab.swift` and `KeeperAutoTranscription.swift` (`KeeperMedia.beginScan`, `ensurePrivacyIndex`), the cold-launch opener (`KeeperAutomation.openMedia`), `RecordingsView`'s `beginRefresh`, the snapshot reader in `KeeperHandoff.swift` and `Recording.ownsRestOfLastPage` are compiled only by Xcode; the rules they rely on are tested in `PrivateMarksTests`, `Round5ModelTests` and `Round5HandoffTests`, and `ArchiveGenerationTests` runs the archive generation on Linux. The round 6 rules are tested in `Round6ModelTests` and `Round6HandoffTests`, and the round 7 rules in `Round7ModelTests` (overlapping scans), `ExportOffTests` (the switch, every release entry point, the gate) and the transcript-store tests (`aManualSaveNeverOverwritesAFullerTranscriptFromAnIncompleteRead`, `onlyAnIncompleteReadKeepsTheFullerTranscript`, `aDamagedRecordIsLeftOutCountedAndNeverRetried`); the reviews at 712fd00 and c61f5d4 in `Round8ModelTests` (page 16 stays Private whatever the list showed, a full marks file refuses the change whole, accepted and superseded scans handed back only while current with the archive counter read under the index lock, a cancelled scan abandoned, notes and marks written only inside `Assistant Library`) and the transcript-store tests `aRebuildKeepsTheLastReadableCopyOfADamagedRecordsWords`, `aRecordDamagedAfterIndexingIsKeptAndSkipped`, `aRecordDamagedAfterSelectionIsNeverReplaced`, `aManualSaveOverADamagedRecordKeepsItsMarkdownFirst` and `tenSavesOnADamagedDayKeepOneCopy`; `ArchiveGenerationTests` checks on Linux that the archive tells the epoch at the commit itself and at a lock. `CheckedShareText`, `releaseForShare`, the lock and unlock calls in the app delegate and the scan acceptance in `RecordingsTab.swift` are compiled only by Xcode. Source-scan tests in `PendantKeeper/Tests/HandoffSourceGuardTests.swift` fail if an intent loses `requiresLocalDeviceAuthentication`, if Get Keeper transcripts stops confirming or releasing before it returns, if Share stops calling `isReleasable` and `isCurrent` before the share sheet opens, if the sheet is given anything but the `CheckedShareText` source that runs `releaseForShare` when the app asks, if anything in the hand-off views writes the pasteboard or becomes selectable, if a Shortcut's result is built without `checkCurrent`, if a lock or unlock reaches SyncEngine before the epoch moves, if a rejected scan can update the lists or feed automatic transcription, if a Private switch passes anything but the recording shown (`testARecordingSwitchRemovesOnlyTheRecordingShown`), if any transcript export becomes reachable while the switch is off (`testNoTranscriptExportIsReachable`), or if a cancelled scan is finished as failed or a detail screen's unreadable pages come from another scan (`testCancelledScansAreAbandonedAndDetailPagesAreBoundToTheirScan`).
