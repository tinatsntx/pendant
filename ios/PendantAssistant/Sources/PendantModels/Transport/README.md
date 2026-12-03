# PendantModelsTransport

The only network code in Keeper (docs/keeper-ai-design.md §4.1). It is built as its own module so the app's linkage check can tell it apart from everything else.

- `HTTPStream.swift` opens one request on a fresh ephemeral `URLSession` (no cookies, cache or credential storage), streams the body, refuses redirects and checks the response came from the request's own host.
- `NetworkProvider.swift` holds the two adapters (`anthropic-messages`, `openai-chat-completions`). Each request passes the outbound gate (host in config, https for cloud, feature switch, background switch, Private sources), reserves its worst-case cost in the usage ledger, adds the key saved for that host, streams server-sent events through the wire decoders in `PendantModels`, retries 429 and 5xx at most twice in the foreground and never in the background, settles or releases the reservation, and writes a text-free activity entry for every attempt.
- `ProviderSetup.swift` lists models, tests keys and sends the fixed synthetic test prompt, from AI settings. These run as setup, in the foreground only.

## The build flag

The app's `KEEPER_AI_NETWORK` build setting is `YES` in the default scheme. A build without networking passes `Config/NoAINetwork.xcconfig` (in `ios/PendantKeeper`), which sets `KEEPER_AI_NETWORK = NO` and adds the compilation condition `KEEPER_AI_NETWORK_DISABLED` to every target. Every file here is wrapped in `#if !KEEPER_AI_NETWORK_DISABLED`, so that build compiles this module empty and passes the original `check-network-linkage.sh` unchanged. Package targets do not see the app project's own settings, so the condition reaches them through the xcconfig passed to `xcodebuild`.

`swift test` builds this module with networking, and its tests use a URL protocol stub only: no request leaves the machine.
