import Foundation
import Testing
@testable import PendantModels
@testable import PendantModelsTransport

// Phase 6a-1: a request carrying imported Limitless history never reaches a provider, with cloud and
// background switches on and nothing marked Private. Nothing reaches the stub and no budget is reserved.

@Suite struct ImportedHistoryTransportTests {
    private let imported = ImportedHistorySource.prefix + String(repeating: "c4", count: 32)

    @Test func importedOrMixedSourcesNeverLeave() async throws {
        for sources in [TextSources.recordings([imported]), .recordings(["dev:1:e1:10:0", imported]),
                        .recordings([imported.uppercased()])] {
            for background in [false, true] {
                let host = uniqueHost()
                let rig = Rig(host: host, replies: [.sse(try fixture("anthropic-text.sse"))],
                              policies: [.ask: FeaturePolicy(allowHomeNetwork: true, allowCloud: true, allowOffDeviceInBackground: true)],
                              marks: FixedPrivacyMarks(privateIDs: []))
                try rig.credentials.save(try #require(APIKey(syntheticKey)), provider: "anthropic", origin: try origin(host),
                                         accessibility: .afterFirstUnlockThisDeviceOnly)
                let (_, error) = await drain(rig.provider(try anthropicSpec(host: host)).send(askRequest(sources: sources, background: background)))
                #expect(error as? ModelError == .blocked(.privateMaterial))
                #expect(rig.server.requests.isEmpty)
                #expect(await rig.ledger.openReservationCount == 0)
            }
        }
    }

    /// The control: the same rig sends a cloud-allowed recording, so the refusal above is the source type's.
    @Test func theSameRigSendsAnOrdinaryRecording() async throws {
        let host = uniqueHost()
        let rig = Rig(host: host, replies: [.sse(try fixture("anthropic-text.sse"))],
                      policies: [.ask: FeaturePolicy(allowCloud: true)], marks: FixedPrivacyMarks(privateIDs: []))
        try rig.credentials.save(try #require(APIKey(syntheticKey)), provider: "anthropic", origin: try origin(host),
                                 accessibility: .whenUnlockedThisDeviceOnly)
        let (_, error) = await drain(rig.provider(try anthropicSpec(host: host)).send(askRequest(sources: .recordings(["dev:1:e1:10:0"]))))
        #expect(error == nil)
        #expect(rig.server.requests.count == 1)
    }
}
