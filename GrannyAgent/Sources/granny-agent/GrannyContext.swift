import Foundation
import GrannyCore

/// Main-thread facade over the store and engine. The SwiftUI views observe
/// this object; every mutation goes through `mutate` so the view refreshes.
final class GrannyContext {
    let config: GrannyConfig
    let store: StateStore
    let engine: DecisionEngine
    let trace: TraceClient
    let speaker = Speaker()
    let block = BlockController()
    let scheduler: Scheduler
    private let chime = Chime()
    let viewModel = GrannyViewModel()

    /// Set when GitHub reports a newer release; the menu offers the link.
    private(set) var availableUpdate: ReleaseInfo?

    /// The timetable the running app honours. Settings and the timetable
    /// window write the file; this copy is what the ticks read until the next
    /// save, so an edit lands without a relaunch.
    private(set) var schedule: Schedule

    /// The tags the slots point at: the colours and names of the day.
    private(set) var tags: [SlotTag]

    /// The coach's line about the last days, read once at launch and once per
    /// rollover - the log only grows at midnight, so there is nothing to
    /// re-read in between.
    private(set) var rhythmReport: RhythmReport?

    private var server: DecisionServer?
    private(set) var engineServer: EngineServer?
    private var killer: AppKiller?
    private var janitor: BrowserJanitor?
    private var updateTimer: Timer?
    /// The task the intake question was asked about, so the answer lands on
    /// that task even if the list changed while the dialog was open.
    private var challengeTaskID: String?

    /// The tomato's live countdown. Only the stage and the round count are
    /// persisted (in the day state); the seconds are a deadline in memory,
    /// so the tick cannot make them drift and a relaunch starts fresh.
    private var pomodoroDeadline: Date?
    private var pomodoroRemaining: TimeInterval = 0
    private var pomodoroRunning = false
    private var pomodoroTimer: Timer?
    private var lastRolloverDate: String?

    init() {
        GrannyPaths.ensureDirectories()
        let config = GrannyConfig.load()
        self.config = config
        GrannyLines.language = config.language
        GrannyTheme.configure(appearance: config.appearance)
        self.store = StateStore()
        self.lastRolloverDate = store.state.date
        self.rhythmReport = store.rhythm()
        self.schedule = Schedule(slots: config.schedule)
        self.tags = config.tags
        self.trace = TraceClient(config: config.langfuse)
        self.engine = DecisionEngine(config: config, trace: trace)
        self.scheduler = Scheduler(config: config, store: store, engine: engine, block: block, speaker: speaker)
        self.scheduler.schedule = schedule
        // The block follows the work interval, not the clock: the scheduler
        // asks this every tick, and the tick that returns enforcement quashes
        // the relay tunnels a cleared-hosts break made possible.
        self.scheduler.blockEnforced = { [unowned self] in self.blocksEnforced() }
        self.scheduler.onBlockReturned = { [weak self] in self?.quashRelayTunnels() }
        speaker.enabled = config.speechEnabled
        speaker.voice = GrannyVoice.resolve(
            configured: config.voiceIdentifier,
            language: config.language,
            voices: Speaker.systemVoices())
        block.onError = { message in postNotification(body: message) }
        viewModel.refresh(from: self)
        refreshCalendar()
        // Idle, the tomato wears the stage that a click would start.
        pomodoroRemaining = TimeInterval(store.state.pomodoro.minutes(config.pomodoro) * 60)
        syncPomodoro()
    }

    func start() {
        // Midnight moves the tomato to a new day even when the stage it left
        // was deep work too - which is exactly what a running round looks
        // like, and why the clock is reset here instead of by comparing
        // stages.
        scheduler.onDayRollover = { [weak self] in
            self?.startPomodoroDay()
            DeviceContextCollector.invalidateCache()
            self?.refreshCalendar()
        }
        scheduler.pomodoroRunning = { [unowned self] in self.pomodoroRunning }
        scheduler.onSlotEntered = { [weak self] params in
            self?.engineServer?.push(domainEvent: .slotEntered, params: params)
        }
        scheduler.onRoundIdle = { [weak self] params in
            self?.engineServer?.push(domainEvent: .roundIdle, params: params)
        }
        startEngineServer()
        scheduler.start()
        startDecisionServer()
        startAppKiller()
        startBrowserJanitor()
        startUpdateCheck()
        // A round can be asked to start itself, so a run can watch a whole
        // stage end - the bell, the banner, the next stage - without a click.
        if ProcessInfo.processInfo.environment[GrannyEnv.pomodoroAutostart] == "1" {
            startPomodoro()
        }
    }

    func stop() {
        server?.stop()
        engineServer?.stop()
    }

    func pushDayWoke() {
        engineServer?.pushDayWokeIfNeeded()
    }

