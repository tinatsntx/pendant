import CoreBluetooth

@MainActor
enum InactiveBluetooth {
    // Protocol reference only. No central manager is constructed in M1.
    // pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f
    // src/pendant_client/__init__.py:13-15.
    static let service = CBUUID(string: "632de001-604c-446b-a80f-7963e950f3fb")
    static let write = CBUUID(string: "632de002-604c-446b-a80f-7963e950f3fb")
    static let notify = CBUUID(string: "632de003-604c-446b-a80f-7963e950f3fb")
}
