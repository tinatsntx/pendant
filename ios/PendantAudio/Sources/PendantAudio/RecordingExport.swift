import AudioToolbox
import AVFoundation
import CryptoKit
import Darwin
import Foundation
import PendantCore

extension RecordingIndex {
    /// Export an AAC M4A for playback and sharing. This call performs blocking file I/O.
    public func exportM4A(_ recording: Recording) throws -> URL {
        try exportPCM(recording, sampleRate: PendantOpus.sampleRate, extension: "m4a", settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: PendantOpus.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 48_000
        ])
    }

    /// Export mono 16-bit PCM WAV at the requested rate in Hz. This call performs blocking file I/O.
    public func exportWAV(_ recording: Recording, sampleRate: Int = 16_000) throws -> URL {
        guard (8_000...192_000).contains(sampleRate) else { throw AudioError.invalidSampleRate }
        return try exportPCM(recording, sampleRate: sampleRate, extension: "wav", settings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ])
    }

    /// Export the original Opus packets in an Ogg container. This call performs blocking file I/O.
    public func exportOgg(_ recording: Recording) throws -> URL {
        try cachedExport(recording, filenameSuffix: ".ogg") { file in
            var reader = PacketReader(pages: pages, slices: recording.slices)
            var frames: [Data] = []
            frames.reserveCapacity(recording.packetCount)
            while let packet = try reader.next() { frames.append(packet) }
            try OggOpus.mux(frames: frames).write(to: file)
        }
    }

    private func exportPCM(_ recording: Recording, sampleRate: Int, extension suffix: String,
                           settings: [String: Any]) throws -> URL {
        try cachedExport(recording, filenameSuffix: "-\(sampleRate).\(suffix)") { url in
            let file = try AVAudioFile(forWriting: url, settings: settings)
            defer { file.close() }
            var reader = PacketReader(pages: pages, slices: recording.slices)
            try OpusDecoder.decode(packetCount: recording.packetCount, format: file.processingFormat,
                                   nextPacket: { try reader.next() }, write: { try file.write(from: $0) })
        }
    }

    private func cachedExport(_ recording: Recording, filenameSuffix: String,
                              generate: (URL) throws -> Void) throws -> URL {
        guard recording.archiveRoot == pages.root else { throw AudioError.incompatibleRecording }
        try Task.checkCancellation()
        var digest = SHA256()
        digest.update(data: Data("PendantAudio export v1\n\(recording.id)\n".utf8))
        for slice in recording.slices {
            let identity = "\(slice.entry.sha256):\(slice.packets.lowerBound):\(slice.packets.upperBound)\n"
            digest.update(data: Data(identity.utf8))
        }
        let directory = try workingDirectory()
        let name = "recording-\(recording.firstIndex)-\(hexDigest(digest.finalize()))\(filenameSuffix)"
        let final = directory.appending(path: name)
        if let attributes = try? final.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
           attributes.isRegularFile == true, attributes.isSymbolicLink == false, (attributes.fileSize ?? 0) > 0 {
            return final
        }

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appending(path: ".\(UUID().uuidString)\(filenameSuffix)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try generate(temporary)
        try Task.checkCancellation()
        // Publish beside the temporary file so concurrent exports can only see complete files.
        guard rename(temporary.path, final.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return final
    }
}

/// Retain just the current page's packets during a PCM export.
private struct PacketReader {
    let pages: ArchivePages
    let slices: [PageSlice]
    private var nextSlice = 0
    private var remaining: ArraySlice<Data> = []

    init(pages: ArchivePages, slices: [PageSlice]) {
        self.pages = pages
        self.slices = slices
    }

    mutating func next() throws -> Data? {
        if let packet = remaining.popFirst() { return packet }
        guard nextSlice < slices.count else { return nil }
        try Task.checkCancellation()
        let slice = slices[nextSlice]
        nextSlice += 1
        let page: FlashPage
        do {
            page = try pages.withPage(slice.entry) { handle, stamp in
                try pages.verifiedPage(slice.entry, handle: handle, stamp: stamp)
            }
        } catch let failure as ArchivePages.ReadFailure {
            throw AudioError.pageUnavailable(slice.entry.index, failure.reason)
        } catch {
            throw AudioError.pageUnavailable(slice.entry.index, .unreadablePage)
        }
        guard page.classification == .audio || page.classification == .unverified,
              page.index == slice.entry.index,
              page.session == slice.entry.scope.session, slice.packets.upperBound <= page.frames.count else {
            throw AudioError.pageUnavailable(slice.entry.index, .malformedPage)
        }
        remaining = page.frames[slice.packets]
        return remaining.popFirst()
    }
}
