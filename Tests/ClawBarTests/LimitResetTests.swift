import XCTest
@testable import ClawBar

final class LimitResetTests: XCTestCase {
    func testGrantExpiryAndAvailability() throws {
        let data = Data("""
            {"cedar_ember":{"eligible":true,"grants":[
                {"resets_left":1,"starts_at":"2026-11-27T00:00:00+00:00","ends_at":"2026-12-10T22:00:00Z","paused":false},
                {"resets_left":2,"starts_at":"2026-11-27T00:00:00.125Z","ends_at":null,"paused":false},
                {"resets_left":3,"starts_at":"2026-11-27T00:00:00Z","ends_at":null,"paused":true},
                {"resets_left":4,"starts_at":"2026-12-11T00:00:00Z","ends_at":null,"paused":false}
            ]}}
            """.utf8)
        let offers = try LimitResetClient.decode(data)
        let expiry = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-10T22:00:00Z"))
        XCTAssertEqual(offers[0].expiresAt, expiry)
        XCTAssertEqual(offers.filter { $0.isAvailable(at: expiry.addingTimeInterval(-1)) }.map(\.remaining), [1, 2])
        XCTAssertEqual(offers.filter { $0.isAvailable(at: expiry) }.map(\.remaining), [2])
    }

    func testUnavailableInventoryDoesNotBecomeZeroOffers() throws {
        let validEmpty = #"{"cedar_ember":{"eligible":true,"grants":[]}}"#
        XCTAssertTrue(try LimitResetClient.decode(Data(validEmpty.utf8)).isEmpty)
        let invalid = [
            "{}",
            #"{"cedar_ember":{"eligible":false,"ineligible_reason":"surface","grants":[]}}"#,
            #"{"cedar_ember":{"eligible":true,"grants":null}}"#,
            #"{"cedar_ember":{"eligible":true,"grants":[{"resets_left":1,"starts_at":"2026-11-27T00:00:00Z","paused":false}]}}"#,
        ]
        for response in invalid {
            XCTAssertThrowsError(try LimitResetClient.decode(Data(response.utf8)))
        }
    }
}
