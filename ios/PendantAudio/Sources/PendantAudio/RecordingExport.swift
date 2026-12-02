import AudioToolbox
import AVFoundation
import Darwin
import Foundation
import PendantCore

/// A decoded export and the number of source packets replaced with 20 ms of silence.
public struct AudioExportResult: Sendable, Equatable {
    public let url: URL
    public let concealedPackets: Int
}

extension RecordingIndex {
    /// Export an AAC M4A for playback and sharing. This call performs blocking file I/O.
    public func exportM4A(_ recording: Recording) throws -> URL {
        try exportM4AResult(recording).url
    }

    public func exportM4AResult(_ recording: Recording) throws -> AudioExportResult {
        try exportPCM(recording, sampleRate: PendantOpus.sampleRate, extension: "m4a", settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: PendantOpus.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 48_000
        ])
    }

    /// Export mono 16-bit PCM WAV at the requested rate in Hz. This call performs blocking file I/O.
    public func exportWAV(_ recording: Recording, sampleRate: Int = 16_000) throws -> URL {
        try exportWAVResult(recording, sampleRate: sampleRate).url
    }

    public func exportWAVResult(_ recording: Recording, sampleRate: Int = 16_000) throws -> AudioExportResult {
        try exportWAVResult(recording, sampleRate: sampleRate, allowCloudDownload: true)
    }

    /// Automatic recognition must stay local even when maintenance moves a page after indexing.
    public func exportLocalWAV(_ recording: Recording) throws -> URL {
        try exportWAVResult(recording, sampleRate: 16_000, allowCloudDownload: false).url
    }

    private func exportWAVResult(_ recording: Recording, sampleRate: Int, allowCloudDownload: Bool) throws -> AudioExportResult {
        guard sampleRate == 16_000 || sampleRate == 22_050 else { throw AudioError.invalidSampleRate }
        return try exportPCM(recording, sampleRate: sampleRate, extension: "wav", allowCloudDownload: allowCloudDownload, settings: [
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
            return 0
        }.url
    }

    private func exportPCM(_ recording: Recording, sampleRate: Int, extension suffix: String, allowCloudDownload: Bool = true,
                           settings: [String: Any]) throws -> AudioExportResult {
        // Earlier PCM exports could count a silently dropped packet as decoded.
        try cachedExport(recording, filenameSuffix: "-pcm2-\(sampleRate).\(suffix)") { url in
            let file = try AVAudioFile(forWriting: url, settings: settings)
            defer { file.close() }
            var reader = PacketReader(pages: pages, slices: recording.slices, allowCloudDownload: allowCloudDownload)
            return try OpusDecoder.decode(packetCount: recording.packetCount, format: file.processingFormat,
                                          nextPacket: { try reader.next() }, write: { try file.write(from: $0) })
        }
    }

    func cachedExport(_ recording: Recording, filenameSuffix: String,
                      generate: (URL) throws -> Int) throws -> AudioExportResult {
        guard recording.archiveRoot == pages.root else { throw AudioError.incompatibleRecording }
        try Task.checkCancellation()
        let directory = try workingDirectory()
        let name = "recording-\(recording.firstIndex)-\(recording.playbackRevision.digest)\(filenameSuffix)"
        let final = directory.appending(path: name)
        let attribute = "com.pendantkeeper.audio.concealed-packets"
        let countSize = MemoryLayout<UInt32>.size
        var storedCount: UInt32 = 0
        if let attributes = try? final.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
           attributes.isRegularFile == true, attributes.isSymbolicLink == false, (attributes.fileSize ?? 0) > 0,
           getxattr(final.path, attribute, &storedCount, countSize, 0, XATTR_NOFOLLOW) == countSize,
           Int(UInt32(littleEndian: storedCount)) <= recording.packetCount {
            // Opening the URL for sharing does not reliably advance the filesystem access time.
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: final.path)
            return AudioExportResult(url: final, concealedPackets: Int(UInt32(littleEndian: storedCount)))
        }

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appending(path: ".\(UUID().uuidString)\(filenameSuffix)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let concealed = try generate(temporary)
        try Task.checkCancellation()
        // The count travels with the audio inode through the atomic rename. On a volume
        // without extended attributes this export still succeeds and the next call regenerates it.
        storedCount = UInt32(concealed).littleEndian
        _ = setxattr(temporary.path, attribute, &storedCount, countSize, 0, XATTR_NOFOLLOW)
        // Publish beside the temporary file so concurrent exports can only see complete files.
        guard rename(temporary.path, final.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return AudioExportResult(url: final, concealedPackets: concealed)
    }
}

/// Retain just the current page's packets during a PCM export.
private struct PacketReader {
    let pages: ArchivePages
    let slices: [PageSlice]
    let allowCloudDownload: Bool
    private var nextSlice = 0
    private var remaining: ArraySlice<Data> = []

    init(pages: ArchivePages, slices: [PageSlice], allowCloudDownload: Bool = true) {
        self.pages = pages
        self.slices = slices
        self.allowCloudDownload = allowCloudDownload
    }

    mutating func next() throws -> Data? {
        if let packet = remaining.popFirst() { return packet }
        guard nextSlice < slices.count else { return nil }
        try Task.checkCancellation()
        let slice = slices[nextSlice]
        nextSlice += 1
        let page: FlashPage
        do {
            page = try pages.resolvedPage(slice.entry, allowCloudDownload: allowCloudDownload)
        } catch let failure as ArchivePages.ReadFailure {
            throw AudioError.pageUnavailable(slice.entry.index, failure.reason)
        } catch let error as ArchiveOffloadError {
            throw error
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
