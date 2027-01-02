import Foundation
import XCTest
@testable import TelegramCore

final class AvaRoundVideoArchiveTests: XCTestCase {
    private typealias Metadata = TelegramMediaVideoDisplayMetadata

    func testNativeDisplayTimelineSurvivesArchiveCoding() throws {
        let primary = Metadata.Rect(x: 0, y: 0, w: 4800, h: 4800)
        let other = Metadata.Rect(x: 6000, y: 220, w: 2200, h: 2200)
        let value = Metadata(events: [
            .init(pts: 0, isInstant: true, data: .trackMap(primary: primary, secondary: other)),
            .init(pts: 0, isInstant: true, data: .shape(.circle)),
            .init(pts: 50, isInstant: false, data: .layout(swapped: false, pip: true)),
            .init(pts: 60, isInstant: false, data: .pipCorner(left: true, bottom: true)),
            .init(pts: 200, isInstant: false, data: .shape(.heart)),
            .init(pts: 340, isInstant: false, data: .pipMove(x: 3200, y: 1400)),
            .init(pts: 480, isInstant: false, data: .shape(.hexagon)),
            .init(pts: 600, isInstant: false, data: .layout(swapped: true, pip: true)),
            .init(pts: 1200, isInstant: false, data: .shape(.squircle))
        ])
        let layout = try XCTUnwrap(AvaRoundVideoLayout(seconds: 2.0625, metadata: value))
        let encoded = try JSONEncoder().encode(layout)
        let restored = try JSONDecoder().decode(AvaRoundVideoLayout.self, from: encoded)
        XCTAssertEqual(restored.seconds, 2.0625)
        XCTAssertEqual(restored.displayMetadata, value)
    }

    func testAbsentOrOversizedTimelineFallsBackToOrdinaryVideo() {
        let event = Metadata.Event(pts: 0, isInstant: true, data: .shape(.circle))
        let ordinary = Metadata(events: [event])
        XCTAssertNil(AvaRoundVideoLayout(seconds: 1, metadata: Metadata(events: [])))
        XCTAssertNil(AvaRoundVideoLayout(seconds: 1, metadata: Metadata(events: Array(repeating: event, count: 1025))))
        XCTAssertNil(AvaRoundVideoLayout(seconds: .nan, metadata: ordinary))
        XCTAssertNil(AvaRoundVideoLayout(seconds: .infinity, metadata: ordinary))
        XCTAssertNil(AvaRoundVideoLayout(seconds: 0, metadata: ordinary))
        XCTAssertNil(AvaRoundVideoLayout(seconds: 10, timeline: Data()).displayMetadata)
        XCTAssertNil(AvaRoundVideoLayout(seconds: 10, timeline: Data(count: 512 * 1024 + 1)).displayMetadata)
    }
}
