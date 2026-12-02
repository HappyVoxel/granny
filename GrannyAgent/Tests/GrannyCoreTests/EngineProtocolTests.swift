import XCTest
@testable import GrannyCore

/// The contract is data, not Swift: these cases are also the target the Pi
/// Durable engine develops against, so they live outside the test bundle at
/// `tests/engine/contract.jsonl`.
final class EngineProtocolTests: XCTestCase {
    private static let contractLines: [String] = {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // GrannyCoreTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // GrannyAgent
            .deletingLastPathComponent()  // repo root
        let file = root.appendingPathComponent("tests/engine/contract.jsonl")
        let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    }()

    func testContractFileIsPresent() {
        XCTAssertGreaterThanOrEqual(Self.contractLines.count, 12, "tests/engine/contract.jsonl")
    }

    func testEveryContractLineSurvivesARoundTrip() throws {
        var requests = 0
        var replies = 0
        var pushes = 0
        for (index, line) in Self.contractLines.enumerated() {
            let envelope = try EngineLine.decode(line)
            let reencoded = try EngineLine.encode(envelope)
            let again = try EngineLine.decode(reencoded)
            XCTAssertEqual(envelope, again, "line \(index + 1) does not survive encoding")
            if envelope.isRequest {
                requests += 1
            } else if envelope.isReply {
                replies += 1
            } else {
                pushes += 1
            }
        }
        XCTAssertGreaterThan(requests, 0)
        XCTAssertGreaterThan(replies, 0)
        XCTAssertGreaterThan(pushes, 0)
    }

    func testHandshakeAcceptsAKernelHello() throws {
        let envelope = try EngineLine.decode(Self.contractLines[1])
        let hello = try EngineHandshake.accept(envelope, expecting: .kernel).get()
        XCTAssertEqual(hello.impl, "granny/\(EngineKernel.defaultVersion)")
        XCTAssertEqual(hello.limits?.nudgesRemaining, 3)
        XCTAssertEqual(hello.limits?.quietStart, 22)
    }

    func testHandshakeRefusesANewerProtocol() throws {
        let hello = EngineHello(role: .kernel, impl: "granny/1.0.0", capabilities: [])
        let envelope = EngineEnvelope(
            v: 2, id: "x", method: "hello", params: try EngineJSON.encoded(hello))
        let failure = EngineHandshake.accept(envelope, expecting: .kernel)
        XCTAssertEqual(failure, .failure(.unsupportedVersion(local: 1, remote: 2)))
    }

    func testHandshakeRefusesTheWrongRole() throws {
        let hello = EngineHello(role: .engine, impl: "granny-engine/0.1.0", capabilities: [])
        let envelope = EngineEnvelope.request(
            id: "x", method: "hello", params: try EngineJSON.encoded(hello))
        XCTAssertEqual(
            EngineHandshake.accept(envelope, expecting: .kernel),
            .failure(.wrongRole(.engine)))
    }