    func sendChatPrompt(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, viewModel.activeChatRunID == nil else { return }
        let userID = "u-\(UUID().uuidString.prefix(8))"
        let runID = "c-\(UUID().uuidString.prefix(8))"
        viewModel.chatTurns.append(
            ChatTurn(id: userID, role: .you, text: text, streaming: false))
        viewModel.chatTurns.append(
            ChatTurn(id: runID, role: .granny, text: "", streaming: true))
        viewModel.activeChatRunID = runID

        guard let server = engineServer else {
            finishChatTurn(id: runID, error: GrannyLines.chatDegraded)
            return
        }
        server.prompt(id: runID, text: text, reasoning: viewModel.chatReasoning) { [weak self] envelope in
            DispatchQueue.main.async {
                self?.handleChatEnvelope(envelope, runID: runID)
            }
        }
    }

    func abortChatPrompt() {
        guard let runID = viewModel.activeChatRunID else { return }
        engineServer?.abort(id: runID)
        finishChatTurn(id: runID, error: nil)
    }

    private func handleChatEnvelope(_ envelope: EngineEnvelope, runID: String) {
        guard viewModel.activeChatRunID == runID,
              let index = viewModel.chatTurns.firstIndex(where: { $0.id == runID })
        else { return }
        if envelope.event == "chat.delta" {
            if case .object(let fields) = envelope.params,
               case .string(let chunk) = fields["text"]
            {
                viewModel.chatTurns[index].text += chunk
            }
            return
        }
        if envelope.event == "chat.done" {
            if viewModel.chatTurns[index].text.isEmpty,
               case .object(let fields) = envelope.params,
               case .string(let full) = fields["text"]
            {
                viewModel.chatTurns[index].text = full
            }
            finishChatTurn(id: runID, error: nil)
            return
        }
        if let err = envelope.error {
            finishChatTurn(id: runID, error: Self.chatErrorMessage(for: err.reason))
            return
        }
        if envelope.event == "chat.error" {
            var reason = ""
            if case .object(let fields) = envelope.params,
               case .string(let detail) = fields["reason"]
            {
                reason = detail
            }
            finishChatTurn(id: runID, error: Self.chatErrorMessage(for: reason))
            return
        }
        if envelope.isReply {
            finishChatTurn(id: runID, error: nil)
        }
    }

    private static func chatErrorMessage(for reason: String) -> String {
        let lower = reason.lowercased()
        if lower.contains("openrouter key is not configured") {
            return GrannyLines.setupKeyReminder
        }
        if lower.contains("http 401") || lower.contains("http 403")
            || lower.contains("invalid_token") || lower.contains("api key")
        {
            return GrannyLines.keyCheckInvalid
        }
        return GrannyLines.chatDegraded
    }

    private func finishChatTurn(id: String, error: String?) {
        if let index = viewModel.chatTurns.firstIndex(where: { $0.id == id }) {
            viewModel.chatTurns[index].streaming = false
            if let error {
                viewModel.chatTurns[index].error = error
            }
        }
        if viewModel.activeChatRunID == id {
            viewModel.activeChatRunID = nil
        }
        viewModel.refresh(from: self)
    }

    func snapshot() -> (DayState, Phase) {
        (store.state, phase())
    }

    /// A fresh install has no keys: the greeting nudges toward Settings.
    /// Set by the notebook while its add row holds an unsaved line. The
    /// greeting must never replace the window over one.
    var hasDraft = false

    var needsSetupKey: Bool {
        (config.openRouterKey ?? "").isEmpty
    }

    /// Until the root helper is installed once, every block asks for the
    /// admin password; the greeting offers the one-time install.
    var helperInstalled: Bool {
        FileManager.default.isExecutableFile(atPath: BlockController.installedHelperPath)
    }

    func phase() -> Phase {
        computePhase(config: config, state: store.state)
    }

    /// The enforcement truth the four ends share: the phase, minus a running
    /// pomodoro break. Reads live state only - `pomodoroRunning` is never
    /// persisted - so a relaunch mid-break or an expiry while granny was down
    /// cannot inherit the holiday.
    func blocksEnforced() -> Bool {
        // The server, killer and janitor ask from their own queues; the store
        // and the tomato flag are main-thread-only.
        if Thread.isMainThread { return blocksEnforcedNow() }
        return DispatchQueue.main.sync { blocksEnforcedNow() }
    }

    private func blocksEnforcedNow() -> Bool {
        GrannyCore.blocksEnforced(
            phase: phase(),
            run: store.state.pomodoro,
            running: pomodoroRunning)
    }

    // MARK: - Mutations

    /// The greeting's one-click frog: yesterday's unfinished work becomes
    /// today's list, no typing required.
    @discardableResult
    func eatCarriedFrogs() -> Bool {
        var taken = false
        mutate { taken = $0.takeCarriedFrogs() }
        guard taken else { return false }
        scheduler.tick()
        assignSlots()
        return true
    }

    func markGreeted() {
        mutate { $0.greeted = true }
    }

    func submitTasks(_ text: String, onChallenge: @escaping (String) -> Void) {
        let naive = TaskParser.parse(text)
        guard !naive.isEmpty else { return }
        var resumed = false
        mutate { state in
            resumed = state.submitIntake(naive)
        }
        scheduler.tick()
        announce(resumed ? GrannyLines.dayOffCancelled : GrannyLines.saved)
        assignSlots()

        Task { [weak self] in
            guard let self, let intake = await self.engine.parseIntake(text: text), !intake.tasks.isEmpty else { return }
            await MainActor.run {
                self.replaceNaiveTasks(naive, with: intake.tasks)
                if let question = intake.question {
                    self.challengeTaskID = self.challengeTarget(in: intake.tasks)?.id
                    onChallenge(question)
                }
            }
        }
    }

