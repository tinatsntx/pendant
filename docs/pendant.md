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

> **A factory reset deletes recordings you haven't synced.** It is also how the Pendant enters pairing mode. Don't use it to change phones; see [Moving to a new iPhone](#moving-to-a-new-iphone).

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

Keeper can't pause it either. Its [Pause](guide.md#pause) button, like marking a day [Private](guide.md#private), controls what happens to the words afterwards. It doesn't stop the recording.

## The clock

The Pendant stamps each page with its own clock. Limitful sets that clock every time it connects, because it can be wrong after the battery runs flat.

Keeper sets it too, to the iPhone's time, before it downloads. If that fails, the sync goes on without it. Keeper skips this during a [pause](guide.md#pause) while the iPhone's clock is more than 30 seconds off the clock you paused by, and until it has read your Private marks after opening. Recordings with an impossible date show as **Date unknown** and count as Private.

After a flat battery, what the Pendant records before the next sync can still carry a wrong date that looks possible, and appear on the wrong day. A Private mark on the right day, or a pause, would then miss it, so mark such recordings Private one by one.

## Moving to a new iPhone

**Keeper doesn't support moving the Pendant to a new iPhone yet. Keep using the same iPhone.**

The [Limitful](https://github.com/andreibondarev/limitful/blob/56c4617/docs/pendant.md) project reports a USB route that keeps the recordings, on firmware 1.1.20. Keeper hasn't tested it, and nobody has verified that Keeper on a new iPhone can recover the recordings still on the Pendant. We will add a checked procedure here after testing it.

**Never use the erase or factory-reset commands.** They delete recordings.

## Battery reading

In Keeper's first tests the Pendant reported 77% on the charger while the Limitless app showed 100%. Off the charger both said 100%. The cause isn't known, so trust the reading more when it isn't charging.

## For developers

Protocol notes and Keeper's own hardware trials are in [M2: protocol review](m2-protocol-review.md), [M3: iPhone trial](m3-iphone-trial.md) and [the first real sync](keeper-real-page-sync.md). Limitful's [hardware notes](https://github.com/andreibondarev/limitful/blob/56c4617/docs/pendant.md) cover the USB console and chips.
