import AppKit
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

    private func response(_ status: Int = 200, edits: [String: String] = [:], missing: [String] = []) -> HTTPURLResponse {
        var headers = [
            "anthropic-ratelimit-unified-5h-utilization": "0.29",
            "anthropic-ratelimit-unified-5h-reset": String(now.addingTimeInterval(3600).timeIntervalSince1970),
            "anthropic-ratelimit-unified-7d-utilization": "0.47",
            "anthropic-ratelimit-unified-7d-reset": String(now.addingTimeInterval(86400).timeIntervalSince1970)
        ]
        headers.merge(edits) { _, new in new }
        for key in missing { headers.removeValue(forKey: key) }
        return HTTPURLResponse(url: URL(string: "https://api.anthropic.com/v1/messages")!,
                               statusCode: status, httpVersion: nil, headerFields: headers)!
    }

    func testValidReadingAndRounding() throws {
        let snapshot = try AnthropicUsageClient.decode(response(), now: now)
        XCTAssertEqual(snapshot.session?.percent, 29)
        XCTAssertEqual(snapshot.weekly?.percent, 47)
        XCTAssertNil(snapshot.overage)
    }

    @MainActor func testMenuBarKeepsWindowSymbolsAndShowsOneDevelopmentBadge() throws {
        let snapshot = try AnthropicUsageClient.decode(response(edits: [
            "anthropic-ratelimit-unified-5h-utilization": "0.82",
            "anthropic-ratelimit-unified-7d-utilization": "0.96"
        ]), now: now)
        let badge = try XCTUnwrap(SymbolCache.image("wrench.fill", health: .normal))
        let clock = try XCTUnwrap(SymbolCache.image("clock", health: .warning))
        let calendar = try XCTUnwrap(SymbolCache.image("calendar", health: .critical))

        func check(_ reading: Snapshot, mode: BarMode, readings expected: [String], icons: [NSImage],
                   file: StaticString = #filePath, line: UInt = #line) {
            let segments = barSegments(reading, mode: mode, format: .percent, now: now)
            XCTAssertEqual(segments.map(\.text), expected, file: file, line: line)
            for channel in [BuildChannel.development, .release] {
                let title = attributedBar(segments, suffix: "", channel: channel)
                var images: [ObjectIdentifier] = []
                title.enumerateAttribute(.attachment, in: NSRange(location: 0, length: title.length)) { value, _, _ in
                    if let image = (value as? NSTextAttachment)?.image {
                        images.append(ObjectIdentifier(image))
                    }
                }
                let expectedImages = (channel == .development ? [badge] : []) + icons
                XCTAssertEqual(images, expectedImages.map(ObjectIdentifier.init), file: file, line: line)
            }
        }

        check(snapshot, mode: .session, readings: ["82%"], icons: [clock])
        check(snapshot, mode: .weekly, readings: ["96%"], icons: [calendar])
        check(snapshot, mode: .both, readings: ["82%", "96%"], icons: [clock, calendar])
        var weeklyOnly = snapshot
        weeklyOnly.session = nil
        check(weeklyOnly, mode: .session, readings: ["96%"], icons: [calendar])
        check(weeklyOnly, mode: .both, readings: ["96%"], icons: [calendar])
    }

    func testPartialReadingsAndMalformedHeaders() throws {
        let noSession = ["anthropic-ratelimit-unified-5h-utilization", "anthropic-ratelimit-unified-5h-reset"]
        let weeklyOnly = try AnthropicUsageClient.decode(response(missing: noSession), now: now)
        XCTAssertNil(weeklyOnly.session)
        XCTAssertEqual(weeklyOnly.weekly?.percent, 47)
        for mode in BarMode.allCases {
            let segments = barSegments(weeklyOnly, mode: mode, format: .percent, now: now)
            XCTAssertEqual(segments.map(\.text), ["47%"])
        }
        XCTAssertThrowsError(try AnthropicUsageClient.decode(response(
            missing: noSession + ["anthropic-ratelimit-unified-7d-utilization"]), now: now))
        for value in ["nan", "inf", "-0.5", "1e300", "1.1", "unknown"] {
            let partial = try AnthropicUsageClient.decode(response(edits: ["anthropic-ratelimit-unified-5h-utilization": value]), now: now)
            XCTAssertNil(partial.session, value)
            XCTAssertNotNil(partial.weekly)
        }
        for value in ["nan", "inf", "0", "-1", "1e300", String(now.timeIntervalSince1970)] {
            let partial = try AnthropicUsageClient.decode(response(edits: ["anthropic-ratelimit-unified-7d-reset": value]), now: now)
            XCTAssertNil(partial.weekly, value)
            XCTAssertNotNil(partial.session)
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
            _ = try AnthropicUsageClient.decode(response(429, missing: ["anthropic-ratelimit-unified-5h-reset",
                                                                       "anthropic-ratelimit-unified-7d-reset"]), now: now)
            XCTFail("Expected rate limit")
        } catch let error as FetchError {
            XCTAssertEqual(error.kind, .limited)
            XCTAssertNil(error.snapshot)
        } catch { XCTFail("Unexpected error") }
    }

    @MainActor func testPollKeepsEarlierDeadlineUnlessServerBackoffChanges() {
        let scheduler = PollScheduler {}
        defer { scheduler.suspend() }
        let start = DispatchTime.now()
        var idle = 0.0
        scheduler.idleFor = { idle }
        scheduler.reschedule(now: start, wallTime: now)
        XCTAssertEqual(scheduler.scheduledDeadline, start + .seconds(60))
        idle = 10 * 60
        scheduler.reschedule(now: start + .seconds(10), wallTime: now.addingTimeInterval(10))
        XCTAssertEqual(scheduler.scheduledDeadline, start + .seconds(60))
        scheduler.retryAt = { self.now.addingTimeInterval(600) }
        scheduler.reschedule(now: start + .seconds(10), wallTime: now.addingTimeInterval(10))
        XCTAssertEqual(scheduler.scheduledDeadline, start + .seconds(600))
        scheduler.canPoll = { false }
        scheduler.reschedule(now: start, wallTime: now)
        XCTAssertNil(scheduler.scheduledDeadline)
    }

    @MainActor func testWeeklyRolloverAndForecastAlert() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = ProjectionHistory(directory: directory)
        let nextReset = now.addingTimeInterval(7 * 86400)

        @discardableResult func record(_ hours: Double, _ used: Double, reset: Date) -> Snapshot {
            let window = UsageWindow(utilization: used, resetsAt: reset, status: "allowed")
            let snapshot = Snapshot(session: nil, weekly: window, overage: nil, representative: "",
                                    fallbackPercentage: nil, fetchedAt: now.addingTimeInterval(hours * 3600))
            history.record(snapshot)
            return snapshot
        }
        func forecast(_ reading: Snapshot) -> Projection? {
            reading.weekly.flatMap { history.projection(for: $0, now: reading.fetchedAt) }
        }
        record(-30, 0.23, reset: now)
        record(-18, 0.33, reset: now)
        record(-6, 0.43, reset: now)
        let rollover = record(1, 0.03, reset: nextReset)
        let early = try XCTUnwrap(forecast(rollover))
        XCTAssertTrue(early.usesPriorWeek)
        XCTAssertEqual(early.projectedPercent, 142) // Starts at the new week's 3%.
        XCTAssertTrue(try XCTUnwrap(early.range).contains(early.projectedPercent))
        XCTAssertFalse(Notifier.shouldNotifyForecast(early, window: rollover.weekly,
                                                     observedAt: rollover.fetchedAt, lastAlert: nil))

        let matureReading = record(25, 0.25, reset: nextReset)
        let mature = try XCTUnwrap(forecast(matureReading))
        XCTAssertFalse(mature.usesPriorWeek)
        XCTAssertTrue(Notifier.shouldNotifyForecast(mature, window: matureReading.weekly,
                                                    observedAt: matureReading.fetchedAt, lastAlert: nil))
        XCTAssertFalse(Notifier.shouldNotifyForecast(mature, window: matureReading.weekly,
                                                     observedAt: matureReading.fetchedAt, lastAlert: nextReset))
        let replenished = record(26, 0.01, reset: nextReset)
        XCTAssertNil(forecast(replenished))

        history.clear()
        record(-60, 0.10, reset: now)
        record(-36, 0.50, reset: now)
        XCTAssertNil(forecast(record(1, 0.01, reset: nextReset)))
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
