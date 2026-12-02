enum AudioReadBounds {
    static func frameCount(upTo count: UInt32, position: Int64, end: Int64) -> UInt32 {
        guard position < end else { return 0 }
        let remaining = end - position
        return UInt32(min(Int64(count), remaining))
    }

    // A codec can report a packet-rounded length. Apply this tolerance only after
    // an empty read, against physical EOF rather than the end of a recognition window.
    static func isAtFileEnd(position: Int64, length: Int64, framesPerPacket: UInt32) -> Bool {
        position >= length - Int64(max(1, framesPerPacket))
    }
}
