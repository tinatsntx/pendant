import Foundation
import XCTest

final class SourceSafetyTests: XCTestCase {
    func testPackageSourcesAreOffline() throws {
        let sources = try XCTUnwrap(FileManager.default.enumerator(
            at: packageRoot.appending(path: "Sources"), includingPropertiesForKeys: nil
        ))
        var swiftFiles = [packageRoot.appending(path: "Package.swift")]
        for case let file as URL in sources where file.pathExtension == "swift" { swiftFiles.append(file) }
        XCTAssertGreaterThan(swiftFiles.count, 1)
        let forbidden = try NSRegularExpression(
            pattern: #"\b(?:URLSession\w*|URLRequest|URLProtocol|Network|FoundationNetworking)\b|https?://"#,
            options: [.caseInsensitive]
        )
        for file in swiftFiles {
            let code = try String(contentsOf: file, encoding: .utf8)
            XCTAssertNil(forbidden.firstMatch(in: code, range: NSRange(code.startIndex..., in: code)), file.path)
        }
    }
}
