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

## Recovering an interrupted batch

1. Before showing **Record the test phrase**, Pendant Trial verifies a matching status reply with downloads OFF and saves the baseline and original window locally. Relaunch if the post-recording check times out. **Resume saved download** is available for the active original window once its report establishes the page range. If the app could only save the baseline, choose **Abandon unverifiable window…** to retire the window and keep its evidence. The recording remains on the Pendant.
2. If a prior batch may still be active, **Resume saved download** stops it before attempting another download. Use **Retry batch cleanup** for an unverifiable window or **Finish batch cleanup** for an abandoned one. If prompted, choose **Identify the saved Pendant** and confirm the same physical recorder used for the original window.
3. If cleanup times out, relaunch and choose **Check idle on a fresh connection** to query the recorder without another stop command. **Log an idle observation…** records an independent status observation. The app requires its own matching OFF reply before clearing the batch gate. A disconnected recorder, an unanswered query, and the recording light provide no stop evidence.
4. Status and the matching request ID must arrive in one reassembled reply. The app accepts explicit OFF. When the mode is omitted, the app requires `has_all_fields = true` and a valid storage status. This firmware behavior is unverified for the review build. [Pinned protocol schema](https://github.com/MAkcanca/pendant-cli/blob/5e0eace94042096a74944861cc4d60060cd3aa8f/proto/server.proto#L90) · [Protocol Buffers field presence](https://protobuf.dev/programming-guides/field_presence/)
5. **Needs owner review** lists conflicting recovery paths. To proceed, choose **Abandon conflicting records…** if all copies refer to the same physical Pendant. The app keeps the source bytes and archives. Identify that Pendant and complete batch cleanup before starting a new trial. Abandonment and cleanup preserve recorder storage.

The app uses the private journal at `Library/Application Support/Pendant Trial Recovery/recovery-state.json`. USB file sharing exposes new reports, archives, and a journal copy under `Documents/Trial Evidence`. Older `.active-batch` markers and trial folders stay in place. Conflict snapshots are saved as `owner-review-<UUID>.json` in the private recovery directory and copied to **Trial Evidence** for export. Keep these files with the trial evidence.

## Implication for M4

At the final trial the oldest stored page was 2610595. The app discarded the four pages preceding the test window in memory during each pass. A cumulative deletion ACK through 2610611 would also cover those four unverified pages. This recording window is therefore unsuitable for a synthetic-only M4 deletion trial.
