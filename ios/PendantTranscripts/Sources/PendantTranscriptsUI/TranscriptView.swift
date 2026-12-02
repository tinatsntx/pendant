import PendantTranscripts
import SwiftUI

public struct TranscriptView: View {
    private let recordingID: String
    private let transcript: Transcript?
    private let embeddedInList: Bool
    private let seek: (TimeInterval) -> Void

    public init(recordingID: String, transcript: Transcript?, embeddedInList: Bool = false,
                seek: @escaping (TimeInterval) -> Void) {
        self.recordingID = recordingID
        self.transcript = transcript
        self.embeddedInList = embeddedInList
        self.seek = seek
    }

    public var body: some View {
        if let transcript, transcript.recordingID == recordingID {
            if transcript.segments.isEmpty {
                ContentUnavailableView("No Speech Detected", systemImage: "waveform")
            } else if embeddedInList {
                rows(transcript)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        rows(transcript)
                    }
                    .padding()
                }
            }
        } else {
            ContentUnavailableView("No Transcript", systemImage: "text.alignleft")
        }
    }

    private func rows(_ transcript: Transcript) -> some View {
        ForEach(transcript.segments.indices, id: \.self) { index in
            let segment = transcript.segments[index]
            Button { seek(segment.startOffset) } label: {
                TranscriptRow(offset: segment.startOffset, text: segment.text)
            }
            .buttonStyle(.plain)
        }
    }
}

struct TranscriptRow: View {
    let offset: TimeInterval
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(Duration.seconds(offset).formatted(.time(pattern: .hourMinuteSecond)))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            Text(text)
                .foregroundStyle(.primary)
                .multilineTextAlignment(.leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}