    /// Which task a follow-up question is about: the one missing a purpose,
    /// else the one missing its sites - the "never invent a domain" case -
    /// else the only task. A question without a target would drop the
    /// grandchild's answer on the floor.
    private func challengeTarget(in tasks: [TaskItem]) -> TaskItem? {
        tasks.first { $0.purpose == nil }
            ?? tasks.first { $0.allowedSurfaces.isEmpty }
            ?? tasks.first
    }

    /// The answer to the intake's follow-up. It lands as the task's purpose,
    /// and then the task is re-read the way an edit is: any URL the user
    /// pasted becomes the surfaces verbatim (the model guesses no hosts -
    /// that is how "granny.com" got invented once), and the engine's second
    /// read refreshes the rest.
    func answerChallenge(_ answer: String) {
        let trimmed = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        // Only write when the challenge still points at a task: never
        // overwrite an unrelated task's purpose.
        let target = challengeTaskID.flatMap { id in
            store.state.tasks.first { $0.id == id }
        } ?? challengeTarget(in: store.state.tasks)
        challengeTaskID = nil
        guard let task = target else { return }

        let explicit = TaskParser.surfaces(in: trimmed)
        mutate { state in
            guard let index = state.tasks.firstIndex(where: { $0.id == task.id }) else { return }
            state.tasks[index].purpose = trimmed
            if !explicit.isEmpty { state.tasks[index].allowedSurfaces = explicit }
        }

        Task { [weak self] in
            guard let self else { return }
            let text = "\(task.title). \(trimmed)"
            guard let intake = await self.engine.parseIntake(text: text),
                  let refined = intake.tasks.first
            else { return }
            await MainActor.run {
                self.applyRefinement(
                    refined, to: task.id,
                    purposeEdited: true,
                    surfacesEdited: !explicit.isEmpty)
            }
        }
    }

    private func parseQuickTasks(_ text: String, detail: String?) -> [TaskItem] {
        var naive = TaskParser.parse(text)
        let notes = detail?.trimmingCharacters(in: .whitespacesAndNewlines)
        let detailText = (notes?.isEmpty ?? true) ? nil : notes
        if let detailText, !naive.isEmpty {
            // The notes belong to the task just written, not to the whole
            // batch: a quick add is one task.
            naive = naive.map { task in
                var copy = task
                copy.detail = detailText
                return copy
            }
        }
        return naive
    }

    /// Adds tasks after the list was submitted. The naive parse lands first
    /// (instant feedback), then the same intake brain as the morning list
    /// refines them in place - purpose, allowed surfaces, the lot. New open
    /// work re-locks the door if the day was already rewarded.
    func addTask(_ text: String, detail: String? = nil) {
        let naive = parseQuickTasks(text, detail: detail)
        guard !naive.isEmpty else { return }
        var resumed = false
        mutate { state in
            // A task written on a day off cancels the day off.
            resumed = state.cancelDayOff()
            // A task added straight from the menu still brings yesterday's
            // frogs into the book.
            state.tasks.append(contentsOf: state.carried)
            state.carried = []
            state.tasks.append(contentsOf: naive)
        }
        scheduler.tick()
        announce(resumed ? GrannyLines.dayOffCancelled : GrannyLines.taskAdded)
        assignSlots()

        Task { [weak self] in
            guard let self,
                  let intake = await self.engine.parseIntake(text: text),
                  !intake.tasks.isEmpty
            else { return }
            await MainActor.run {
                self.replaceNaiveTasks(naive, with: intake.tasks)
            }
        }
    }

    /// Plans tasks ahead for tomorrow without touching today's phase, blocks,
    /// day-off state, or carried frogs. Promoted into today's list at rollover.
    func addTomorrowTask(_ text: String, detail: String? = nil) {
        let naive = parseQuickTasks(text, detail: detail)
        guard !naive.isEmpty else { return }
        mutate { state in
            state.tomorrow.append(contentsOf: naive)
        }
        announce(GrannyLines.tomorrowTaskAdded)
        assignSlots()

        Task { [weak self] in
            guard let self,
                  let intake = await self.engine.parseIntake(text: text),
                  !intake.tasks.isEmpty
            else { return }
            await MainActor.run {
                self.replaceNaiveTasks(naive, with: intake.tasks, inTomorrow: true)
            }
        }
    }

