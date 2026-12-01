import Foundation

enum ProbeGATT {
    // pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f
    // src/pendant_client/__init__.py:10-19 and ble.py:448-455.
    // omi@fab07e226686d94f8ae506f5f83c64de947f53b6
    // desktop/macos/Desktop/Sources/Bluetooth/DeviceUUIDs.swift:112-115.
    static let pendantService = "632DE001-604C-446B-A80F-7963E950F3FB"

    enum Reading: CaseIterable {
        case battery, firmware

        // Omi DeviceUUIDs.swift:52-54,66-69 lists these standard GATT UUIDs.
        // Firmware availability on this Pendant is UNVERIFIED. Omi's Limitless
        // model uses a placeholder (LimitlessDeviceConnection.swift:1132).
        // An absent value is a partial result.
        var service: String { self == .battery ? "180F" : "180A" }
        var characteristic: String { self == .battery ? "2A19" : "2A26" }
        var label: String { self == .battery ? "Battery level" : "Firmware revision" }

        func record(_ data: Data?, in metadata: inout ProbeMetadata) {
            switch self {
            case .battery:
                // pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f
                // src/pendant_client/ble.py:450-455 reads the first byte as a 0...100 percentage.
                // UNVERIFIED: The Pendant always returns exactly one byte. Reject longer values.
                if let data, data.count == 1, let value = data.first, value <= 100 {
                    metadata.batteryPercent = Int(value)
                } else {
                    metadata.notes.append("Battery level was not a one-byte percentage.")
                }
            case .firmware:
                // UNVERIFIED: The Pendant exposes the standard Firmware Revision value as UTF-8.
                // Omi@fab07e226686d94f8ae506f5f83c64de947f53b6 desktop/macos/Desktop/Sources/
                // Bluetooth/Connections/LimitlessDeviceConnection.swift:1127-1134 supplies a placeholder.
                // Keep the value absent if decoding fails or the result is blank or has control characters.
                if let data, let text = String(data: data, encoding: .utf8),
                   !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                   !text.trimmingCharacters(in: .whitespaces).isEmpty {
                    metadata.firmwareRevision = text
                } else {
                    metadata.notes.append("Firmware revision was not a nonempty UTF-8 string.")
                }
            }
        }
    }
}
