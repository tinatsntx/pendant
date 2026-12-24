import Foundation
import Observation

/// Owns the recording list and its scan for the lifetime of the host's open archive.
@MainActor
@Observable
public final class RecordingLibraryLoad {
    private var loadedLibrary: (index: RecordingIndex, snapshot: RecordingIndex.Snapshot)?
    private var activeProgress: RecordingIndex.IndexProgress?
    private var loadFailure: String?

    package var library: (index: RecordingIndex, snapshot: RecordingIndex.Snapshot)? { loadedLibrary }
    package var progress: RecordingIndex.IndexProgress? { activeProgress }
    package var failure: String? { loadFailure }
    public var isLoading: Bool { activeProgress != nil }

    @ObservationIgnored private var loadedID: Int?
    @ObservationIgnored private var loadingID: Int?
    @ObservationIgnored private var attempt = UUID()
    @ObservationIgnored private var task: Task<Void, Never>?

    public init() {}

    /// Call when the archive changes. Keep the previous list visible while the new list is built.
    public func invalidate() {
        attempt = UUID()
        task?.cancel()
        task = nil
        loadingID = nil
        loadedID = nil
        activeProgress = nil
        loadFailure = nil
    }

    package func refresh(id: Int, force: Bool = false, makeIndex: @escaping @Sendable () throws -> RecordingIndex,
                         onRefresh: @escaping @MainActor (RecordingIndex.Snapshot) -> Void) async {
        guard !Task.isCancelled else { return }
        if loadingID == id, let task {
            await task.value
            return
        }
        guard force || loadedID != id else { return }
        invalidate()
        let activeAttempt = attempt
        loadingID = id
        activeProgress = .readingLedger(entries: 0)

        // The archive owns this task. Returning views can wait for the same scan.
        let task = Task {
            let (updates, reporter) = AsyncStream<RecordingIndex.IndexProgress>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let updateProgress = Task {
                for await update in updates {
                    // An update taken just before the scan ended can arrive after it. It must not start the spinner again.
                    guard attempt == activeAttempt, loadingID == id else { return }
                    activeProgress = update
                }
            }
            defer {
                reporter.finish()
                updateProgress.cancel()
                if attempt == activeAttempt {
                    activeProgress = nil
                    self.task = nil
                    loadingID = nil
                }
            }
            do {
                let result = try await performAudioWork {
                    let index = try makeIndex()
                    let snapshot = try index.refresh(reporting: { reporter.yield($0) })
                    return (index, snapshot)
                }
                guard attempt == activeAttempt else { return }
                loadedLibrary = result
                loadedID = id
                onRefresh(result.1)
            } catch is CancellationError {
                return
            } catch {
                if attempt == activeAttempt { loadFailure = error.localizedDescription }
            }
        }
        self.task = task
        await task.value
    }
}

package func performAudioWork<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    let task = Task.detached(priority: .userInitiated, operation: work)
    return try await withTaskCancellationHandler {
        let result = try await task.value
        try Task.checkCancellation()
        return result
    } onCancel: {
        task.cancel()
    }
}
