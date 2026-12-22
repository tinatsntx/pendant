# Roadmap

What is planned, what might come later, and what we decided against. The [README](README.md#status) says what works today. The reasoning is in the [adoption plan](docs/limitful-adoption-plan.md).

## Next

**Safety**

- Set the Pendant's clock on connecting. Show recordings with an impossible date as "Date unknown" and treat them as Private.
- Make freeing Pendant space wait until a checked copy is 24 hours old, and warn when the Pendant is above about 80% full.
- Say clearly when the Pendant has forgotten this iPhone, and what to do about it.
- Check that a new iPhone doesn't store the same recordings twice.
- Tighten the line between "home network" and "cloud", before any model off the phone may read your text.

**Website**

- Replace the previous site with a "we've moved" page.
- A Lifelog viewer that runs in your browser: open an export folder from your computer to read, search and listen. It will upload nothing and store nothing.
- Made-up demo data, so the viewer can be tried and screenshots never show real recordings.

**Then, in the app, in this order**

1. Ask can use your to-dos as sources.
2. Speaker names survive transcribing a recording again.
3. A **Pause** button that marks time as Private until you resume. The Pendant keeps recording, and the button will say so.
4. Transcript export, after its [privacy review](https://github.com/tinatsntx/pendant/issues/32), including an export for the web viewer. Private recordings are always left out.
5. Recording with the iPhone's microphone, then choices about how long to keep recordings, then translation.

## Later

- Search by meaning, if it beats word search in a test on Keeper's own data.
- Test Apple's speech recognition on recordings with nobody speaking.
- Importing an official Limitless export zip, once we have a real one to test with.
- Automatic speaker names. This is deferred until something clearly beats always guessing the main speaker on real recordings the owner has labelled. [So far nothing has.](docs/experiments.md#can-software-tell-who-is-speaking)
- Calendar names, from the iPhone's own calendar.
- A read-only page for the Pendant's USB console.
- A local connector, so a desktop assistant can read an export folder on your computer.
- A short video, once the main screens stop changing.

## Dropped, with reasons

- **A hosted Keeper service.** It would put private recordings on someone else's server.
- **Viewing recordings from the iPhone over Wi-Fi.** Words would leave the phone on every page view, and it would work only while Keeper is open.
- **ChatGPT and Claude web connectors.** They need a server that can be reached from the internet, which means one of the two above.
- **Cloud transcription.** It sends raw audio away, and in Limitful's test it was no better at naming speakers.
- **Moving recordings through iCloud Drive to the web viewer.** The app you install has no iCloud Drive access.
- **Unpairing the Pendant over Bluetooth.** The same command in a slightly different form erases it.
- **Dimming the Pendant's light.** The light tells people around you that it is recording.
- **Freeing the Pendant during a download.** Keeper frees only what it has copied and checked.
- **Analytics,** in the app or on the website.
- **Desktop and Android apps, screen recording, meeting bots, firmware updates and subscriptions.** Keeper is one iPhone app for one recorder.