    /// Swaps the instantly-appended naive entries for the refined ones.
    /// If the user already ticked, edited, or deleted a naive entry while
    /// the model was thinking, their state wins and the swap is skipped.
    private func replaceNaiveTasks(
        _ naive: [TaskItem], with refined: [TaskItem], inTomorrow: Bool = false
    ) {
        let naiveByID = Dictionary(uniqueKeysWithValues: naive.map { ($0.id, $0) })
        mutate { state in
            let list = inTomorrow ? state.tomorrow : state.tasks
            let stillThere = list.filter { naiveByID[$0.id] != nil }
            guard stillThere.count == naive.count,
                  stillThere.allSatisfy({ current in
                      guard let original = naiveByID[current.id] else { return false }
                      return !current.done
                          && current.title == original.title
                          && current.purpose == original.purpose
                          && current.detail == original.detail
                          && current.allowedSurfaces == original.allowedSurfaces
                  })
            else { return }
            if inTomorrow {
                state.tomorrow.removeAll { naiveByID[$0.id] != nil }
                state.tomorrow.append(contentsOf: refined)
            } else {
                state.tasks.removeAll { naiveByID[$0.id] != nil }
                state.tasks.append(contentsOf: refined)
            }
        }
        assignSlots()
    }

    func toggle(taskID: String) {
        var refused = false
        mutate { state in
            state.takeCarriedFrogs()
            if let index = state.tasks.firstIndex(where: { $0.id == taskID }) {
                state.tasks[index].done.toggle()
            }
            refused = state.refuseUnpaidTicks()
        }
        scheduler.tick()
        if refused {
            announce(GrannyLines.unpaidNudge)
            return
        }
        if let task = store.state.tasks.first(where: { $0.id == taskID }), task.done {
            nudgeOffSlot(task)
        }
        if store.state.allDone {
            announce(GrannyLines.reward(bedtime: config.bedtimeHour))
        }
    }

    /// Finishing something at the wrong hour still counts - granny is strict,
    /// not petty - but she says so, once per task: repeating it is how a coach
    /// becomes a nag.
    private func nudgeOffSlot(_ task: TaskItem) {
        guard let slot = schedule.slot(id: task.slotID),
              let current = schedule.current(), current.id != slot.id,
              !store.state.nudgedOffSlot.contains(task.id)
        else { return }
        mutate { $0.nudgedOffSlot.append(task.id) }
        announce(GrannyLines.offSlot(task: task.title, slot: slot.time))
    }

    /// Saves the day to the config and adopts it at once: the next tick
    /// announces from the new hours, no relaunch. The file on disk is
    /// re-read first and only `schedule` is merged into it - this context's
    /// `config` is the launch-time copy, and writing that back would undo a
    /// Settings save the user declined to relaunch for.
    func saveSchedule(_ slots: [ScheduleSlot], tags newTags: [SlotTag]) throws {
        var onDisk = GrannyConfig.load()
        onDisk.schedule = slots
        onDisk.tags = newTags
        try onDisk.save()
        tags = newTags
        admit(slots)
    }

    /// Adopts a timetable that is already on disk. The failed-save path must
    /// not reach here: the window would behave as if the hours were saved
    /// while the next launch quietly reverted them.
    private func admit(_ slots: [ScheduleSlot]) {
        schedule = Schedule(slots: slots)
        scheduler.schedule = schedule
        mutate { state in
            state.tasks = droppingUnknownSlots(state.tasks, in: schedule)
            state.carried = droppingUnknownSlots(state.carried, in: schedule)
            state.tomorrow = droppingUnknownSlots(state.tomorrow, in: schedule)
        }
        assignSlots()
    }

    /// The user moving a task off its proposed hour, or onto one.
    func assignSlot(taskID: String, slotID: String?) {
        mutate { state in
            if let index = state.tasks.firstIndex(where: { $0.id == taskID }) {
                state.tasks[index].slotID = slotID
            } else if let index = state.carried.firstIndex(where: { $0.id == taskID }) {
                state.carried[index].slotID = slotID
            } else if let index = state.tomorrow.firstIndex(where: { $0.id == taskID }) {
                state.tomorrow[index].slotID = slotID
            }
        }
    }

    /// Granny's read of the day, as a proposal: same kind of hour first, one
    /// task per slot, in the order the list was written. Stored so the hour
    /// cannot drift under the task - a task granny already placed keeps its
    /// slot even if the wording changes.
    private func assignSlots() {
        guard !schedule.slots.isEmpty else { return }
        let pendingToday = store.state.tasks.filter { !$0.done && $0.slotID == nil }
        let proposalToday = proposeSlots(for: pendingToday, in: schedule)
        let pendingTomorrow = store.state.tomorrow.filter { $0.slotID == nil }
        let proposalTomorrow = proposeSlots(for: pendingTomorrow, in: schedule)
        guard !proposalToday.isEmpty || !proposalTomorrow.isEmpty else { return }
        mutate { state in
            for index in state.tasks.indices {
                if let slot = proposalToday[state.tasks[index].id] {
                    state.tasks[index].slotID = slot
                }
            }
            for index in state.tomorrow.indices {
                if let slot = proposalTomorrow[state.tomorrow[index].id] {
                    state.tomorrow[index].slotID = slot
                }
            }
        }
    }

