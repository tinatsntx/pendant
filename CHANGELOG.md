# Changelog

What changed in Pendant Keeper, newest first, by the day it reached `main`. Numbers are pull requests. To see which build you have, open **Pendant → Archive → About**; the commit there tells you what it includes.

## Unreleased

- **Pause** at the top of Today marks time as Private until you tap **Resume**, including audio that syncs later. The Pendant keeps recording, and Keeper still copies and keeps the audio. A recording only partly inside a pause is Private as a whole. Finished pauses are listed under **Pauses**, where you can remove one. During a pause, a sync doesn't set the Pendant's clock while the iPhone's is more than 30 seconds off the clock you paused by. If you go back to an older build while Keeper holds a pause, that build treats every recording as Private.
- A name you give a speaker stays with that moment when the recording is transcribed again, even if the words change. If a new passage is mostly someone else, or no one you named, it shows no name. Names that already disappeared before this update do not come back. ([#110](https://github.com/tinatsntx/pendant/pull/110))

## 2026-12-23

- If a download is unfinished and Keeper can no longer find that Pendant, for example because its Bluetooth ID changed, you can set the download aside and choose a Pendant again. It stays saved as unfinished, and Auto-free turns off until you turn it on again. A Pendant that still has to confirm a storage-free request can't be switched yet, and Keeper now says why. ([#109](https://github.com/tinatsntx/pendant/pull/109))
- If your Pendant gets a new Bluetooth ID and Keeper saves a recording again in full, Recordings lists it once and Keeper doesn't transcribe it twice. A recording that only partly repeats is still listed. A Private mark on either copy counts for both. No saved files are deleted. ([#107](https://github.com/tinatsntx/pendant/pull/107))
- The recordings tabs load again after you free up iPhone storage, and say so when the archive has stopped to protect your recordings. ([#104](https://github.com/tinatsntx/pendant/pull/104))
- If the archive hits a storage problem, the recordings tabs show how to recover it again. The date update no longer stays paused after you reopen Keeper. ([#103](https://github.com/tinatsntx/pendant/pull/103))
- Keeper no longer gets stuck on "Updating recordings" after an update. You can sync and free space on the Pendant straight away while recording dates finish updating, and the app shows how far along it is. ([#102](https://github.com/tinatsntx/pendant/pull/102))
- The Recordings list no longer keeps showing progress after it has finished loading. ([#108](https://github.com/tinatsntx/pendant/pull/108))
- If Bluetooth pairing with your Pendant breaks, Keeper says what went wrong and shows steps to try. ([#105](https://github.com/tinatsntx/pendant/pull/105))

## 2026-12-22

- A longer transcription run pauses for a sync or a locked phone instead of showing as failed, and Keeper continues it later. ([#95](https://github.com/tinatsntx/pendant/pull/95))

## 2026-12-21

- Auto-free no longer gets stuck on an interrupted write when an identical checked copy exists, or on a status page that was fully copied. ([#94](https://github.com/tinatsntx/pendant/pull/94))
- A download that was cut off recovers when the same Pendant comes back. Today shows how many pages are new and how many were already saved. ([#93](https://github.com/tinatsntx/pendant/pull/93))
- Keeper uses more of the background time iOS gives it to catch up on an overdue sync, and transcribes the last hour first. ([#92](https://github.com/tinatsntx/pendant/pull/92))

## 2026-12-17

- An overdue sync gets a second chance while the iPhone is idle. ([#91](https://github.com/tinatsntx/pendant/pull/91))

## 2026-12-16

- Keeper checks for new recordings as you leave the app, and shows the last background sync. ([#90](https://github.com/tinatsntx/pendant/pull/90))
- Auto-free can be turned off during a download. ([#89](https://github.com/tinatsntx/pendant/pull/89))
- Transcription carries on when you switch apps, and Keeper explains when synced data holds nothing it can play. ([#88](https://github.com/tinatsntx/pendant/pull/88))

## 2026-12-15

- Archive warnings are explained, and tell marked audio apart from data Keeper doesn't recognize. ([#87](https://github.com/tinatsntx/pendant/pull/87))
- Background downloads and recent transcription keep moving. The app has its icon. ([#86](https://github.com/tinatsntx/pendant/pull/86))

## 2026-12-14

- Auto-free resumes after you unlock the phone, and rereads each saved copy before clearing it from the Pendant. ([#85](https://github.com/tinatsntx/pendant/pull/85))
- Battery and signal show during a sync, and automatic checks skip downloads that would repeat what is already verified. ([#83](https://github.com/tinatsntx/pendant/pull/83))
- Keeper waits for Bluetooth and reconnects only to your own Pendant. ([#80](https://github.com/tinatsntx/pendant/pull/80), [#82](https://github.com/tinatsntx/pendant/pull/82))
- Automatic sync times are no longer out of date, and stopping a sync no longer locks storage by mistake. ([#79](https://github.com/tinatsntx/pendant/pull/79))
- New logos, and a website. ([#81](https://github.com/tinatsntx/pendant/pull/81), [#84](https://github.com/tinatsntx/pendant/pull/84))

## 2026-12-13

- You can name who is speaking, passage by passage, and to-do suggestions are filtered better. ([#78](https://github.com/tinatsntx/pendant/pull/78))
- Meeting notes with ChatGPT through iPhone Shortcuts, off until you set it up, and a separate TV mode. ([#76](https://github.com/tinatsntx/pendant/pull/76), [#77](https://github.com/tinatsntx/pendant/pull/77))
- Today shows recent conversations and possible follow-ups, and can hand one confirmed meeting to another app. ([#74](https://github.com/tinatsntx/pendant/pull/74), [#75](https://github.com/tinatsntx/pendant/pull/75))
- A prepared hand-off is cancelled if the recording behind it changes. ([#73](https://github.com/tinatsntx/pendant/pull/73))

## 2026-12-12

- Import a Limitless export made with `api_export.py`, then browse, search, play and ask about it on the phone. ([#68](https://github.com/tinatsntx/pendant/pull/68), [#69](https://github.com/tinatsntx/pendant/pull/69), [#70](https://github.com/tinatsntx/pendant/pull/70), [#71](https://github.com/tinatsntx/pendant/pull/71))
- Morning recaps, scheduled prompts and an optional alert. ([#66](https://github.com/tinatsntx/pendant/pull/66), [#67](https://github.com/tinatsntx/pendant/pull/67))
- Transcripts whose audio isn't fully checked are kept out of export. ([#72](https://github.com/tinatsntx/pendant/pull/72))

## 2026-12-11

- Reminders tab, with to-dos suggested from your recordings. ([#62](https://github.com/tinatsntx/pendant/pull/62), [#63](https://github.com/tinatsntx/pendant/pull/63))
- Ask, with playable citations, stars and dictation. Sync and Archive move into the Pendant tab. ([#53](https://github.com/tinatsntx/pendant/pull/53), [#58](https://github.com/tinatsntx/pendant/pull/58), [#60](https://github.com/tinatsntx/pendant/pull/60))
- Conversation cards on Today. ([#56](https://github.com/tinatsntx/pendant/pull/56))

## 2026-12-10

- Saved transcripts and search survive a full phone or the app being stopped midway. ([#43](https://github.com/tinatsntx/pendant/pull/43))
- Choose English or Spanish for transcription. ([#41](https://github.com/tinatsntx/pendant/pull/41))
- Battery, signal, pull to sync, and moving between days on Today. ([#42](https://github.com/tinatsntx/pendant/pull/42))
- Free space on a real Pendant from recordings already saved on the phone. (`bdcef50`, `ee78fbb`)

## Earlier

- **December 7–9:** the app is named Pendant Keeper and shows its build. Private marks arrive. Syncing gets more reliable, and Keeper reminds you when it is overdue. ([#28](https://github.com/tinatsntx/pendant/pull/28), [#30](https://github.com/tinatsntx/pendant/pull/30), [#33](https://github.com/tinatsntx/pendant/pull/33))
- **December 2–4:** first version of the app, with automatic sync and transcription on the phone. The first real syncs complete. GitHub starts building the installable file. ([#7](https://github.com/tinatsntx/pendant/pull/7), [#8](https://github.com/tinatsntx/pendant/pull/8), [#12](https://github.com/tinatsntx/pendant/pull/12), [#24](https://github.com/tinatsntx/pendant/pull/24))
- **November 2026:** test apps show an iPhone can read the Pendant without resetting it, and recover a download that was interrupted. ([#5](https://github.com/tinatsntx/pendant/pull/5), [#6](https://github.com/tinatsntx/pendant/pull/6))
- **October 2026:** the export tools, `archive_verify.py` and `api_export.py`.
