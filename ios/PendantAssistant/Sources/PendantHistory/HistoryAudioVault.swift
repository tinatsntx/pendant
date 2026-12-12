import Foundation

// The C calls, under names no method here shadows.
private func posixOpenAt(_ folder: Int32, _ name: String, _ flags: Int32) -> Int32 { openat(folder, name, flags) }
private func posixCreateAt(_ folder: Int32, _ name: String, _ flags: Int32) -> Int32 { openat(folder, name, flags, 0o600) }
private func posixWrite(_ descriptor: Int32, _ buffer: UnsafeRawPointer?, _ count: Int) -> Int { write(descriptor, buffer, count) }
private func posixReadAt(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int, _ offset: Int64) -> Int {
    pread(descriptor, buffer, count, off_t(offset))
}

/// Verified Ogg audio from imported history, kept apart from everything else: the history's own `audio`
/// folder, never the recording archive. Each file is named by its SHA-256 (`<digest>.ogg`), so the same
/// audio imported twice is stored once, and a name can't point anywhere else.
///
/// A file is kept only when the bytes copied match the size and SHA-256 the export recorded for it and
/// start with an Ogg page (`OggS`, version 0). The copy is written to a temporary name, flushed, read
/// back and checked again, then renamed into place, so a name in the folder always holds verified audio.
/// On iOS each file gets `completeUnlessOpen` protection.
struct HistoryAudioVault: Sendable {
    /// The `audio` folder, resolved.
    let directory: URL
    let limits: HistoryLimits

    enum Outcome: Equatable {
        /// Copied now.
        case stored(digest: String, bytes: Int64)
        /// Already here and verified again.
        case present(digest: String, bytes: Int64)
    }

    /// Why a window's audio was not kept.
    struct Failure: Error, Equatable {
        var kind: HistoryProblem.Kind
        /// The disk is full: the import should stop rather than skip on.
        var full = false
    }

    /// Copies the first candidate of `window` that verifies. Throws the last candidate's failure when none does.
    func store(_ window: HistoryAudioWindow, day: String, from folder: LimitlessExportFolder) throws(Failure) -> Outcome {
        var last = Failure(kind: .audioMissing)
        for candidate in window.candidates {
            do throws(Failure) {
                return try store(candidate, day: day, from: folder)
            } catch {
                if error.full || error.kind == .audioNotSaved { throw error }
                last = error
            }
        }
        throw last
    }

    func store(_ candidate: HistoryAudioWindow.Candidate, day: String, from folder: LimitlessExportFolder) throws(Failure) -> Outcome {
        guard HistoryDigest.isHex(candidate.digest), candidate.bytes > 0, candidate.bytes <= limits.maximumAudioBytes else {
            throw Failure(kind: .windowRecordInvalid)
        }
        let target = candidate.digest + ".ogg"
        let vault = try openFolder()
        defer { close(vault) }
        if verify(name: target, in: vault, digest: candidate.digest, bytes: candidate.bytes) {
            return .present(digest: candidate.digest, bytes: candidate.bytes)
        }
        let source: HistoryReadFile
        do {
            guard let opened = try folder.openAudio(day: day, fileName: candidate.fileName) else { throw Failure(kind: .audioMissing) }
            source = opened
        } catch let failure as Failure {
            throw failure
        } catch HistoryFileFailure.tooLarge {
            throw Failure(kind: .audioTooLarge)
        } catch HistoryFileFailure.link {
            throw Failure(kind: .linkNotFollowed)
        } catch {
            throw Failure(kind: .audioMissing)
        }
        guard source.size == candidate.bytes else { throw Failure(kind: .audioSizeMismatch) }

        let temporary = ".partial-\(UUID().uuidString)"
        let output = posixCreateAt(vault, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC)
        guard output >= 0 else { throw Failure(kind: .audioNotSaved, full: errno == ENOSPC) }
        var renamed = false
        defer { if !renamed { unlinkat(vault, temporary, 0) } }
        do {
            defer { close(output) }
            #if os(iOS)
            // Class B, the same as `completeUnlessOpen`.
            guard fcntl(output, F_SETPROTECTIONCLASS, 2) != -1 else { throw Failure(kind: .audioNotSaved) }
            #endif
            var digest = HistoryDigest()
            var copied: Int64 = 0
            var first = true
            while true {
                let chunk: Data?
                do {
                    chunk = try source.next(maximum: 1 << 20)
                } catch HistoryFileFailure.tooLarge {
                    throw Failure(kind: .audioTooLarge)
                } catch {
                    throw Failure(kind: .audioMissing)
                }
                guard let chunk else { break }
                if first {
                    guard Self.startsAnOggPage(chunk) else { throw Failure(kind: .audioNotOgg) }
                    first = false
                }
                copied += Int64(chunk.count)
                guard copied <= candidate.bytes else { throw Failure(kind: .audioSizeMismatch) }
                digest.update(chunk)
                try Self.write(chunk, to: output)
            }
            guard !first else { throw Failure(kind: .audioNotOgg) }
            guard copied == candidate.bytes else { throw Failure(kind: .audioSizeMismatch) }
            guard digest.hex() == candidate.digest else { throw Failure(kind: .audioHashMismatch) }
            guard fsync(output) == 0 else { throw Failure(kind: .audioNotSaved, full: errno == ENOSPC) }
        }
        // Read back what was written before it takes the name.
        guard verify(name: temporary, in: vault, digest: candidate.digest, bytes: candidate.bytes) else {
            throw Failure(kind: .audioNotSaved)
        }
        guard renameat(vault, temporary, vault, target) == 0 else { throw Failure(kind: .audioNotSaved, full: errno == ENOSPC) }
        renamed = true
        return .stored(digest: candidate.digest, bytes: candidate.bytes)
    }