    func testAnInventedMethodHasNoCapability() throws {
        let invented = try EngineLine.decode(
            #"{"v":1,"id":"e-9","method":"state.task.giveup","params":{}}"#)
        XCTAssertNil(invented.capability)
        XCTAssertEqual(invented.method, "state.task.giveup")
    }

    func testAllContractCapabilitiesAreAvailable() {
        XCTAssertEqual(
            EngineProtocol.available,
            [
                .stateRead, .deviceContext, .stateTaskAdd, .stateTaskTick,
                .slotMove, .roundStart, .notifySpeak, .traceEmit, .modelStream,
            ])
    }

    func testDuplicateCarriesTheFirstResultSoAResumedRunCanContinue() throws {
        let duplicate = try EngineLine.decode(Self.contractLines[7])
        XCTAssertEqual(duplicate.error?.code, .duplicate)
        XCTAssertEqual(duplicate.error?.result, .object(["taskID": .string("t-9")]))
    }

    func testNumbersStayIntegers() throws {
        let text = try EngineLine.encode(
            .push(event: "model.done", params: .object(["usage": .object(["in": .number(42)])])))
        XCTAssertTrue(text.contains(#""in":42"#), text)
    }

    func testKernelDomainEventIsRecognisedWhileStreamEventIsNot() throws {
        let pushed = try EngineLine.decode(Self.contractLines[15])
        XCTAssertEqual(pushed.domainEvent, .slotEntered)
        let streamDelta = try EngineLine.decode(Self.contractLines[11])
        XCTAssertNil(streamDelta.domainEvent)
    }

    func testBlankLinesAreRejectedRatherThanDecodedIntoNull() {
        XCTAssertThrowsError(try EngineLine.decode("   \n"))
    }

    func testCalendarEventClockRangeAndOptionalCalendarName() throws {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!

        let timed = EngineDeviceContext.CalendarEvent(
            title: "Standup",
            startAt: "2026-11-10T09:00:00Z",
            endAt: "2026-11-10T09:30:00Z",
            allDay: false,
            calendar: "Work")
        XCTAssertEqual(timed.clockRange(in: utc), "09:00–09:30")

        let allDay = EngineDeviceContext.CalendarEvent(
            title: "Offsite",
            startAt: "2026-11-10T00:00:00Z",
            endAt: "2026-11-11T00:00:00Z",
            allDay: true)
        XCTAssertNil(allDay.clockRange(in: utc))

        let legacyJSON = Data("""
        {"title":"Sync","startAt":"2026-11-10T14:00:00Z","endAt":"2026-11-10T15:00:00Z","allDay":false}
        """.utf8)
        let decoded = try JSONDecoder().decode(EngineDeviceContext.CalendarEvent.self, from: legacyJSON)
        XCTAssertEqual(decoded.title, "Sync")
        XCTAssertNil(decoded.id)
        XCTAssertNil(decoded.calendar)
        XCTAssertEqual(decoded.stableID, "2026-11-10T14:00:00Z|2026-11-10T15:00:00Z|Sync|")

        let fractional = EngineDeviceContext.CalendarEvent(
            title: "Demo",
            startAt: "2026-11-10T09:30:00.000Z",
            endAt: "2026-11-10T10:15:00.500Z")
        XCTAssertEqual(fractional.clockRange(in: utc), "09:30–10:15")

        let identified = EngineDeviceContext.CalendarEvent(
            id: "ek-evt-1", title: "Bob's Birthday",
            startAt: "2026-11-10T00:00:00Z", endAt: "2026-11-11T00:00:00Z",
            allDay: true, calendar: "Birthdays")
        XCTAssertEqual(identified.stableID, "ek-evt-1|2026-11-10T00:00:00Z|2026-11-11T00:00:00Z")
    }

    func testCalendarEventFilterDropsCanceledDeclinedAndIgnoredCalendars() {
        let ignored: Set<String> = ["cal-holidays", "Birthdays"]
        XCTAssertTrue(EngineDeviceContext.CalendarEvent.shouldInclude(
            canceled: false, selfDeclined: false,
            calendarID: "cal-work", calendarTitle: "Work", ignoredCalendars: ignored))
        XCTAssertFalse(EngineDeviceContext.CalendarEvent.shouldInclude(
            canceled: true, selfDeclined: false,
            calendarID: "cal-work", calendarTitle: "Work", ignoredCalendars: ignored))
        XCTAssertFalse(EngineDeviceContext.CalendarEvent.shouldInclude(
            canceled: false, selfDeclined: true,
            calendarID: "cal-work", calendarTitle: "Work", ignoredCalendars: ignored))
        XCTAssertFalse(EngineDeviceContext.CalendarEvent.shouldInclude(
            canceled: false, selfDeclined: false,
            calendarID: "cal-holidays", calendarTitle: "Holidays", ignoredCalendars: ignored))
        XCTAssertFalse(EngineDeviceContext.CalendarEvent.shouldInclude(
            canceled: false, selfDeclined: false,
            calendarID: "cal-other", calendarTitle: "Birthdays", ignoredCalendars: ignored))
    }
}
