# Using Pendant Keeper

What each screen does, and what to do when something goes wrong. To install the app, see the [README](../README.md#install-and-update). For the recorder itself, see [The Pendant](pendant.md).

- [Your first sync](#your-first-sync)
- [Today](#today) · [Ask](#ask) · [Reminders](#reminders) · [Recordings](#recordings) · [The Pendant tab](#the-pendant-tab)
- [Private](#private)
- [Languages](#languages)
- [Syncing on its own](#syncing-on-its-own)
- [Freeing space on the Pendant](#freeing-space-on-the-pendant)
- [Taking a meeting to another app](#taking-a-meeting-to-another-app)
- [Limitless history](#limitless-history)
- [Backups](#backups)
- [When something goes wrong](#when-something-goes-wrong)

## Your first sync

1. Close the Limitless app. The Pendant should already be paired with this iPhone; pairing a new one with Keeper has not been verified.
2. Keep the Pendant nearby and the iPhone unlocked. Open Keeper, go to **Pendant → Sync**, tap **Sync now**, allow Bluetooth and choose your Pendant.
3. Stay in Keeper until the sync finishes. **Complete** means every stored page arrived. **Partial** means some are still to come: sync again to continue.
4. On iOS 26, go to **Pendant → Archive → Speech model**. If it offers **Download speech model**, tap it once. On earlier versions, open a recording, tap **Transcribe** and allow speech recognition if asked.
5. Open **Recordings**, play something you remember, and check that the day and the sound match.

After one complete sync, Keeper turns **Automatic sync** on and asks whether it may send notifications.

## Today

Today is the feed. It starts with **Recent conversations** from today and yesterday, then lists earlier days.

- **A conversation** shows a summary or highlights, possible decisions and follow-ups, and the transcript. Tap any time to hear it. You can ask about just that conversation, or turn a follow-up into a reminder.
- **A day** shows its conversations, daily note, passages and **Private** switch. Swipe sideways or use the arrows for the day before or after. **Go to Date** opens any day.
- **Pull down** to sync.
- **Recaps** holds the morning recap and any prompts you schedule. An alert when one is ready is off until you turn it on, and says only how many are ready.
- **Starred** lists passages you starred.
- **History** opens your [Limitless history](#limitless-history).

Days follow when the words were spoken, not when they were synced. Two lines at the top help you tell what is happening: **Pendant checked** is the last time Keeper reached the recorder, even if there was nothing new. **Last automatic save** is the last time a clip became text by itself.

Keeper writes summaries with Apple's on-device model when the phone has it. Otherwise it picks sentences from the transcript. Check either against the recording before relying on it.

**Catching up on a long queue.** Keeper transcribes the newest audio first, and works through older recordings while the iPhone charges. On iOS 26, **Start a longer run (optional)** asks iOS for more background time. Wait for it to start before you switch apps. It can pause when the phone locks.

**TV mode** (iOS 26) tells Keeper you are watching something, so it is less likely to suggest to-dos or draft meeting notes from the dialogue. It ends after four hours. The TV mode screen also shows how to have Shortcuts switch it when an app such as Netflix opens and closes. Audio and transcripts are kept either way. A real conversation during a show can be missed as a suggestion.

## Ask

Ask answers questions about your recordings, on the phone. It needs iOS 26 with Apple Intelligence. Without that, it says why and lists the passages that match.

- Each answer has numbered citations. Tap one to play the passage.
- Narrow a question to a day, a range of days, or a person named in the text.
- **Stop** keeps what has been written so far. **Retry** asks again.
- The microphone takes dictation on the phone only.
- Private recordings are left out of answers.
- Answers can't be copied or shared in this version.

Ask reads a handful of the best-matching passages, not everything you have said. If an answer seems thin, use a word you remember hearing.

## Reminders

While the iPhone charges, Keeper reads the day's transcripts and lists anything that sounds like a to-do under **Suggested**. **Accept** it or **Dismiss** it; the badge counts those still waiting.

Accepted to-dos are grouped by due date. Tap one to change its words, list or date, or to hear where it came from. **New** adds your own, and **Lists** manages lists. Reminders stay in Keeper and are not added to Apple Reminders.

Keeper filters out vague or incomplete suggestions, so it can miss a real one. The words are still in the transcript.

## Recordings

Recordings are grouped by day. Open one to play it, change speed, transcribe it, star passages, share the audio or mark it **Private**. **Search** looks through every transcript; tap a result to hear it.

**Who's speaking?** Tap a passage, then **Who's speaking?**, and choose **This is me** or a person. The name belongs to those words only. Keeper does not learn voices or recognize the same person elsewhere. Names stay on this phone, are not in backups, and are not sent with a meeting.

## The Pendant tab

- **Sync** shows the connection, battery and signal, how full the Pendant is, the last sync, and the automatic sync settings.
- **Archive** shows what is saved, Pendant storage, transcription, the speech model and language, **Save backup to Files**, AI settings, Diagnostics and About.

**AI settings** lets you add a key for Claude or OpenAI, or a model on your Mac. In this version that only tests the connection: no feature sends your recordings or text to a provider.

## Private

Turn on **Private** for a whole day or one recording. Keeper then never hands its words to another app or a Shortcut, never sends them to a model off the phone, and leaves them out of Ask, recaps and suggestions. You can still read and play it yourself.

What Private does **not** do:

- It does not keep the raw audio out of an iPhone backup.
- It does not leave the recording out of **Save backup to Files**.
- It does not stop you sharing the audio yourself.
- It does not erase Ask chats, to-dos or recaps made earlier. Delete those yourself.
- It does not hide imported Limitless history on the phone. Ask does skip history from days you marked Private.

Some details worth knowing:

- A day's mark covers the hours that day had when you turned it on, so changing time zone does not uncover anything.
- A transcript counts as Private if any part of its audio falls inside a marked day.
- Turning a recording's mark off affects that recording only.
- If Keeper says **Private wasn't saved**, turn the switch on again. The recording stays protected only until Keeper closes.

The full list of what can leave the phone is in the [README](../README.md#what-leaves-your-iphone).

## Languages

**Pendant → Archive → Speech model → Transcription language** sets the default: your iPhone's language, English or Spanish. A recording's own **Language** setting wins over it.

Changing the language does not redo saved transcripts. Open a recording and tap **Transcribe** to redo one. If the speech model for a language is missing, those recordings wait in the queue and Keeper says why. It never quietly uses another language you didn't choose.

## Syncing on its own

With **Automatic sync** on, Keeper aims to check every five minutes while it is running, and also when you open or leave it, when you unlock the phone, and when the Pendant comes back into range. When Keeper is in the background, **iOS decides when it may run.** No check is guaranteed.

To give it the best chance:

- Leave Bluetooth on and the Limitless app closed.
- Leave Keeper with the Home gesture. If you swipe it closed in the app switcher, open it again.
- Keep **Settings → General → Background App Refresh** on. Low Power Mode can delay it.
- After restarting the iPhone, unlock it once.

**Pendant not in range** is not an error; Keeper syncs when the Pendant returns. After a real failure Keeper waits longer before each retry, up to two hours, and sends an alert after the fourth in a row. **Sync now** tries at once.

Optional notifications on the Sync screen: **Reopen reminder**, if Keeper hasn't synced in six hours, and **Daily audio summary**, at 9 p.m.

## Freeing space on the Pendant

The Pendant holds [about 38 hours](pendant.md#how-much-it-holds). Copying recordings does not remove them from it, so space has to be freed. **Freeing is permanent:** afterwards, the phone's copy is the one you have.

- **Free space on Pendant** (in **Archive**) clears older recordings once, when you ask.
- **Auto-free Pendant space** (in **Sync** or **Archive**) does it after each complete sync. It is off until you turn it on.

Both work from the oldest page forward. Before each group, Keeper reads its copy on this iPhone again and checks it. It stops at a gap or a copy it can't verify, does nothing while there are [skipped files to review](#when-something-goes-wrong), and always keeps at least the newest 64 pages, about a minute and a half, on the Pendant. If the phone locks first, Auto-free checks again after you unlock it with the Pendant nearby.

There is no waiting period yet between copying a recording and freeing it, and Keeper cannot tell whether an iCloud backup has finished. If you want a second copy first, check your last iPhone backup or save one to Files before you free space. A 24-hour wait is on the [roadmap](../ROADMAP.md).

## Taking a meeting to another app

**One at a time.** Open a conversation in Today, read it through, then choose:

- **Copy meeting prompt and transcript:** stays on the clipboard for 10 minutes.
- **Share meeting:** goes to the app you pick.
- **Use ChatGPT in Writing Tools:** opens an editable copy. Select the text, then **Writing Tools → Compose**. Copy the result before you close it.

Keeper asks you to confirm each time and refuses if any part is Private or the transcript has changed.

**Automatically, with ChatGPT and Shortcuts (iOS 26).** This is off until you set it up, and needs no computer or API key.

1. In **Today → ChatGPT meeting notes**, follow the steps to sign in to ChatGPT in iPhone Settings. The menus differ between iOS versions, and the guide shows yours. Keeper can't see your account.
2. In Shortcuts, make a shortcut called **Keeper Notes** that starts with **Get Next Keeper Meeting**. Add **If**, with the condition **has any value**.
3. Inside the If, add **Use Model**, choose **ChatGPT**, and use the first action's result as the whole prompt. Set the output to **Text** and leave **Follow Up** off.
4. Still inside the If, add **Save Keeper Meeting Notes**. Set **Original Meeting** to the first action's result and **Notes** to the model's response.
5. Under **Automation**, run the shortcut when you open an app you use often, such as Mail, with **Run Immediately**.
6. Back in Keeper, turn on **Allow meeting text in Shortcuts**.

**That switch applies to any shortcut you run while the phone is unlocked, not only this one.** Each run can get at most one work-like conversation from the last 24 hours that started after you turned it on. Private and unverified ones are left out. Turning it off stops new requests but can't recall text already shared.

The draft appears on that conversation, marked **Notes ready**. Check names, dates and decisions against the transcript. Nothing is sent to anyone else.

## Limitless history

If you exported your Limitless data with [`api_export.py`](export-tools.md), open **Today → History → Import Export Folder…** and choose the folder that contains `lifelogs` and `audio`. Keeper reads the folder without changing it and saves its own copy. You can import again later; nothing is added twice.

You can browse, search and play the history. Ask can quote it, on the phone only. It stays separate from your Pendant recordings and can't be copied, shared or exported. It is not in your iPhone backup, so **keep the export folder.**

An official Limitless export zip can't be imported yet.

## Backups

- **iPhone backup.** Raw recordings, Ask chats, stars, to-dos and recaps are included when Keeper is part of your iPhone's backup. Transcripts are not; Keeper can make them again from the audio. Restoring on a phone has not been tested.
- **Save backup to Files** (in **Archive**) writes a dated folder to **Files → On My iPhone → Pendant Keeper → Exports**. Copy it to a computer, then check it with [`archive_verify.py`](export-tools.md). To save one recording you can play anywhere, share its audio instead.

Deleting Keeper deletes everything in it, including the Exports folder.

## When something goes wrong

**A sync finished, but Today is empty.** The new recordings may be from an earlier day; look at the recording date beside the last save. Or the pages held no speech Keeper could play. Today and Recordings say which.

**A sync stopped midway.** Open Keeper with the same Pendant nearby and the phone unlocked. It first checks that the old download has stopped. If the warning stays, tap **Stop interrupted sync**, then **Sync now**. Pages already saved are not lost.

**"Pendant reported downloads on."** Another app left the Pendant sending. Close the Limitless app and sync again; Keeper tries to stop the old download by itself.

**The phone is full.** Free some space, then tap **Retry after freeing space**.

**Transcription isn't moving.** Look at **Archive → Transcription** for the reason. A missing speech model or permission is the usual one. Otherwise, leave the phone charging.

**Archive shows "Review skipped files".** These are pages Keeper could not verify, or copies that differ. Your other recordings are unaffected, but Keeper won't free Pendant space while such files are there. Sync again first, since a good copy may still be on the Pendant. **Clear skipped files** then removes them for good.

**iOS refuses an update.** Keep the app you have. Deleting it erases its recordings. Check that Signulous signed the update with the same account.

**Reporting a problem.** [Open an issue](https://github.com/tinatsntx/pendant/issues/new/choose) with the build and commit from **Archive → About**. The report in **Archive → Diagnostics** has no audio or transcripts, but it does show dates, page counts and your Pendant's ID, so read it before you post it. Never post transcripts or API keys.
