# M2 protocol source review

This source audit compares the M0 and M0.1 code on `main` at `14bfe49` with Omi
`fab07e226686d94f8ae506f5f83c64de947f53b6` and pendant-cli
`5e0eace94042096a74944861cc4d60060cd3aa8f`. The M2 probe reads standard GATT
metadata. The November 20 trial below covers service discovery and standard
metadata reads on one Pendant. The proprietary protocol remains unverified.

| Area | What the pinned sources establish | Consequence |
| --- | --- | --- |
| Service and characteristics | Omi and pendant-cli identify the same Pendant service and the same proprietary TX and RX characteristics. Both identify the standard Battery Service and Battery Level. Pendant-cli uses the first byte as a percentage. | The probe filters on the Pendant service and reads Battery Level once. It discovers neither proprietary characteristic. The probe accepts a single byte in `0...100` and leaves the field empty for other values. The pinned sources do not establish that the Pendant always returns exactly one byte. |
| Firmware revision | Omi lists Device Information and Firmware Revision in its generic Bluetooth UUID table. Its Limitless device model uses a placeholder firmware value. The pendant-cli protobuf schema describes a firmware value in the proprietary device-info response. | Visibility and UTF-8 encoding of the standard characteristic on the Pendant remain unverified. If the service or characteristic is missing, the characteristic has no read property, or its returned bytes are invalid, the probe leaves the firmware field empty and returns `partial` when the rest of the trial completes. |
| BLE framing | Both parsers use wrapper fields 1–4 for message index, sequence, fragment count, and payload. Both accept an omitted sequence as zero. PendantCore imposes stricter field and size checks and rejects conflicting duplicate fragments. | M2 carries no proprietary transport or reassembly code. The negotiated limit and actual device framing remain later test questions. |
| Command envelope | Omi and pendant-cli agree on RequestData field 30 and command fields 6 (clock), 8 (mode), and 21 (status). Omi uses a signed clock parameter and pendant-cli declares an unsigned scalar. Both identify field 7 as cumulative page reclamation. | M2 links neither the command encoders nor PendantCore. The probe omits the optional proprietary status request. |
| Storage status | Omi's parser expects the wrapper path 4/5/5. The pendant-cli schema puts DeviceStatus in field 5 and its StorageState in field 5. In that schema the top-level field 4 is an authentication message. | Treat the layouts as unverified on this firmware. Neither is evidence of a device boundary. M2 reads no storage status. |
| Page and audio shape | The sources agree on StorageBuffer fields 2, 5, and 6 for session, index, and page. Pendant-cli gives explicit audio fields 4/5 and encrypted field 13. Omi uses recursive packet salvage and recognizes plausible Opus TOC bytes. | Preserve these as separate interpretations. Real page layouts, encryption, and complete decode belong to M3. The M2 probe receives no audio pages. |
| Existing pairing | Pendant-cli documents one bond at a time. Apple says connected peripherals returned by CoreBluetooth can include connections another app established. | A reset-free connection from PendantKeeper on the same iPhone is the M2 hypothesis. The operator selects the device and cancels any unexpected pairing prompt. |

A GATT discovery or read error yields `failed`. Disconnect confirmation refers
to the probe's local CoreBluetooth connection. A disconnect callback can confirm
that the local connection ended and still report an error in the same trial.

Source references

- [Omi BLE UUID and standard metadata tables](https://github.com/BasedHardware/omi/blob/fab07e226686d94f8ae506f5f83c64de947f53b6/desktop/macos/Desktop/Sources/Bluetooth/DeviceUUIDs.swift#L52-L69), [Pendant UUIDs](https://github.com/BasedHardware/omi/blob/fab07e226686d94f8ae506f5f83c64de947f53b6/desktop/macos/Desktop/Sources/Bluetooth/DeviceUUIDs.swift#L112-L116), [Limitless firmware placeholder](https://github.com/BasedHardware/omi/blob/fab07e226686d94f8ae506f5f83c64de947f53b6/desktop/macos/Desktop/Sources/Bluetooth/Connections/LimitlessDeviceConnection.swift#L1127-L1134)
- [Omi envelope and commands](https://github.com/BasedHardware/omi/blob/fab07e226686d94f8ae506f5f83c64de947f53b6/app/ios/Runner/Limitless/LimitlessProtocol.swift#L85-L156), [storage page](https://github.com/BasedHardware/omi/blob/fab07e226686d94f8ae506f5f83c64de947f53b6/app/ios/Runner/Limitless/LimitlessProtocol.swift#L212-L270), [audio salvage and status](https://github.com/BasedHardware/omi/blob/fab07e226686d94f8ae506f5f83c64de947f53b6/app/ios/Runner/Limitless/LimitlessProtocol.swift#L396-L508)
- [Pendant-cli UUIDs](https://github.com/MAkcanca/pendant-cli/blob/5e0eace94042096a74944861cc4d60060cd3aa8f/src/pendant_client/__init__.py#L10-L19), [frame reassembly](https://github.com/MAkcanca/pendant-cli/blob/5e0eace94042096a74944861cc4d60060cd3aa8f/src/pendant_client/ble.py#L188-L230), [battery read](https://github.com/MAkcanca/pendant-cli/blob/5e0eace94042096a74944861cc4d60060cd3aa8f/src/pendant_client/ble.py#L448-L455), [pairing behavior](https://github.com/MAkcanca/pendant-cli/blob/5e0eace94042096a74944861cc4d60060cd3aa8f/README.md#L79-L95)
- [Pendant-cli status and command schemas](https://github.com/MAkcanca/pendant-cli/blob/5e0eace94042096a74944861cc4d60060cd3aa8f/proto/server.proto#L95-L198), [StorageBuffer and StorageState](https://github.com/MAkcanca/pendant-cli/blob/5e0eace94042096a74944861cc4d60060cd3aa8f/proto/server.proto#L281-L297), [page and audio schema](https://github.com/MAkcanca/pendant-cli/blob/5e0eace94042096a74944861cc4d60060cd3aa8f/proto/flash_page.proto#L23-L64)
- [Bluetooth SIG Assigned Numbers](https://www.bluetooth.com/wp-content/uploads/Files/Specification/HTML/Assigned_Numbers/out/en/index-en.html), [Apple CoreBluetooth retrieval API](https://developer.apple.com/documentation/corebluetooth/cbcentralmanager/retrieveconnectedperipherals%28withservices%3A%29)

## Physical iPhone trials, November 20, 2026

The signed probe at `27045c4` ran on the iPhone already used with Limitless.
The first trial stopped before device selection. The operator reported accepting
an iOS prompt. The USB record contains no metadata or pairing history for that trial.

| Completed trial (Central time) | Connection route | Limitless before | Probe battery | Limitless after | Probe disconnect |
| --- | --- | --- | --- | --- | --- |
| 8:57 p.m., on charger | Already connected | 100% | 77% | 100% | Confirmed |
| 9:25 p.m., off charger | Already connected | 100% | 100% | 100% | Confirmed |

Both completed trials returned `partial`. The Pendant exposed its proprietary
service and the standard Battery Service. The standard Device Information
service was absent, so the probe could not read a firmware revision. Limitless
displayed `v1.1.20` and 0 KB ready for upload after each trial. The source of
the earlier battery discrepancy is unresolved.

The existing iPhone connection supported read-only metadata access without a
factory reset. M3 must establish separately whether the Pendant retains pages
after a download without an acknowledgement, including across an interrupted
download.
