# The Pendant

What we know about the recorder. Much of this was found by the [Limitful](https://github.com/andreibondarev/limitful) project (MIT, at commit `56c4617`), on one Pendant with firmware 1.1.20. Where Keeper has checked something itself, this page says so.

## Button and lights

*Reported by Limitful, from Limitless's help pages, which it says have since gone offline. Not checked with Keeper.*

There is one button, on the side, and one light.

| To do this | Press |
|---|---|
| Turn it on or off | Hold for two seconds |
| Mark a moment | One quick press. Keeper does not show these marks |
| Leave recovery mode (solid red light) | Hold for ten seconds or more, until the light goes out |
| Factory reset | Press and release, then straight away press and hold until the purple light goes out |

> **A factory reset deletes recordings you haven't synced.** It is also how the Pendant enters pairing mode. Don't use it to change phones; see [Moving to a new phone](#moving-to-a-new-phone).

| Light | Meaning |
|---|---|
| Blue | Ready to pair |
| Purple | Factory reset in progress |
| Solid red | Recovery mode |
| Blinking or breathing red | Error |
| White, orange or green | Recording and charging states |

Any ordinary USB-C charger works, but not a Power Delivery (PD) one. The Pendant keeps recording while it charges.

## How much it holds

About **38 hours** of recorded sound. The Pendant reports 95,232 pages of storage, which Keeper has seen too, and Limitful measured about 1.45 seconds of audio per page.

That is 38 hours of sound, not of wearing it, because the Pendant pauses when it is quiet. Syncing copies recordings without removing them. See [freeing space](guide.md#freeing-space-on-the-pendant).

## There is no "stop recording" switch

Limitful looked through the firmware's settings and found none that turns recording off. The Pendant pauses by itself in silence and starts again when it hears sound. The only way to stop it is to turn it off with the button.

Keeper can't pause it either. Marking a day [Private](guide.md#private) controls what happens to the words afterwards. It doesn't stop the recording.

## The clock

The Pendant stamps each page with its own clock. Limitful sets that clock every time it connects, because it can be wrong after the battery runs flat.

**The current Keeper build does not set the clock yet.** After a flat battery, new recordings can carry a wrong date and appear on the wrong day. A Private mark on the right day would then miss them, so mark such recordings Private one by one.

A change in progress will have Keeper set the clock when it connects. Recordings with an impossible date will show as **Date unknown** and count as Private. Dates stamped before the clock was set may still be wrong. The [changelog](../CHANGELOG.md) will say when it ships.

## Moving to a new phone

**Reported by the Limitful project on firmware 1.1.20; not yet tried with Keeper.**

The Pendant refuses a new phone while it remembers the old one. Limitful found a command over USB that makes it forget its pairings and keep its recordings. In their test, the 1,400 pages stored on it survived. They used a computer that had been paired before; a device that had never seen the Pendant was not tried.

**Before you connect the cable**, on the old phone:

1. **Turn off Auto-free Pendant space** in **Pendant → Sync**, before the last sync. Don't use **Free space on Pendant** either.
2. **Tap Sync now** until **Last sync** says **Complete** with no **Remaining** row. This covers only the latest sync. The page the Pendant is still recording isn't counted and stays on the Pendant.
3. **Check for pages missing from earlier syncs.** After that sync, open **Pendant → Archive → Diagnostics** and tap **Export & share diagnostic report**. Open the saved file in **Files → On My iPhone → Pendant Keeper → Exports** and look under **Selected Pendant & Sync Journal**.
   - If there is a line starting **Outstanding windows**, pages from an earlier sync are still missing. **Stop here and don't unpair.**
   - Also stop if the report has a line starting **journalProblem** or **libraryProblem**, because the check can't be trusted then.
   - With none of those lines, go on. Keep the report to yourself; it contains your Pendant's name and ID.
4. **Look for skipped files.** If **Archive** shows **Review skipped files**, open it and note the counts. Don't clear them.
5. **Tap Save backup to Files, copy the folder to a computer and check the copy**, following [Check a backup](guide.md#check-a-backup). Go on only if it says **PASS**, and keep that copy. PASS shows that the copy matches what Keeper exported, not that Keeper has every page. That is why step 3 matters.
6. Keep Keeper and its recordings on the old phone.

**Then change phones.** Stop if anything looks different from what is written here, and don't try other commands.

1. **Connect the Pendant to a computer** with its USB cable.
2. **Open a serial terminal** on the Pendant's port at 115200 baud. The prompt should be exactly `uart:~$`; log lines may scroll past it. If you don't see that prompt, unplug the Pendant and stop.
3. **Type only this** and press Return:

   ```
   ble unpair
   ```

   > **Type nothing else.** The same prompt accepts commands that erase every recording.

   The reply should be `Unpaired BLE devices`. If you see anything else, or nothing, unplug the Pendant and stop. Don't type it again.

4. **On the old phone,** open **Settings → Bluetooth**, tap the **ⓘ** beside the Pendant and choose **Forget This Device**.
5. **On the new phone,** turn Bluetooth off and on, open Keeper, go to **Pendant → Sync** and tap **Sync now**. Accept the pairing request if iOS shows one. If it won't pair, stop there. Your checked backup is safe, and the recordings should still be on the Pendant.

Your archive does not move with the Pendant. What Keeper already copied stays on the old phone, so keep that phone, or a backup you have checked, until you are sure. The new phone may also download pages the old one already has.

## Battery reading

In Keeper's first tests the Pendant reported 77% on the charger while the Limitless app showed 100%. Off the charger both said 100%. The cause isn't known, so trust the reading more when it isn't charging.

## For developers

Protocol notes and Keeper's own hardware trials are in [M2: protocol review](m2-protocol-review.md), [M3: iPhone trial](m3-iphone-trial.md) and [the first real sync](keeper-real-page-sync.md). Limitful's [hardware notes](https://github.com/andreibondarev/limitful/blob/56c4617/docs/pendant.md) cover the USB console and chips.
