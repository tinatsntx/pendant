# <img src="docs/brand/pendant-keeper-app-icon.png" width="44" height="44" align="absmiddle" alt=""> Pendant Keeper

An iPhone app that keeps a Limitless Pendant useful after the Limitless service: it copies your recordings over Bluetooth, turns them into text on the phone, and lets you find a moment and hear it again.

[**Website**](https://tinatsntx.github.io/pendant/) ([previous address](https://pendant-keeper.tinatsntx.chatgpt.site/)) · [Guide](docs/guide.md) · [Logos and app icon](docs/brand/)

## What it does

- **Copies recordings from the Pendant** over Bluetooth, checks every page, and shows what is still missing. It can also sync on its own when iOS gives it time.
- **Transcribes on the iPhone**, in English or Spanish, with Apple's speech recognition.
- **Finds the moment.** Search for a word, tap the passage and hear the original audio.
- **Sums up the day.** Conversation cards, daily notes and a morning recap, written on the phone. With Apple Intelligence they are written by Apple's on-device model; without it, Keeper picks sentences from the transcript.
- **Answers questions** about your recordings, with citations you can play. This needs iOS 26 and Apple Intelligence; other phones get the matching passages.
- **Suggests to-dos** it heard, for you to accept or dismiss.
- **Keeps a day or recording Private**, so its words are never handed to another app. **Pause** does the same for the time until you resume. The Pendant keeps recording.
- **Opens your Limitless history**, if you exported it with [`api_export.py`](docs/export-tools.md).
- **Frees space on the Pendant** once the copies on the phone check out. You start it, or switch on Auto-free.

## What leaves your iPhone

There is no Keeper account, no Keeper server and no analytics. Transcription, search, Ask, notes and to-dos all run on the phone. These are the ways something can leave it:

| Feature | On by default? | What is sent | Where to | What triggers it | Private recordings |
|---|---|---|---|---|---|
| **iPhone backup** | Follows your iPhone’s own backup setting | The raw audio of every recording still on this iPhone and its index, Ask chats, stars, to-dos, recaps, any AI notes in Keeper’s library, AI settings, your Private marks and small app settings. **Ask chats can quote your imported Limitless history, and those quotes are included.** Keeper marks these to be left out: the imported history itself, transcripts, conversation cards, daily notes, meeting-note drafts from Shortcuts, speaker names and exports. iOS makes the backup. | iCloud, or your computer if you back up there | iOS makes a device backup | **Included.** The backup holds their raw audio, and any Ask chats or accepted to-dos made from them. |
| **Copy, share or edit one meeting** | Available, but nothing goes until you confirm | One conversation’s transcript with dates, times and recording IDs, plus a note-writing prompt | Share: the app you pick. Copy: this iPhone’s clipboard for 10 minutes. Writing Tools: iOS, where the action you pick decides what processes the text. Compose with ChatGPT sends it to OpenAI. | You tap it in a conversation and confirm, each time | Refused. If any part is Private, nothing is released. |
| **ChatGPT meeting notes through Shortcuts (iOS 26)** | Off | At most one work-like conversation per run, from the last 24 hours, with the same prompt and a random reference number for that request | The shortcut that asks, and wherever it sends the text, such as ChatGPT | You turn on **Allow meeting text in Shortcuts**. After that, any shortcut you run while the iPhone is unlocked can ask, without confirming each time. | Left out |
| **Share a recording’s audio** | Available, but nothing goes until you tap | That recording’s audio, as M4A or Ogg Opus | The app or person you pick | You tap **Share** on a recording | **Not blocked.** A Private recording can be shared like any other. |
| **Save backup to Files** | Available, but nothing is saved until you tap | The raw audio of the whole archive, its index, the sync history and any files kept for review | A folder in Files on this iPhone. It goes further only if you copy it, or connect a computer and take it. | You tap **Save backup to Files** | **Included.** The export is the whole archive. |
| **AI providers (Claude, OpenAI, a model on your Mac)** | Off until you set one up | In this version, setup requests only: your key, a request for the model list, and one fixed test sentence. No audio and no transcript text. | The provider you set up | You tap **Test key**, **Refresh models** or **Send test prompt** | Never sent. This version treats every recording as Private here. |
| **Speech model download (iOS 26)** | Off until you tap | A request for Apple’s speech model for your language. No audio and no text. | Apple | You tap **Download speech model** | Not involved |
| **Diagnostic report** | Available, but nothing goes until you tap | App and iOS version, iPhone model, the Pendant’s name and ID, sync times, errors, the names of some archive files, the folder paths of the archive and sync journal, and page counts for up to the 30 most recent days that have recordings. No audio, transcripts or notes. | A file in Files, then the app you pick; or this iPhone’s clipboard for 10 minutes | You tap export or copy in **Diagnostics** | No content, but the page counts can include Private days. |
| **Copy the version line in About** | Available, but nothing goes until you tap | The app’s name, version, build and commit | This iPhone’s clipboard. If Handoff is on, your nearby Apple devices can paste it too. | You tap **Copy** in **About**, or copy the line by hand | Not involved |

**Private protects words, not audio files.** It stops a recording's transcript from being handed over. It does not keep the raw audio out of an iPhone backup, a backup saved to Files, or a share you start yourself. After you mark something Private, Keeper also tries to remove what it made from those words: conversation cards, to-do suggestions you haven't decided on, recap text and the results of scheduled prompts. This usually happens soon afterwards, in the background; a backup made before it finishes, or if it fails, may still contain some of that text. Ask chats and to-dos you already accepted stay until you delete them, and nothing is removed from a backup that already exists.

The code also has an option to move old recordings to iCloud Drive. It is not in the app you install from here.

## Install and update

GitHub builds Pendant Keeper as an unsigned IPA file when the **Keeper IPA** workflow is run manually on `main`. You sign and install it with [Signulous](https://www.signulous.com/), a service that signs apps for you. You need an iPhone on iOS 18 or later and a GitHub account, but no Mac.

1. In [**Actions → Keeper IPA**](https://github.com/tinatsntx/pendant/actions/workflows/keeper-ipa.yml?query=branch%3Amain+is%3Asuccess), run the workflow on `main`, then open that successful run. Its title starts with **Install: Pendant Keeper build**.
2. Download **Pendant-Keeper-unsigned-ipa** (GitHub keeps it for 30 days) and unzip it. The file inside is named `Pendant-Keeper-<version>-<build>-<commit>-unsigned.ipa`.
3. Upload the `.ipa` to Signulous and install it.

**Never install a file that starts with `TEST-`.** Those are test builds from manual runs on other branches. Their runs are titled "TEST build … do not install", and they show as **PK TEST** on the home screen.

**To update,** do the same again. The new version installs over the old one and keeps your recordings, as long as Signulous signs it with the same account. **If iOS refuses an update, keep the app you have. Deleting it erases its recordings.** To see which build you have, open **Pendant → Archive → About**.

Building it yourself on a Mac is covered in [the app's README](ios/PendantKeeper/README.md).

## Status

Early, and built around one person's Pendant and iPhone.

**In daily use:** syncing from an already paired Pendant, the archive, on-device transcription, search and playback, Today, and freeing Pendant space.

**Not yet verified:**

- Pairing a Pendant that is new, or was last paired with a different phone, and moving to a new iPhone, which [isn't supported yet](docs/pendant.md#moving-to-a-new-iphone).
- Any Pendant or firmware other than the one it was built on (firmware 1.1.20).
- How often iOS really lets Keeper sync and transcribe overnight or while the phone is locked.
- Restoring the archive from an iCloud device backup.
- Dates after the Pendant's battery runs flat. See [the clock](docs/pendant.md#the-clock).
- Whether Apple's speech recognition invents words when nobody is speaking.

**Off in this version:**

- Sending transcripts to other apps in general, waiting on [a privacy review](https://github.com/tinatsntx/pendant/issues/32). The two meeting features in the table above are the exceptions.
- Ask with Claude, OpenAI or a model on your Mac. You can set a provider up, but no feature sends it your text.
- Recognizing who is speaking. You can label passages by hand.

## More

- [Using Pendant Keeper](docs/guide.md): every screen, and what to do when something goes wrong
- [The Pendant](docs/pendant.md): button and lights, capacity and the clock
- [Experiments](docs/experiments.md): what was measured, including what did not work
- [Export tools](docs/export-tools.md): save and check a Limitless export from a computer
- [Roadmap](ROADMAP.md), [changelog](CHANGELOG.md) and [reporting a security problem](SECURITY.md)
- [Building and maintaining the app](ios/PendantKeeper/README.md), and the plans and reviews in [`docs/`](docs/)

## Credits

The Pendant's Bluetooth protocol was worked out by the [Omi](https://github.com/BasedHardware/omi) project (MIT), with more detail from [pendant-cli](https://github.com/MAkcanca/pendant-cli) (MIT). Keeper is its own implementation; see [`ios/NOTICE`](ios/NOTICE). [Limitful](https://github.com/andreibondarev/limitful) (MIT) shared the hardware findings and measurements credited in these docs, and its plain way of explaining itself inspired this page.

Pendant Keeper is released under the [MIT licence](LICENSE).

Not affiliated with or endorsed by Limitless or Meta.