    /// Drops a task from the book for good, carried frogs included - "this
    /// frog is not coming back". The next tick recomputes the phase, so
    /// removing the last open task can flip the day to rewarded.
    func removeTask(taskID: String) {
        var affectedToday = false
        mutate { state in
            let beforeToday = state.tasks.count + state.carried.count
            state.tasks.removeAll { $0.id == taskID }
            state.carried.removeAll { $0.id == taskID }
            affectedToday = (state.tasks.count + state.carried.count) != beforeToday
            state.tomorrow.removeAll { $0.id == taskID }
        }
        if affectedToday {
            scheduler.tick()
        }
    }

    /// Rewrites a task's words (and, when the editor touched them, its
    /// surfaces), then re-runs the intake brain on the new wording - the
    /// edited task gets the same treatment as a freshly added one, so the
    /// rules open the sites the new words need and the purpose matches them.
    /// Whether the user wrote the purpose and the surfaces themselves is
    /// read off the change: an untouched field belongs to the model.
    func updateTask(
        taskID: String, title: String, purpose: String?, detail: String?, surfaces: [String]
    ) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let purposeText = purpose?.trimmingCharacters(in: .whitespacesAndNewlines)
        let original = store.state.tasks.first { $0.id == taskID }
            ?? store.state.carried.first { $0.id == taskID }
            ?? store.state.tomorrow.first { $0.id == taskID }
        let purposeEdited = (purposeText ?? "") != (original?.purpose ?? "")
        let surfacesEdited = surfaces != (original?.allowedSurfaces ?? [])
        let detailText = detail?.trimmingCharacters(in: .whitespacesAndNewlines)

        var affectedToday = false
        mutate { state in
            if let index = state.tasks.firstIndex(where: { $0.id == taskID }) {
                state.tasks[index].title = trimmed
                state.tasks[index].purpose = (purposeText?.isEmpty ?? true) ? nil : purposeText
                state.tasks[index].detail = (detailText?.isEmpty ?? true) ? nil : detailText
                state.tasks[index].allowedSurfaces = surfaces
                affectedToday = true
            } else if let index = state.carried.firstIndex(where: { $0.id == taskID }) {
                state.carried[index].title = trimmed
                state.carried[index].purpose = (purposeText?.isEmpty ?? true) ? nil : purposeText
                state.carried[index].detail = (detailText?.isEmpty ?? true) ? nil : detailText
                state.carried[index].allowedSurfaces = surfaces
                affectedToday = true
            } else if let index = state.tomorrow.firstIndex(where: { $0.id == taskID }) {
                state.tomorrow[index].title = trimmed
                state.tomorrow[index].purpose = (purposeText?.isEmpty ?? true) ? nil : purposeText
                state.tomorrow[index].detail = (detailText?.isEmpty ?? true) ? nil : detailText
                state.tomorrow[index].allowedSurfaces = surfaces
            }
        }
        if affectedToday {
            scheduler.tick()
        }

