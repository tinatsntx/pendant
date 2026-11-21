# M3 non-deleting download on iPhone

On November 20, 2026, Pendant Trial recovered the same 13 pages from the paired Pendant after the iPhone app was killed during transfer. The recording occupied pages 2610599 through 2610611 inclusive. The iPhone used its existing Bluetooth pairing, and Limitless remained closed during the trials.

The case markings identify the tested Pendant as model `LS-PT-01`, FCC ID `2BL99-LSPT01`, and Canadian certification ID `33242-LSPT01`. The model and FCC ID also appear in the [certification test report](https://fcc.report/FCC-ID/2bl99lspt01/7877889.pdf).

| Physical test | Build | Result |
| --- | --- | --- |
| Two downloads over separate connections | `60443bc` | Each pass saved all 13 pages. An independent USB readback matched the session, page index, SHA-256 of the flash payload, and SHA-256 of the complete storage buffer for every page. |
| Offline playback from the USB copies | Capture from `60443bc` | Each copy decoded to the same 283,840 mono PCM samples at 16 kHz. The operator heard the test phrase twice during a single 17.74-second playback. |
| First interruption | `60443bc` | After SIGKILL, three verified pages remained in the partial archive. The first relaunch reported the full stored range but returned zero test pages before its timeout. The app stopped the batch. A subsequent relaunch retrieved all 13 pages twice with matching hashes. |
| Interruption after the recovery fix | `00d8ae4` | After SIGKILL, one verified page remained in the partial archive. On the first relaunch, the app stopped the interrupted batch, disconnected and reconnected, and downloaded the same 13 pages twice in nine seconds. Both passes matched the original USB captures for every page. |

The Mac sent SIGKILL only to the identified Pendant Trial process and confirmed that it exited. The partial archive and each recovery pass were exported separately. Recovery used fresh archives, so each successful pass had to receive every page again. A preliminary transfer that finished before the signal was excluded from the interruption results.

The fixed build passed all four iOS Simulator tests, the signed iPhone build's networking linkage check, and the compile-time check that the deletion ACK is unavailable. The hardware command logs contain only status requests and batch start/stop commands.

## Implication for M4

At the final trial the oldest stored page was 2610595. The app discarded the four pages preceding the test window in memory during each pass. A cumulative deletion ACK through 2610611 would also cover those four unverified pages. This recording window is therefore unsuitable for a synthetic-only M4 deletion trial.
