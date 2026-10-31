import XCTest
@testable import ClawBar

final class UsageReliabilityTests: XCTestCase {
    func testBuildChannelsFailClosed() {
        XCTAssertEqual(BuildChannel(plistValue: nil), .development)
        XCTAssertEqual(BuildChannel(plistValue: "unknown"), .development)
        XCTAssertEqual(BuildChannel(plistValue: "development"), .development)
        XCTAssertEqual(BuildChannel(plistValue: "release"), .release)
    }
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func response(_ status: Int = 200, edits: [String: String] = [:], missing: String? = nil) -> HTTPURLResponse {
        var headers = [
            "anthropic-ratelimit-unified-5h-utilization": "0.29",
            "anthropic-ratelimit-unified-5h-reset": String(now.addingTimeInterval(3600).timeIntervalSince1970),
            "anthropic-ratelimit-unified-7d-utilization": "0.47",
            "anthropic-ratelimit-unified-7d-reset": String(now.addingTimeInterval(86400).timeIntervalSince1970)
        ]
        headers.merge(edits) { _, new in new }
        if let missing { headers.removeValue(forKey: missing) }
        return HTTPURLResponse(url: URL(string: "https://api.anthropic.com/v1/messages")!,
                               statusCode: status, httpVersion: nil, headerFields: headers)!
    }

    func testValidReadingAndRounding() throws {
        let snapshot = try AnthropicUsageClient.decode(response(), now: now)
        XCTAssertEqual(snapshot.session?.percent, 29)
        XCTAssertEqual(snapshot.weekly?.percent, 47)
        XCTAssertNil(snapshot.overage)
    }

    func testMissingAndMalformedHeadersFail() {
        XCTAssertThrowsError(try AnthropicUsageClient.decode(response(missing: "anthropic-ratelimit-unified-7d-utilization"), now: now))
        for value in ["nan", "inf", "-0.5", "1e300", "1.1", "unknown"] {
            XCTAssertThrowsError(try AnthropicUsageClient.decode(response(edits: ["anthropic-ratelimit-unified-5h-utilization": value]), now: now), value)
        }
        for value in ["nan", "inf", "0", "-1", "1e300", String(now.timeIntervalSince1970)] {
            XCTAssertThrowsError(try AnthropicUsageClient.decode(response(edits: ["anthropic-ratelimit-unified-7d-reset": value]), now: now), value)
        }
    }

    func testLimitedResponseRetainsOnlyValidatedReadings() {
        do {
            _ = try AnthropicUsageClient.decode(response(429, edits: ["Retry-After": "600"]), now: now)
            XCTFail("Expected rate limit")
        } catch let error as FetchError {
            XCTAssertEqual(error.kind, .limited)
            XCTAssertEqual(error.snapshot?.weekly?.percent, 47)
            XCTAssertEqual(error.retryAt, now.addingTimeInterval(600))
        } catch { XCTFail("Unexpected error") }
        do {
            _ = try AnthropicUsageClient.decode(response(429, missing: "anthropic-ratelimit-unified-5h-reset"), now: now)
            XCTFail("Expected rate limit")
        } catch let error as FetchError {
            XCTAssertEqual(error.kind, .limited)
            XCTAssertNil(error.snapshot)
        } catch { XCTFail("Unexpected error") }
    }

    func testRetryDateFormatsAndAuthFailure() {
        let date = AnthropicUsageClient.retryDate("Wed, 15 Jan 2031 12:00:00 GMT", now: now)
        XCTAssertNotNil(date)
        XCTAssertNil(AnthropicUsageClient.retryDate("nan", now: now))
        XCTAssertNil(AnthropicUsageClient.retryDate("-5", now: now))
        for code in [401, 403] {
            XCTAssertThrowsError(try AnthropicUsageClient.decode(response(code), now: now)) { error in
                XCTAssertEqual((error as? FetchError)?.kind, .auth)
            }
        }
    }

    @MainActor func testProjectionDoesNotDriftAndExpires() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = ProjectionHistory(directory: directory)
        let reset = now.addingTimeInterval(7 * 86400)
        func reading(_ time: Date, _ usage: Double) -> Snapshot {
            Snapshot(session: nil, weekly: UsageWindow(utilization: usage, resetsAt: reset, status: "allowed"),
                     overage: nil, representative: "", fallbackPercentage: nil, fetchedAt: time)
        }
        history.record(reading(now, 0))
        let observedAt = now.addingTimeInterval(86400)
        let latest = reading(observedAt, 0.4)
        history.record(latest)
        let weekly = try XCTUnwrap(latest.weekly)
        XCTAssertEqual(history.projection(for: weekly, now: observedAt)?.projectedPercent, 280)
        XCTAssertEqual(history.projection(for: weekly, now: observedAt.addingTimeInterval(120))?.projectedPercent, 280)
        XCTAssertNil(history.projection(for: weekly, now: observedAt.addingTimeInterval(301)))
        XCTAssertNil(history.projection(for: weekly, now: reset))
        // Unchanged readings still update freshness, even when no disk write is needed.
        history.record(reading(observedAt.addingTimeInterval(240), 0.4))
        XCTAssertNotNil(history.projection(for: weekly, now: observedAt.addingTimeInterval(400)))
        history.clear()
        XCTAssertNil(history.projection(for: weekly, now: observedAt.addingTimeInterval(400)))
    }
}
