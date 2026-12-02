import Foundation

/// Frame boundaries on the concatenated packet timeline. Both supported WAV rates
/// have a whole number of frames per 20 ms packet.
struct PCMFrameBudget {
    let packetCount: Int
    let framesPerPacket: Int
    private(set) var writtenFrames = 0
    private(set) var concealedPackets = 0

    func missingFrames(through packets: Int) -> Int {
        max(0, packets * framesPerPacket - writtenFrames)
    }

    mutating func take(_ available: Int, through packets: Int) -> Int {
        let count = min(available, missingFrames(through: packets))
        writtenFrames += count
        return count
    }

    /// Allow an isolated loss in a short clip and up to one quarter in longer clips.
    /// A recording consisting entirely of rejected packets has no playable audio.
    mutating func recordLoss() -> Bool {
        concealedPackets += 1
        return concealedPackets < packetCount && concealedPackets <= max(1, packetCount / 4)
    }
}
