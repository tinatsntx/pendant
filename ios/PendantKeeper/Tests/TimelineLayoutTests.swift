#if canImport(UIKit) && !SWIFT_PACKAGE
import SwiftUI
import UIKit
import XCTest
@testable import PendantKeeper

/// Exercise the actual Today controls at the usable width inside an inset
/// grouped list. The old flexible row laid out one letter per line and was
/// hundreds of points taller than even the vertical fallback.
final class TimelineLayoutTests: XCTestCase {
    @MainActor
    func testShortcutsFitSmallPhonesAndAccessibilityText() throws {
        for (width, size, limit) in [(CGFloat(244), DynamicTypeSize.large, CGFloat(255)),
                                     (CGFloat(296), .large, 240),
                                     (CGFloat(352), .large, 228),
                                     (CGFloat(272), .accessibility3, 900)] {
            let content = TodayAskEntry(privacyRevision: 0, openStarred: {}, openHistory: {}, openRecaps: {})
                .environment(KeeperAskService())
                .environment(KeeperNavigation())
                .environment(\.dynamicTypeSize, size)
                .environment(\.locale, Locale(identifier: "en_US"))
                .frame(width: width, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .background(Color(uiColor: .systemBackground))
            let renderer = ImageRenderer(content: content)
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.uiImage)
            XCTAssertEqual(image.size.width, width, accuracy: 1)
            XCTAssertGreaterThan(image.size.height, 60)
            XCTAssertLessThan(image.size.height, limit, "Shortcuts compressed or wrapping vertically at \(width)pt")
            let shot = XCTAttachment(image: image)
            shot.name = "Today shortcuts \(Int(width))pt \(size)"
            shot.lifetime = .keepAlways
            add(shot)
        }
    }
}
#endif
