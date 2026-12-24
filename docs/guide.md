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
3. Stay in Keeper until the sync finishes. **Complete** means every finished page the Pendant listed for this sync arrived. The page the Pendant is still recording isn't counted; a later sync picks it up. **Incomplete — tap Sync now to finish** means finished pages are still missing.
4. On iOS 26, go to **Pendant → Archive → Speech model**. If it offers **Download speech model**, tap it once. On earlier versions, open a recording, tap **Transcribe** and allow speech recognition if asked.
5. Open **Recordings**, play something you remember, and check that the day and the sound match.

After one complete sync, Keeper turns **Automatic sync** on and asks whether it may send notifications.

## Today

Today is the feed. It starts with **Recent conversations** from today and yesterday, then lists earlier days.

- **Pause**, at the top, marks time as Private until you resume. The Pendant keeps recording. See [Pause](#pause).
- **A conversation** shows a summary or highlights, possible decisions and follow-ups, and the transcript. Tap any time to hear it. You can ask about just that conversation, or turn a follow-up into a reminder.
- **A day** shows its conversations, daily note, passages and **Private** switch. Swipe sideways or use the arrows for the day before or after. **Go to Date** opens any day.
- **Pull down** to sync.
- **Recaps** holds the morning recap and any prompts you schedule. An alert when one is ready is off until you turn it on, and says only how many are ready.
- **Starred** lists passages you starred.
- **History** opens your [Limitless history](#limitless-history).

Days follow when the words were spoken, not when they were synced. Two lines at the top help you tell what is happening: **Pendant checked** is the last time Keeper reached the recorder, even if there was nothing new. **Last automatic save** is the last time a clip became text by itself.

Keeper writes summaries with Apple's on-device model when the phone has it. Otherwise it picks sentences from the transcript. Check either against the recording before relying on it.

**Catching up on a long queue.** Keeper transcribes the newest audio first, and works through older recordings while the iPhone charges. On iOS 26, **Start a longer run (optional)** asks iOS for more background time. Wait for it to start before you switch apps. It can't start during a sync, and it can pause for one or when the phone locks. Keeper carries on later by itself. If iOS shows **Task failed**, saved transcripts are still kept.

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

**Who's speaking?** Tap a passage, then **Who's speaking?**, and choose **This is me** or a person. The name belongs to that passage only. If the recording is transcribed again, Keeper shows the name on a new passage when more than half of it is time you gave that name. Otherwise it shows no name, and keeps yours in case a later transcript fits. Changing or removing a name also counts for later transcripts. Names from an earlier version of Keeper carry over only if the transcript you gave them on is still saved when you update. Keeper does not learn voices or recognize the same person elsewhere. Names are not sent with a meeting, and Keeper marks them to be left out of iPhone backups.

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
- It does not erase Ask chats made earlier, or to-dos you already accepted. Delete those yourself. An accepted to-do keeps its own text, but the lines it came from are hidden.
- It does not change a backup you already have. That still holds whatever was in Keeper when it was made.
- It does not hide imported Limitless history on the phone. Ask does skip history from days you marked Private and from pauses.

Some details worth knowing:

- After you turn Private on, Keeper tries to remove what it made from those words: conversation cards, to-do suggestions you haven't accepted or dismissed, recap text and the results of scheduled prompts. It usually does this soon afterwards, in the background, and doesn't tell you if it fails. An iPhone backup made before it finishes, or if it fails, may still contain some of that text.
- A day's mark covers the hours that day had when you turned it on, so changing time zone does not uncover anything.
- A transcript counts as Private if any part of its audio falls inside a marked day or a pause.
- Turning a recording's mark off affects that recording only.
- If Keeper says **Private wasn't saved**, turn the switch on again. The recording stays protected only until Keeper closes.

### Pause

Tap **Pause** at the top of Today when you want the next stretch of time to be Private, and **Resume** when it's over. The pause stays on until its end is saved. **The Pendant keeps recording during a pause**, and Keeper still copies and keeps the audio. To stop the recording itself, turn the Pendant off with its button.

- Everything recorded between the two taps is Private, as if you had marked it yourself, including audio that syncs later.
- A recording only partly inside a pause is Private as a whole. A long recording can therefore disappear from Ask and recaps because of a short pause.
- Keeper adds 2 minutes on each side, because the Pendant's clock and the iPhone's can differ. That is an estimate: the Pendant's drift hasn't been measured, and it can differ by more after many days without a sync.
- Today shows when the pause started and how long it has been on. It stays on if you close Keeper, restart the iPhone or change time zone. Keeper never ends it for you and doesn't remind you, so remember to resume.
- **Pauses** lists the finished ones. Removing one asks first, then lets Keeper use the words from that time again, unless another Private mark covers them.
- The **Private** switch on a day or recording doesn't change a pause. If a pause keeps it Private, the page says so.
- If Keeper says **Pause wasn't saved**, tap **Save Again**. Until then the pause lasts only until Keeper closes. If it says the pause wasn't ended, it is still on; tap **Resume** again.
- If the Pendant's battery ran flat, its clock can be wrong until the next sync, and a pause can miss what it recorded. Mark those recordings Private yourself.
- If the iPhone's clock is changed during a pause, Keeper leaves the Pendant's clock alone until you resume, so everything from the pause keeps matching it. The pause may then look longer than it was, and Keeper says so. iOS doesn't tell Keeper when the iPhone restarted, so the same note can appear after a restart.
- A pause can miss some audio in these cases, so check its times under **Pauses** and mark the day Private too:
  - The clock is changed and the iPhone also restarts during one pause, and the clock is set back at some point.
  - The clock is changed before a pause, and Keeper hasn't set the Pendant's clock since. Keeper sets it when it syncs outside such a pause.
  - The clock is changed, and Keeper is started in the background while the iPhone is locked. Keeper can read that a pause is on only after you unlock it, so a sync right then could still set the Pendant to the changed clock.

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

Both work from the oldest page forward. Before each group, Keeper reads its copy on this iPhone again and checks it. It stops at a gap or a copy it can't verify, and always keeps at least the newest 64 pages, about a minute and a half, on the Pendant. If the phone locks first, Auto-free checks again after you unlock it with the Pendant nearby.

[Skipped files](#when-something-goes-wrong) can hold freeing back. Which kind you have is under **Archive → Review skipped files**:

- **Unverified packets, differing copies or quarantined files** stop both kinds of freeing until they are dealt with.
- **Interrupted writes** are leftovers from a save that was cut short. Auto-free compares each one with your saved recordings, and carries on if it finds an identical copy of every one. You don't need to delete them. **Free space on Pendant** doesn't make that comparison, so it won't run while any are there.

There is no waiting period yet between copying a recording and freeing it, and Keeper cannot tell whether an iCloud backup has finished. If you want a second copy first, check your last iPhone backup or save one to Files before you free space. A 24-hour wait is on the [roadmap](../ROADMAP.md).

## Taking a meeting to another app

**One at a time.** Open a conversation in Today, read it through, then choose:

- **Copy meeting prompt and transcript:** stays on the clipboard for 10 minutes.
- **Share meeting:** goes to the app you pick.
- **Use ChatGPT in Writing Tools:** opens an editable copy and hands it to iOS. Select the text, then **Writing Tools → Compose** to use ChatGPT. The Writing Tools action you pick decides where the text is processed. Copy the result before you close it.

Keeper asks you to confirm each time and refuses if any part is Private or the transcript has changed.

**Automatically, with ChatGPT and Shortcuts (iOS 26).** This is off until you set it up, and needs no computer or API key.

1. In **Today → ChatGPT meeting notes**, follow the steps to sign in to ChatGPT in iPhone Settings. The menus differ between iOS versions, and the guide shows yours. Keeper can't see your account.
2. In Shortcuts, make a shortcut called **Keeper Notes** that starts with **Get Next Keeper Meeting**. Add **If**, with the condition **has any value**.
3. Inside the If, add **Use Model**, choose **ChatGPT**, and use the first action's result as the whole prompt. Set the output to **Text** and leave **Follow Up** off.
4. Still inside the If, add **Save Keeper Meeting Notes**. Set **Original Meeting** to the first action's result and **Notes** to the model's response.
5. Under **Automation**, run the shortcut when you open an app you use often, such as Mail, with **Run Immediately**.
6. Back in Keeper, turn on **Allow meeting text in Shortcuts**.

**That switch applies to any shortcut you run while the phone is unlocked, not only this one.** Each run can get at most one work-like conversation from the last 24 hours that started after you turned it on, with a prompt and a random reference number that lets Keeper match the notes to it. Private and unverified ones are left out. Turning it off stops new requests but can't recall text already shared.

The draft appears on that conversation, marked **Notes ready**. Check names, dates and decisions against the transcript. The shortcut sends that text to the model you chose in **Use Model**. Keeper sends nothing to the people who were in the meeting.

## Limitless history

If you exported your Limitless data with [`api_export.py`](export-tools.md), open **Today → History → Import Export Folder…** and choose the folder that contains `lifelogs` and `audio`. Keeper reads the folder without changing it and saves its own copy. You can import again later; nothing is added twice.

You can browse, search and play the history. Ask can quote it, on the phone only. It stays separate from your Pendant recordings and can't be copied, shared or exported. Keeper marks the imported history to be left out of iPhone backups, so **keep the export folder.** Ask chats are included in backups, though, **with any lines they quote from this history.** Deleting a chat removes it from Keeper, but not from a backup that already exists.

An official Limitless export zip can't be imported yet.

## Backups

- **iPhone backup.** Raw recordings, Ask chats, stars, to-dos and recaps are included when Keeper is part of your iPhone's backup. Ask chats bring along anything they quote, including imported Limitless history. Keeper marks these to be left out: transcripts, conversation cards, daily notes, speaker names, imported history, exports and meeting-note drafts from Shortcuts. Keeper can make transcripts again from the audio. Restoring on a phone has not been tested.
- **Save backup to Files** (in **Archive**) writes a dated folder to **Files → On My iPhone → Pendant Keeper → Exports**. Copy it to a computer, then [check the copy](#check-a-backup). To save one recording you can play anywhere, share its audio instead.

### Check a backup

A Keeper backup has its own list of files, `export-manifest.json`. On the computer, run `archive_verify.py` against the copied folder and look for **PASS**. The exact commands are in step 6 of [First iPhone check](../ios/PendantKeeper/README.md#first-iphone-check). They differ from the ones for a Limitless export.

**PASS** means the copy matches that list. It doesn't show that every page on the Pendant ever reached Keeper.

Deleting Keeper deletes everything in it, including the Exports folder.

## When something goes wrong

**A sync finished, but Today is empty.** The new recordings may be from an earlier day; look at the recording date beside the last save. Or the pages held no speech Keeper could play. Today and Recordings say which.

**A sync stopped midway.** Open Keeper with the same Pendant nearby and the phone unlocked. It first checks that the old download has stopped. If the warning stays, tap **Stop interrupted sync**, then **Sync now**. Pages already saved are not lost.

If Keeper still can't find a Pendant that is charged and right next to the phone, its Bluetooth ID may have changed. After a search fails, **Set aside and choose a Pendant** appears. The download stays saved as unfinished, Auto-free turns off, and **Sync now** lets you choose the Pendant again. If the old one ever shows up in that list, choosing it makes Keeper stop and check the old download before anything else. That can still fail if it doesn't connect. Afterwards, a Pendant that had passed the storage-free trial goes on freeing space by itself. While a Pendant still has to confirm a storage-free request, this isn't offered.

**"Pendant reported downloads on."** Another app left the Pendant sending. Close the Limitless app and sync again; Keeper tries to stop the old download by itself.

**The phone is full.** Free some space, then tap **Retry after freeing space**.

**Transcription isn't moving.** Look at **Archive → Transcription** for the reason. A missing speech model or permission is the usual one. Otherwise, leave the phone charging.

**Archive shows "Review skipped files".** These are pages Keeper could not verify, or copies that differ. Your other recordings are unaffected, but these files can [hold back freeing](#freeing-space-on-the-pendant).

1. Sync again, since a good copy may still be on the Pendant.
2. Save a backup to Files, copy it to a computer and [check it](#check-a-backup). It includes the skipped files.
3. Only then consider **Clear skipped files**, which removes the unverified, differing and quarantined ones for good. It leaves **Interrupted writes** alone, and those don't need clearing.

**iOS refuses an update.** Keep the app you have. Deleting it erases its recordings. Check that Signulous signed the update with the same account.

**Reporting a problem.** [Open an issue](https://github.com/tinatsntx/pendant/issues/new/choose) with the build and commit from **Archive → About**. Issues are public. If the report in **Archive → Diagnostics** helps, **post only the few lines that show the problem, never the whole report.** First remove your Pendant's name and every ID, every folder path (such as **Archive root** and **Journal path**), and any dates you'd rather keep to yourself. The report has no audio or transcripts; never post those or API keys. For anything that could expose recordings, follow [Security](../SECURITY.md) instead.