    /// The file for `digest`, when it is a regular file of `bytes` bytes in the folder. Nil otherwise.
    func fileURL(digest: String, bytes: Int64) -> URL? {
        guard HistoryDigest.isHex(digest), let vault = try? openFolder() else { return nil }
        defer { close(vault) }
        var info = stat()
        guard fstatat(vault, digest + ".ogg", &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, Int64(info.st_size) == bytes else { return nil }
        return directory.appending(path: digest + ".ogg")
    }

    /// Whether the file for `digest` still has its size and SHA-256, read again in full.
    func verify(digest: String, bytes: Int64) -> Bool {
        guard HistoryDigest.isHex(digest), let vault = try? openFolder() else { return false }
        defer { close(vault) }
        return verify(name: digest + ".ogg", in: vault, digest: digest, bytes: bytes)
    }

    /// Opens the file for `digest` for playback and checks it through the descriptor that will be read: a regular
    /// file, not a link, with one link, exactly `bytes` long, starting with an Ogg page and with this SHA-256. The
    /// hash is read with `pread`, so the descriptor's own offset is never used. Nil when any check fails; the caller
    /// owns the returned descriptor.
    func openVerified(digest: String, bytes: Int64) -> Int32? {
        guard HistoryDigest.isHex(digest), bytes > 0, bytes <= limits.maximumAudioBytes, let vault = try? openFolder() else {
            return nil
        }
        defer { close(vault) }
        let descriptor = posixOpenAt(vault, digest + ".ogg", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        var keep = false
        defer { if !keep { close(descriptor) } }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              Int64(info.st_size) == bytes else { return nil }
        var hash = HistoryDigest()
        var offset: Int64 = 0
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        while offset < bytes {
            let wanted = Int(min(Int64(buffer.count), bytes - offset))
            let count = buffer.withUnsafeMutableBytes { posixReadAt(descriptor, $0.baseAddress, wanted, offset) }
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            guard count > 0 else { return nil }
            let chunk = Data(buffer[0..<count])
            if offset == 0 && !Self.startsAnOggPage(chunk) { return nil }
            hash.update(chunk)
            offset += Int64(count)
        }
        guard hash.hex() == digest else { return nil }
        keep = true
        return descriptor
    }

    /// Check the recheck file itself. Another window may have put the same digest in the vault.
    func verify(_ candidate: HistoryAudioWindow.Candidate, day: String, from folder: LimitlessExportFolder) -> Bool {
        guard HistoryDigest.isHex(candidate.digest), candidate.bytes > 0, candidate.bytes <= limits.maximumAudioBytes else { return false }
        guard let file = try? folder.openAudio(day: day, fileName: candidate.fileName) else { return false }
        return verify(file, digest: candidate.digest, bytes: candidate.bytes)
    }

    /// Removes files no stored clip refers to, and temporary files left by a stopped copy.
    func prune(keeping digests: Set<String>) {
        guard let vault = try? openFolder(), let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        defer { close(vault) }
        for name in names {
            let isTemporary = name.hasPrefix(".partial-")
            let isAudio = name.hasSuffix(".ogg") && HistoryDigest.isHex(String(name.dropLast(4)))
            guard isTemporary || (isAudio && !digests.contains(String(name.dropLast(4)))) else { continue }
            var info = stat()
            guard fstatat(vault, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
            unlinkat(vault, name, 0)
        }
    }

    // MARK: Helpers

    private func openFolder() throws(Failure) -> Int32 {
        let descriptor = posixOpenAt(AT_FDCWD, directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw Failure(kind: .audioNotSaved) }
        return descriptor
    }

    private func verify(name: String, in vault: Int32, digest expected: String, bytes: Int64) -> Bool {
        guard !name.isEmpty else { return false }
        let descriptor = posixOpenAt(vault, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              Int64(info.st_size) == bytes else {
            close(descriptor)
            return false
        }
        let file = HistoryReadFile(descriptor: descriptor, size: Int64(info.st_size), limit: bytes)
        return verify(file, digest: expected, bytes: bytes)
    }

    private func verify(_ file: HistoryReadFile, digest expected: String, bytes: Int64) -> Bool {
        guard file.size == bytes else { return false }
        var digest = HistoryDigest()
        var read: Int64 = 0
        do {
            while let chunk = try file.next(maximum: 1 << 20) {
                if read == 0 && !Self.startsAnOggPage(chunk) { return false }
                read += Int64(chunk.count)
                guard read <= bytes else { return false }
                digest.update(chunk)
            }
        } catch {
            return false
        }
        return read > 0 && read == bytes && digest.hex() == expected
    }

    /// An Ogg page starts with the capture pattern `OggS` and stream structure version 0.
    static func startsAnOggPage(_ data: Data) -> Bool {
        data.count >= 5 && data.prefix(5).elementsEqual([0x4F, 0x67, 0x67, 0x53, 0x00])
    }

    private static func write(_ data: Data, to descriptor: Int32) throws(Failure) {
        var failure: Failure?
        data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = posixWrite(descriptor, buffer.baseAddress?.advanced(by: offset), buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    failure = Failure(kind: .audioNotSaved, full: errno == ENOSPC)
                    return
                }
                offset += written
            }
        }
        if let failure { throw failure }
    }
}