        Task { [weak self] in
            guard let self else { return }
            let text = [trimmed, purposeText ?? ""]
                .filter { !$0.isEmpty }
                .joined(separator: ". ")
            guard let intake = await self.engine.parseIntake(text: text),
                  let refined = intake.tasks.first
            else { return }
            await MainActor.run {
                self.applyRefinement(
                    refined, to: taskID,
                    purposeEdited: purposeEdited, surfacesEdited: surfacesEdited)
            }
        }
    }

    /// The engine's one-line reading of a task, for the editor's "ask
    /// granny": elaborates a purpose the user typed.
    func elaboratePurpose(title: String, purpose: String?) async -> String? {
        let text = [title, purpose ?? ""]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: ". ")
        guard !text.isEmpty,
              let intake = await engine.parseIntake(text: text),
              let refined = intake.tasks.first,
              let elaborated = refined.purpose, !elaborated.isEmpty
        else { return nil }
        return elaborated
    }

    /// The engine's reading of an edited task, merged by `TaskParser.refined`:
    /// untouched fields take the model's words, hand-written ones survive.
    private func applyRefinement(
        _ refined: TaskItem, to taskID: String, purposeEdited: Bool, surfacesEdited: Bool
    ) {
        mutate { state in
            if let index = state.tasks.firstIndex(where: { $0.id == taskID }) {
                state.tasks[index] = TaskParser.refined(
                    state.tasks[index], with: refined,
                    purposeEdited: purposeEdited, surfacesEdited: surfacesEdited)
            } else if let index = state.carried.firstIndex(where: { $0.id == taskID }) {
                state.carried[index] = TaskParser.refined(
                    state.carried[index], with: refined,
                    purposeEdited: purposeEdited, surfacesEdited: surfacesEdited)
            } else if let index = state.tomorrow.firstIndex(where: { $0.id == taskID }) {
                state.tomorrow[index] = TaskParser.refined(
                    state.tomorrow[index], with: refined,
                    purposeEdited: purposeEdited, surfacesEdited: surfacesEdited)
            }
        }
    }

    func markAllDone() {
        mutate { state in
            state.takeCarriedFrogs()
            for index in state.tasks.indices { state.tasks[index].done = true }
            // The same refusal as a manual tick: the button is one more way to
            // claim the day, and a claim with no round behind it comes off.
            state.refuseUnpaidTicks()
        }
        scheduler.tick()
        announce(store.state.paid
            ? GrannyLines.reward(bedtime: config.bedtimeHour)
            : GrannyLines.unpaidNudge)
    }

    func setDayOff() {
        mutate { $0.dayOff = true }
        scheduler.tick()
        announce(GrannyLines.dayOffDone)
    }

    /// The user changed their mind: cancels the day off and lets the next
    /// scheduler tick re-apply the blocks the open work calls for.
    func clearDayOff() {
        guard store.state.dayOff else { return }
        mutate { _ = $0.cancelDayOff() }
        scheduler.tick()
        announce(GrannyLines.backToWork)
    }

    /// Installs the root helper. Preferred path: the bundled installer run
    /// through the standard admin dialog - one password, no Terminal. Falls
    /// back to opening Terminal when the dialog cannot run.
    func installHelper() {
        let installerName = "install-helper.sh"
        let script = Bundle.main.resourceURL?.appendingPathComponent(installerName)
            ?? URL(fileURLWithPath: "scripts/" + installerName)
        guard FileManager.default.fileExists(atPath: script.path) else {
            postNotification(body: GrannyLines.helperInstallerMissing)
            return
        }

        let command = "GRANNY_USER=\(Quoting.shell(NSUserName())) /bin/bash \(Quoting.shell(script.path))"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = [
            "-e",
            "do shell script \(Quoting.appleScript(command)) with administrator privileges",
        ]
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        // The admin dialog can stay up for a long time; never block the main
        // thread (timers, menu, scheduler) on it, and drain the pipes before
        // waiting so a chatty installer cannot deadlock.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                try process.run()
            } catch {
                DispatchQueue.main.async { self?.openHelperInstallerInTerminal(script) }
                return
            }
            _ = stdout.fileHandleForReading.readDataToEndOfFile()
            _ = stderr.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            DispatchQueue.main.async {
                guard let self else { return }
                if process.terminationStatus == 0 {
                    self.announce(GrannyLines.helperInstalled)
                } else {
                    self.openHelperInstallerInTerminal(script)
                }
            }
        }
    }

    /// Fallback path when the admin dialog cannot run.
    private func openHelperInstallerInTerminal(_ script: URL) {
        let fallback = Process()
        fallback.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        fallback.arguments = ["-a", "Terminal", script.path]
        try? fallback.run()
    }

    // MARK: - Private

    /// Whether a browser carries granny's extension. Cached briefly: the
    /// status menu asks on every open, and the scan reads profile files.
    private var extensionStatus: (installed: Bool, at: Date)?

    var extensionInstalled: Bool {
        if let status = extensionStatus,
           Date().timeIntervalSince(status.at) < Self.extensionCacheTTL {
            return status.installed
        }
        // An unreadable Chromium profile counts as installed: a wrong "not
        // installed" would nag someone who already loaded the extension.
        let installed = ExtensionCheck.safari(run: Self.runTool)
            || (ExtensionCheck.chromium() ?? true)
        extensionStatus = (installed, Date())
        return installed
    }

    private static let extensionCacheTTL: TimeInterval = 60

    /// One-shot tool runner for the checks that shell out (pluginkit).
    private static func runTool(_ path: String, _ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = Pipe()
        do {
            try process.run()
        } catch {
            return nil
        }
        process.waitUntilExit()
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8)
    }

    /// The cask cannot self-update: ask GitHub Releases once a day and, when
    /// a newer version exists, let granny nag with the one-line upgrade.
    private static let updateCheckInterval: TimeInterval = 24 * 60 * 60

    private func startUpdateCheck() {
        guard config.checkForUpdates,
              let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              !version.isEmpty
        else { return }

        checkForUpdate(currentVersion: version)
        let timer = Timer(timeInterval: Self.updateCheckInterval, repeats: true) { [weak self] _ in
            self?.checkForUpdate(currentVersion: version)
        }
        RunLoop.main.add(timer, forMode: .common)
        updateTimer = timer
    }

    private func checkForUpdate(currentVersion: String) {
        Task { [weak self] in
            guard let self,
                  let release = await UpdateChecker.check(currentVersion: currentVersion)
            else { return }
            await MainActor.run {
                guard self.availableUpdate == nil else { return }
                self.availableUpdate = release
                self.announce(GrannyLines.updateAvailable(version: release.version))
            }
        }
    }

    private func mutate(_ block: (inout DayState) -> Void) {
        store.update(block)
        viewModel.refresh(from: self)
        syncPomodoro()
        // Cached verdicts were computed against the previous task list and
        // phase; a task change can flip what is allowed.
        Task { await engine.clearCache() }
    }

    // MARK: - Pomodoro

    /// The tomato: click to start the stage, click again to freeze it where
    /// it is. Pausing is the whole control set - a round is 25 minutes, so
    /// losing one to a misclick is not a disaster, and every extra button on
    /// a tomato this small would be clutter.
    func togglePomodoro() {
        // The click is also the answer to the bell: stop ringing.
        chime.silence()
        pomodoroRunning ? pausePomodoro() : startPomodoro()
    }

    private func startPomodoro() {
        if pomodoroRemaining <= 0 {
            pomodoroRemaining = TimeInterval(store.state.pomodoro.minutes(config.pomodoro) * 60)
        }
        pomodoroDeadline = Date().addingTimeInterval(pomodoroRemaining)
        pomodoroRunning = true
        startPomodoroTimer()
        syncPomodoro()
    }

    private func pausePomodoro() {
        if let deadline = pomodoroDeadline {
            pomodoroRemaining = max(0, deadline.timeIntervalSinceNow)
        }
        pomodoroDeadline = nil
        pomodoroRunning = false
        pomodoroTimer?.invalidate()
        pomodoroTimer = nil
        syncPomodoro()
    }

    /// Quarter-second ticks: the painted second must not lag the real one,
    /// and the ring's edge glides instead of stepping.
    private func startPomodoroTimer() {
        pomodoroTimer?.invalidate()
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.pomodoroTick()
        }
        RunLoop.main.add(timer, forMode: .common)
        pomodoroTimer = timer
    }

    private func pomodoroTick() {
        guard let deadline = pomodoroDeadline else { return }
        pomodoroRemaining = deadline.timeIntervalSinceNow
        guard pomodoroRemaining > 0 else {
            finishPomodoroStage()
            return
        }
        syncPomodoro()
    }

    /// A stage is over: bank it, show what comes next, and let a break run on
    /// its own. The next deep-work round waits for the click - that is the
    /// pomofocus default, and it keeps granny from starting a 25-minute
    /// round while nobody is at the desk.
    private func finishPomodoroStage() {
        let over = store.state.pomodoro.stage
        let next = store.state.pomodoro.advanced(config.pomodoro)
        let minutes = next.minutes(config.pomodoro)
        pomodoroRemaining = TimeInterval(minutes * 60)
        pomodoroRunning = next.stage != .deepWork
        pomodoroDeadline = pomodoroRunning ? Date().addingTimeInterval(pomodoroRemaining) : nil
        if pomodoroRunning {
            startPomodoroTimer()
        } else {
            pomodoroTimer?.invalidate()
            pomodoroTimer = nil
        }
        mutate { state in
            state.pomodoro = next
            if over == .deepWork { state.markFirstRound(calendar: store.calendar) }
        }
        // The bell first: it is the part that has to work with the window
        // behind another app or the screen asleep.
        if over == .deepWork {
            chime.breakTime()
            engineServer?.push(
                domainEvent: .roundFinished,
                params: .object([
                    "rounds": .number(Double(store.state.pomodoro.finished)),
                    "stage": .string(next.stage.rawValue),
                ]))
            // The break lifts the block: the line says what to do with it,
            // and when the door closes again. Only the round that first paid
            // the day says "go play" - every later round is a break again,
            // and nothing else would announce the reward.
            announce(store.state.paidThisRound
                ? GrannyLines.reward(bedtime: config.bedtimeHour)
                : GrannyLines.pomodoroBreakLine(minutes: minutes))
        } else {
            chime.backToWork()
            announce(GrannyLines.pomodoroNext(stage: stageName(next.stage), minutes: minutes))
        }
    }

    /// Pushes the clock into the view.
    func syncPomodoro() {
        let run = store.state.pomodoro
        viewModel.pomodoroStage = run.stage
        viewModel.pomodoroIndex = run.index(longBreakEvery: config.pomodoro.resolved.longBreakEvery)
        viewModel.pomodoroTotal = TimeInterval(run.minutes(config.pomodoro) * 60)
        viewModel.pomodoroRemaining = pomodoroRemaining
        viewModel.pomodoroRunning = pomodoroRunning
    }

    /// A new day: the day's tomato starts over, and so does its clock. Paused,
    /// running or mid-break, nothing of yesterday carries into today.
    private func startPomodoroDay() {
        pomodoroTimer?.invalidate()
        pomodoroTimer = nil
        pomodoroDeadline = nil
        pomodoroRunning = false
        pomodoroRemaining = TimeInterval(store.state.pomodoro.minutes(config.pomodoro) * 60)
        syncPomodoro()
        // The rollover just logged yesterday: the line may say something new.
        rhythmReport = store.rhythm()
        let today = store.state.date
        guard lastRolloverDate != today else { return }
        lastRolloverDate = today
        let lastLogged = RhythmLog.read(store.logURL, limit: 1).last
        engineServer?.push(
            domainEvent: .dayRollover,
            params: EngineKernel.dayRolloverPayload(
                today: today,
                carriedOpenCount: store.state.carried.count,
                lastLoggedDay: lastLogged))
    }

    private func stageName(_ stage: PomodoroStage) -> String {
        GrannyLines.pomodoroStage(stage)
    }

    /// Private Relay is the classic bypass: blocking the ingress hostnames
    /// only stops *new* tunnels, so a tunnel opened during a break (when the
    /// hosts are clear) would outlive the block that comes back. Best effort
    /// and no sudo; macOS restarts the proxy on demand.
    private func quashRelayTunnels() {
        let tool = ProcessInfo.processInfo.environment[GrannyEnv.killall] ?? "/usr/bin/killall"
        guard FileManager.default.isExecutableFile(atPath: tool) else { return }
        DispatchQueue.global(qos: .utility).async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = ["-x", "networkserviceproxy"]
            process.standardOutput = Pipe()
            process.standardError = Pipe()
            guard (try? process.run()) != nil else { return }
            process.waitUntilExit()
        }
    }

    private func announce(_ line: String) {
        speaker.say(line)
        postNotification(body: line)
    }

    private func startDecisionServer() {
        do {
            let server = DecisionServer(
                engine: engine,
                token: config.token,
                port: config.decidePortNumber,
                stateProvider: { [unowned self] in
                    // The server calls this on its own queue; the store is
                    // mutated on main, so take the snapshot there.
                    if Thread.isMainThread { return self.snapshot() }
                    return DispatchQueue.main.sync { self.snapshot() }
                },
                enforcementProvider: { [unowned self] in self.blocksEnforced() },
                onWarnContinued: { [weak self] url, title, taskIDs in
                    self?.engineServer?.push(
                        domainEvent: .warnContinued,
                        params: .object([
                            "url": .string(url),
                            "title": .string(title),
                            "taskIDs": .array(taskIDs.map(EngineJSON.string)),
                        ]))
                },
                onError: { [port = config.decidePort] in
                    DispatchQueue.main.async {
                        postNotification(body: GrannyLines.decisionServerFailed(port: port))
                    }
                })
            try server.start()
            self.server = server
        } catch {
            postNotification(body: GrannyLines.decisionServerFailed(port: config.decidePort))
        }
    }

    private var calendarRefreshGen = 0

    func refreshCalendar(force: Bool = false) {
        if force { DeviceContextCollector.invalidateEventsCache() }
        calendarRefreshGen &+= 1
        let gen = calendarRefreshGen
        let calendar = store.calendar
        let ignored = config.ignoredCalendars
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let status = DeviceContextCollector.calendarAccessStatus
            let events = DeviceContextCollector.todayCalendarEvents(
                calendar: calendar,
                ignoredCalendars: ignored)
            DispatchQueue.main.async {
                guard let self, self.calendarRefreshGen == gen else { return }
                self.viewModel.calendarStatus = status
                self.viewModel.calendarEvents = events
            }
        }
    }

    func requestCalendarAccess() {
        Task { @MainActor [weak self] in
            _ = await DeviceContextCollector.requestCalendarAccess()
            self?.refreshCalendar(force: true)
        }
    }

    private func startEngineServer() {
        let ignoredCalendars = config.ignoredCalendars
        let server = EngineServer(
            configProvider: { GrannyConfig.load() },
            stateStore: store,
            enforcementProvider: { [unowned self] in self.blocksEnforced() },
            pomodoroProvider: { [unowned self] in (self.pomodoroRunning, self.pomodoroRemaining) },
            deviceContextProvider: { [unowned self] in
                DeviceContextCollector.snapshot(
                    calendar: self.store.calendar,
                    ignoredCalendars: ignoredCalendars)
            },
            traceProvider: { [weak self] in self?.trace },
            onStartRound: { [weak self] in
                guard let self else { return }
                self.chime.silence()
                self.startPomodoro()
                self.viewModel.refresh(from: self)
            },
            onSpeak: { [weak self] line in self?.announce(line) },
            onMutated: { [weak self] in
                guard let self else { return }
                self.viewModel.refresh(from: self)
                self.syncPomodoro()
                self.scheduler.tick()
                Task { await self.engine.clearCache() }
            },
            onStatusChange: { [weak self] in
                guard let self else { return }
                self.viewModel.refresh(from: self)
            })
        do {
            try server.start()
        } catch {
            server.recordStartupFailure(error)
        }
        self.engineServer = server
    }

    private func startBrowserJanitor() {
        let janitor = BrowserJanitor(
            config: config,
            tasksProvider: { [unowned self] in self.store.state.tasks },
            phaseProvider: { [unowned self] in self.phase() },
            enforcementProvider: { [unowned self] in self.blocksEnforced() })
        janitor.onSweep = { [weak self] urls in
            guard let self, let first = urls.first else { return }
            self.announce(GrannyLines.closedTab(url: first))
            Task { await self.engine.recordAction(
                "tab-closed",
                input: ["urls": urls.joined(separator: " | ")],
                output: ["count": "\(urls.count)"]) }
        }
        janitor.onError = { message in postNotification(body: message) }
        janitor.start()
        self.janitor = janitor
    }

    private func startAppKiller() {
        let killer = AppKiller(
            config: config,
            phaseProvider: { [unowned self] in self.phase() },
            enforcementProvider: { [unowned self] in self.blocksEnforced() })
        killer.onKill = { [weak self] name in
            guard let self else { return }
            let task = self.store.state.tasks.first(where: { !$0.done })?.title
            self.announce(GrannyLines.killApp(name: name, task: task))
            Task { await self.engine.recordAction(
                "app-killed",
                input: ["app": name],
                output: ["task": task ?? ""]) }
        }
        killer.start()
        self.killer = killer
    }
}
