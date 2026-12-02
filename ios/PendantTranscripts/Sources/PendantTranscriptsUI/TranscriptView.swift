import PendantTranscripts
import SwiftUI

public struct TranscriptView: View {
    private let recordingID: String
    private let transcript: Transcript?
    private let seek: (TimeInterval) -> Void

    public init(recordingID: String, transcript: Transcript?, seek: @escaping (TimeInterval) -> Void) {
        self.recordingID = recordingID
        self.transcript = transcript
        self.seek = seek
    }

    public var body: some View {
        if let transcript, transcript.recordingID == recordingID {
            if transcript.segments.isEmpty {
                ContentUnavailableView("No Speech Detected", systemImage: "waveform")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(transcript.segments.indices, id: \.self) { index in
                            let segment = transcript.segments[index]
                            Button { seek(segment.startOffset) } label: {
                                TranscriptRow(offset: segment.startOffset, text: segment.text)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding()
                }
            }
        } else {
            ContentUnavailableView("No Transcript", systemImage: "text.alignleft")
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
