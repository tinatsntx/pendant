# Experiments

What was tried, what happened, and what Keeper does because of it. Failures are included. Every sample here is small and comes from one person's Pendant, so read the numbers as hints.

## Measured by Keeper

### Can the iPhone talk to the Pendant without a factory reset?

- **Question:** Does an iPhone already paired through the Limitless app let another app connect?
- **Method:** A read-only test app connected twice on November 20, 2026, on and off the charger.
- **Result:** Yes, with no reset. Battery read 77% on the charger while Limitless showed 100%, and 100% off it. The Pendant did not offer its firmware version in the standard way.
- **Decision:** Build on the existing pairing. Treat battery readings on the charger with care. ([Details](m2-protocol-review.md))

### Does an interrupted download lose anything?

- **Question:** If the app dies mid-download, are the recordings still on the Pendant?
- **Method:** Record a test phrase (13 pages), kill the app during the transfer, then download again. Compare every page with a copy read over USB.
- **Result:** All 13 pages came back with matching checksums. The first try after a kill returned nothing, because the old download was still running.
- **Decision:** After an interruption, always stop the old download and reconnect before starting again. ([Details](m3-iphone-trial.md))

### Why did the first real syncs never finish?

- **Question:** Three syncs on December 2, 2026 ended **Incomplete** although the Pendant had sent everything it had. Why?
- **Method:** Compare the page numbers and structure of all three, without decoding any audio.
- **Result:** Two causes. The newest page the Pendant listed was still being written, so it was never sent. And 7 of the 17 pages that did arrive carried a "recording started" or "recording stopped" marker that Keeper took for damage.
- **Decision:** Work out from the free-page count whether the newest page is finished, and accept the markers. ([Details](keeper-real-page-sync.md))

## Measured by Limitful

These come from [Limitful's experiments page](https://github.com/andreibondarev/limitful/blob/56c4617/docs/experiments.md) (MIT, commit `56c4617`). We have not repeated them. Keeper's plans rely on them.

### Can software tell who is speaking?

- **Question:** Does automatic speaker labelling work on Pendant audio?
- **Method:** Ten imported conversations, scored by how much speaking time went to the same speaker Limitless chose. The bar to beat: always guessing the main speaker, which scores 63%.
- **Result:** Nothing beat it.

  | Method | Score |
  |---|---|
  | Always guess the main speaker | 63% |
  | Best local model, told how many speakers there are | 62% |
  | Claude, reading only the words | 58% |
  | Local methods that work out the number themselves | 28–49% |

  A hosted service, Deepgram, scored 44% on five conversations where guessing scored 57%. The same local tools handled a clean test recording well, so the difficulty is the audio: one worn microphone, with people at different distances. Limitless's own labels are not a perfect reference either.
- **Decision:** Keeper has no automatic speaker labels. You can name passages by hand. We will try again only with something that clearly beats always guessing the main speaker, on real recordings the owner has labelled.

### Is search by meaning better than search by word?

- **Question:** If you don't remember the exact words, can the app still find the moment?
- **Method:** 31,750 lines and 15 questions written to avoid the words that were spoken, which is the hardest case for word search.
- **Result:** How many of the 15 answers were found:

  | Method | Top 5 | Top 10 | Top 40 |
  |---|---|---|---|
  | By word | 0 | 2 | 3 |
  | By meaning, each line with its neighbours | 8 | 9 | 14 |

  Search by meaning always returns something, related or not, and its scores don't show which. Word search stayed better for names, numbers and exact phrases.
- **Decision:** Keeper searches by word today. Before adding search by meaning, we will measure it on Keeper's own data. If it earns a place, its results will be listed separately and labelled as related, not mixed in with exact matches.

### Does speech recognition invent words in silence?

- **Question:** What does the Whisper speech model write when nobody is talking?
- **Method:** Several settings, run on twelve Pendant recordings with no speech.
- **Result:** Limitful's normal settings added no text. When the step that decides what counts as speech was made more permissive, Whisper wrote three lines nobody had said, one of them in another language.
- **Decision:** Keeper uses Apple's recognizer, not Whisper, so this doesn't carry over directly. We have not yet tested Apple's on silent Pendant audio. That check is on the [roadmap](../ROADMAP.md).

### Can the Pendant change phones without being erased?

- **Question:** Is a factory reset the only way to pair with a new device?
- **Method:** Limitful used the `ble unpair` command in the Pendant's USB console, on firmware 1.1.20, and paired again.
- **Result:** It paired again and its 1,400 stored pages survived. A device that had never seen the Pendant was not tried.
- **Decision:** Keeper doesn't support changing phones yet, because we haven't tested this ourselves. See [moving to a new iPhone](pendant.md#moving-to-a-new-iphone).
