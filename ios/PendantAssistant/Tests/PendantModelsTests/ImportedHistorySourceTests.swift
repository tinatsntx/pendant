import Foundation
import Testing
@testable import PendantModels

// Phase 6a-1: imported Limitless history is a source type of its own. It may be used on this iPhone and
// never leaves it: the shared source check, the outbound gate and the hand-off refuse it, alone or mixed with
// recordings, even when every recording is cloud-allowed and the feature's cloud and background switches are on.
// Synthetic IDs only.

private let imported = ImportedHistorySource.prefix + String(repeating: "ab", count: 32)
private let importedToo = ImportedHistorySource.prefix + String(repeating: "0f", count: 32)
private let recording = "dev:1:e1:10:0"
private let otherRecording = "dev:1:e1:20:0"

/// Marks that call nothing Private, not even an ID Keeper could never mark: the most permissive marks possible.
private struct NothingPrivate: PrivacyMarks {
    func privateRecordings(among ids: Set<String>) async -> Set<String> { [] }
}

@Suite struct ImportedHistorySourceTests {
    @Test func theNamespaceIsDistinctFromRecordings() {
        #expect(ImportedHistorySource.id(digest: String(repeating: "ab", count: 32)) == imported)
        #expect(ImportedHistorySource.id(digest: "AB") == nil)
        #expect(ImportedHistorySource.id(digest: String(repeating: "AB", count: 32)) == nil)
        #expect(ImportedHistorySource.isWellFormed(imported))
        #expect(!PrivateMarkSet.isRecordingID(imported))
        #expect(!ImportedHistorySource.claimsNamespace(recording))
        #expect(!ImportedHistorySource.isWellFormed(recording))
        for variant in [imported.uppercased(), " " + imported, "\n" + imported, "limitless-history:abc", "Limitless-History",
                        ImportedHistorySource.prefix + "short", ImportedHistorySource.prefix] {
            #expect(ImportedHistorySource.claimsNamespace(variant), "\(variant)")
            #expect(!ImportedHistorySource.isWellFormed(variant), "\(variant)")
        }
        #expect(ImportedHistorySource.label == "Limitless history")
    }

    @Test func requestsThatMustStayOnTheIPhone() {
        #expect(ImportedHistorySource.mustStayOnDevice(.recordings([imported])))
        #expect(ImportedHistorySource.mustStayOnDevice(.recordings([recording, imported])))
        #expect(ImportedHistorySource.mustStayOnDevice(.recordings([recording, imported.uppercased()])))
        #expect(!ImportedHistorySource.mustStayOnDevice(.recordings([recording])))
        #expect(!ImportedHistorySource.mustStayOnDevice(.ownerTextOnly))
    }

    /// Off the phone: every item with an imported source is left out, mixed ones included, whatever the marks.
    @Test func offPhoneLeavesImportedAndMixedItemsOut() async {
        let items = [SourcedItem(sources: [imported], value: "imported"),
                     SourcedItem(sources: [recording, imported], value: "mixed"),
                     SourcedItem(sources: [recording, importedToo.uppercased()], value: "mixed variant"),
                     SourcedItem(sources: [recording], value: "recording"),
                     SourcedItem(sources: [], value: "unknown")]
        for marks in [NothingPrivate() as any PrivacyMarks, FixedPrivacyMarks(privateIDs: [])] {
            let result = await SourceCheck.filter(items, marks: marks, destination: .offPhone)
            #expect(result.allowed.map(\.value) == ["recording"])
            #expect(result.leftOut == 4)
            #expect(result.importedSources.isEmpty)
            #expect(result.privateRecordings.contains(imported))
            #expect(!result.allowedSources.contains(where: ImportedHistorySource.claimsNamespace))
        }
    }

    /// On the phone: imported sources are allowed without the marks; recordings are judged as before.
    @Test func onDeviceAllowsImportedHistoryAndStillJudgesRecordings() async {
        let items = [SourcedItem(sources: [imported], value: "imported"),
                     SourcedItem(sources: [recording, imported], value: "mixed public"),
                     SourcedItem(sources: [otherRecording, importedToo], value: "mixed private"),
                     SourcedItem(sources: ["not a recording id", imported], value: "mixed unknown"),
                     SourcedItem(sources: [imported.uppercased()], value: "malformed"),
                     SourcedItem(sources: [recording], value: "recording"),
                     SourcedItem(sources: [], value: "unknown")]
        let result = await SourceCheck.filter(items, marks: FixedPrivacyMarks(privateIDs: [otherRecording]), destination: .onDevice)
        #expect(result.allowed.map(\.value) == ["imported", "mixed public", "recording"])
        #expect(result.leftOut == 4)
        #expect(result.importedSources == [imported])
        #expect(result.privateRecordings.contains(otherRecording))
        #expect(result.privateRecordings.contains(imported.uppercased()))
    }

    /// The check without a destination, which every earlier caller uses, still counts imported history as
    /// Private: nothing written before phase 6a can use or send it.
    @Test func theExistingCheckStillCountsImportedHistoryAsPrivate() async {
        let items = [SourcedItem(sources: [imported], value: 1), SourcedItem(sources: [recording], value: 2)]
        let result = await SourceCheck.filter(items, marks: NothingPrivate())
        #expect(result.allowed.map(\.value) == [2])
        #expect(result.privateRecordings == [imported])
    }

    /// The gate refuses imported and mixed sources with every switch on and nothing marked Private, in the
    /// foreground and the background, to the cloud and to the home network.
    @Test func theGateRefusesImportedHistoryWithEverythingAllowed() async throws {
        let features: [Feature] = [.ask, .suggestions, .translate, .reminders, Feature("future-feature")]
        let policies: [Feature: FeaturePolicy] = Dictionary(uniqueKeysWithValues: features.map {
            ($0, FeaturePolicy(allowHomeNetwork: true, allowCloud: true, allowOffDeviceInBackground: true))
        })
        let gate = OutboundGate(policies: { policies }, marks: NothingPrivate())
        let models = try catalog()
        for providerID in ["cloud", "mac"] {
            let spec = try #require(models.provider(providerID))
            let url = try #require(spec.baseURL)
            for feature in features {
                for background in [false, true] {
                    for sources in [TextSources.recordings([imported]), .recordings([recording, imported]),
                                    .recordings([recording, imported.uppercased()]), .recordings([" " + importedToo])] {
                        let verdicts = await gate.verdicts(provider: spec, url: url,
                                                           purpose: .feature(feature, background: background, sources: sources))
                        #expect(verdicts.foreground == .privateMaterial, "\(providerID) \(feature) \(sources)")
                        #expect(verdicts.background == .privateMaterial, "\(providerID) \(feature) \(sources)")
                        #expect(await gate.check(provider: spec, url: url,
                                                 purpose: .feature(feature, background: background, sources: sources)) == .privateMaterial)
                    }
                    // The control: a plain cloud-allowed recording goes.
                    let control = await gate.verdicts(provider: spec, url: url,
                                                      purpose: .feature(feature, background: background, sources: .recordings([recording])))
                    #expect(control.foreground == nil)
                }
            }
        }
    }
}
