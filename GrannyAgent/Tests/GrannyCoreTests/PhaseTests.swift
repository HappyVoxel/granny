import XCTest
@testable import GrannyCore

final class PhaseTests: XCTestCase {
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Ho_Chi_Minh")!
        return c
    }

    private func date(hour: Int, minute: Int = 0) -> Date {
        var comps = calendar.dateComponents([.year, .month, .day], from: Date())
        comps.hour = hour
        comps.minute = minute
        return calendar.date(from: comps)!
    }

    private var config: GrannyConfig { GrannyConfig(wakeHour: 7, bedtimeHour: 23) }

    private func state(tasks: [TaskItem] = [], dayOff: Bool = false, rounds: Int = 0) -> DayState {
        DayState(
            date: dayString(Date(), calendar: calendar),
            dayOff: dayOff,
            tasks: tasks,
            pomodoro: PomodoroRun(finished: rounds))
    }

    func testEmptyTasksDuringDayAwaitsGreeting() {
        let phase = computePhase(now: date(hour: 10), config: config, state: state(), calendar: calendar)
        XCTAssertEqual(phase, .awaitingTasks)
        XCTAssertTrue(phase.blocksActive)
    }

    func testEmptyTasksAtNightIsNight() {
        XCTAssertEqual(computePhase(now: date(hour: 2), config: config, state: state(), calendar: calendar), .night)
        XCTAssertEqual(computePhase(now: date(hour: 23, minute: 30), config: config, state: state(), calendar: calendar), .night)
    }

    func testOpenTasksDuringDayIsWorking() {
        let tasks = [TaskItem(title: "a"), TaskItem(title: "b", done: true)]
        let phase = computePhase(now: date(hour: 10), config: config, state: state(tasks: tasks), calendar: calendar)
        XCTAssertEqual(phase, .working)
        XCTAssertTrue(phase.blocksActive)
    }

    func testAllDoneDuringDayIsRewarded() {
        let tasks = [TaskItem(title: "a", done: true)]
        let phase = computePhase(
            now: date(hour: 10), config: config, state: state(tasks: tasks, rounds: 1),
            calendar: calendar)
        XCTAssertEqual(phase, .rewarded)
        XCTAssertFalse(phase.blocksActive)
    }

    /// The whole rule: ticked boxes buy nothing. A day is paid for with a
    /// finished round, not with three clicks on the list.
    func testTickedBoxesWithoutARoundKeepBlocking() {
        let tasks = [TaskItem(title: "a", done: true), TaskItem(title: "b", done: true)]
        let phase = computePhase(
            now: date(hour: 10), config: config, state: state(tasks: tasks, rounds: 0),
            calendar: calendar)
        XCTAssertEqual(phase, .working)
        XCTAssertTrue(phase.blocksActive)
    }

    func testTodayPaidMeansOneFinishedRound() {
        var today = state(tasks: [TaskItem(title: "a", done: true)])
        XCTAssertFalse(today.paid)
        XCTAssertFalse(today.rewarded)
        today.pomodoro = PomodoroRun(stage: .shortBreak, finished: 1)
        XCTAssertTrue(today.paid)
        XCTAssertTrue(today.rewarded)
        XCTAssertTrue(today.paidThisRound, "the first round is the one that paid")

        today.pomodoro = PomodoroRun(stage: .shortBreak, finished: 2)
        XCTAssertFalse(today.paidThisRound, "later rounds are just more work")
    }

    func testPaidThisRoundNeedsTheReward() {
        var open = state(tasks: [TaskItem(title: "a")], rounds: 1)
        XCTAssertTrue(open.paid)
        XCTAssertFalse(open.paidThisRound)
        open.tasks[0].done = true
        XCTAssertTrue(open.paidThisRound)
    }

    func testABlockGuessedFromTheUrlAsksForTheTitleFirst() {
        let block = Decision(.block, message: "go away", reason: "laya block", source: "laya")
        let asked = askingForContextInstead(block, hasContentSignal: false)
        XCTAssertEqual(asked.action, .needContext)
        XCTAssertEqual(asked.source, "laya", "the trace still says which tier guessed")
        XCTAssertEqual(askingForContextInstead(block, hasContentSignal: true).action, .block,
                       "a block with the title in hand is a verdict")

        let allow = Decision(.allow, reason: "fine", source: "laya")
        XCTAssertEqual(askingForContextInstead(allow, hasContentSignal: false).action, .allow,
                       "only the dead end pays the extra round trip")
    }

    func testFrogsAreEatenWithoutTypingAnything() {
        var state = DayState(
            date: "2026-02-10",
            dayOff: true,
            tasks: [TaskItem(title: "today")],
            carried: [TaskItem(title: "yesterday", carriedOver: true)])
        XCTAssertTrue(state.takeCarriedFrogs())
        XCTAssertEqual(state.tasks.map(\.title), ["yesterday", "today"],
                       "the frogs lead the day, in the order they were written")
        XCTAssertTrue(state.carried.isEmpty)
        XCTAssertFalse(state.dayOff, "taking work on cancels the day off")

        var empty = DayState(date: "2026-02-10", tasks: [TaskItem(title: "a")])
        XCTAssertFalse(empty.takeCarriedFrogs())
        XCTAssertEqual(empty.tasks.count, 1, "nothing to take, nothing touched")
    }

    func testUnpaidTicksAreRefused() {
        var unpaid = state(tasks: [TaskItem(title: "a", done: true), TaskItem(title: "b", done: true)])
        XCTAssertTrue(unpaid.refuseUnpaidTicks())
        XCTAssertTrue(unpaid.tasks.allSatisfy { !$0.done }, "a claim with no round comes back off")
        XCTAssertFalse(unpaid.refuseUnpaidTicks(), "an open list has nothing to refuse")

        var paid = state(tasks: [TaskItem(title: "a", done: true)], rounds: 1)
        XCTAssertFalse(paid.refuseUnpaidTicks())
        XCTAssertTrue(paid.tasks[0].done, "a paid day keeps its ticks")
    }

    func testMarkFirstRoundKeepsTheFirst() {
        var today = state()
        today.markFirstRound(now: date(hour: 8, minute: 41), calendar: calendar)
        XCTAssertEqual(today.firstRoundAt, "08:41")
        today.markFirstRound(now: date(hour: 15, minute: 5), calendar: calendar)
        XCTAssertEqual(today.firstRoundAt, "08:41")
    }

    func testAllDoneAfterBedtimeIsNight() {
        let tasks = [TaskItem(title: "a", done: true)]
        XCTAssertEqual(computePhase(now: date(hour: 23, minute: 30), config: config, state: state(tasks: tasks, rounds: 1), calendar: calendar), .night)
    }

    func testDayOffWins() {
        let tasks = [TaskItem(title: "a")]
        let phase = computePhase(now: date(hour: 10), config: config, state: state(tasks: tasks, dayOff: true), calendar: calendar)
        XCTAssertEqual(phase, .dayOff)
        XCTAssertFalse(phase.blocksActive)
    }

    func testWritingATaskCancelsDayOff() {
        var dayOff = state(tasks: [TaskItem(title: "a")], dayOff: true)
        XCTAssertTrue(dayOff.cancelDayOff())
        XCTAssertFalse(dayOff.dayOff)
        XCTAssertFalse(dayOff.cancelDayOff(), "already working: no second flip")
        let phase = computePhase(now: date(hour: 10), config: config, state: dayOff, calendar: calendar)
        XCTAssertEqual(phase, .working)
        XCTAssertTrue(phase.blocksActive)
    }

    func testWakeBoundary() {
        XCTAssertEqual(computePhase(now: date(hour: 6, minute: 59), config: config, state: state(), calendar: calendar), .night)
        XCTAssertEqual(computePhase(now: date(hour: 7, minute: 0), config: config, state: state(), calendar: calendar), .awaitingTasks)
        XCTAssertEqual(computePhase(now: date(hour: 22, minute: 59), config: config, state: state(), calendar: calendar), .awaitingTasks)
    }

    func testBlocksActiveMapping() {
        XCTAssertTrue(Phase.awaitingTasks.blocksActive)
        XCTAssertTrue(Phase.working.blocksActive)
        XCTAssertTrue(Phase.night.blocksActive)
        XCTAssertFalse(Phase.rewarded.blocksActive)
        XCTAssertFalse(Phase.dayOff.blocksActive)
    }

    func testAnEmptyNotebookDoesNotAnswerTheIntake() {
        // The day rolled over under an open window: tasks empty, not greeted.
        XCTAssertTrue(IntakePrompt.shouldAsk(tasksEmpty: true, greeted: false, hasDraft: false))
        // A half-typed task outranks the question - granny does not delete
        // work to ask for work.
        XCTAssertFalse(IntakePrompt.shouldAsk(tasksEmpty: true, greeted: false, hasDraft: true))
        // Already asked today, or the list is written: nothing to ask.
        XCTAssertFalse(IntakePrompt.shouldAsk(tasksEmpty: true, greeted: true, hasDraft: false))
        XCTAssertFalse(IntakePrompt.shouldAsk(tasksEmpty: false, greeted: false, hasDraft: false))
        // Rollover promoted tomorrow's plan alongside carried frogs: still ask
        // so the frogs are surfaced, unless already greeted or holding a draft.
        XCTAssertTrue(IntakePrompt.shouldAsk(
            tasksEmpty: false, carriedEmpty: false, greeted: false, hasDraft: false))
        XCTAssertFalse(IntakePrompt.shouldAsk(
            tasksEmpty: false, carriedEmpty: false, greeted: true, hasDraft: false))
        XCTAssertFalse(IntakePrompt.shouldAsk(
            tasksEmpty: false, carriedEmpty: false, greeted: false, hasDraft: true))
    }

    func testCarriedFrogsBlockAllDoneEvenWhenTomorrowTasksAreTicked() {
        let state = DayState(
            date: "2026-02-10",
            tasks: [TaskItem(title: "planned", done: true)],
            carried: [TaskItem(title: "frog", carriedOver: true)],
            pomodoro: PomodoroRun(finished: 1))
        XCTAssertFalse(state.allDone)
        XCTAssertFalse(state.rewarded)
    }

    func testNeedsGreetingCoversPromotedTomorrowWithCarriedFrogs() {
        let promotedWithFrog = DayState(
            date: "2026-02-10",
            greeted: false,
            tasks: [TaskItem(title: "planned")],
            carried: [TaskItem(title: "frog", carriedOver: true)])
        XCTAssertTrue(needsGreeting(phase: .working, state: promotedWithFrog))
        XCTAssertFalse(needsGreeting(phase: .night, state: promotedWithFrog))

        var greetedWithFrog = promotedWithFrog
        greetedWithFrog.greeted = true
        XCTAssertFalse(needsGreeting(phase: .working, state: greetedWithFrog))

        let promotedOnly = DayState(
            date: "2026-02-10",
            greeted: false,
            tasks: [TaskItem(title: "planned")])
        XCTAssertFalse(needsGreeting(phase: .working, state: promotedOnly))
        XCTAssertTrue(needsGreeting(phase: .awaitingTasks, state: DayState(date: "2026-02-10")))
    }

}
