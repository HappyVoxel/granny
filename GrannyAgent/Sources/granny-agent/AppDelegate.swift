import AppKit
import SwiftUI
import GrannyCore

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let context = GrannyContext()
    private let updater = UpdateInstaller()
    private var statusItem: NSStatusItem?
    private var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Guard against duplicate GUI launches (e.g. macOS LoginWindow session
        // restore launching granny.app alongside the RunAtLoad LaunchAgent):
        // if another instance already owns engine.sock, hand focus to it and
        // exit instead of staying alive with a dead DecisionServer.
        if let peer = livePeerApplication() {
            if ProcessInfo.processInfo.environment[GrannyEnv.showWindow] == "1" {
                peer.activate()
            }
            exit(0)
        }
        // Regular (not accessory): granny keeps a Dock icon, so hiding a
        // window never leaves her unreachable - click the icon to get the
        // greeting / task list back.
        NSApp.setActivationPolicy(.regular)
        Notifier.shared.start()
        // Clicking a banner (the pomodoro's bell above all) brings granny and
        // her notebook forward, so the round can be answered there.
        Notifier.shared.onOpen = { [weak self] in self?.presentInitialWindow() }
        buildMainMenu()
        context.scheduler.onGreetingNeeded = { [weak self] in
            self?.context.pushDayWoke()
            self?.remindIntake()
        }
        context.scheduler.onPhaseChanged = { [weak context] phase in
            context?.viewModel.phase = phase
        }
        context.scheduler.onStreakEvent = { [weak self] event in
            guard let self else { return }
            // The task list can be open across midnight; refresh the badge
            // before the notification lands.
            self.context.viewModel.refresh(from: self.context)
            switch event {
            case .kept(let count):
                self.announceStreak(
                    kept: true, count: count, template: GrannyLines.streakUp(count: count))
            case .lost(let days):
                self.announceStreak(
                    kept: false, count: days, template: GrannyLines.streakLost(days: days))
            }
        }
        context.start()
        setupStatusItem()
        observeWake()
        if context.needsSetupKey {
            postNotification(body: GrannyLines.setupKeyReminder)
        }
        // Settings' Relaunch marks the child so granny comes back with her
        // notebook on screen; a login-agent start stays quiet.
        if ProcessInfo.processInfo.environment[GrannyEnv.showWindow] == "1", window == nil {
            presentInitialWindow()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        context.stop()
    }

    func application(_ app: NSApplication, shouldSaveApplicationState coder: NSCoder) -> Bool {
        false
    }

    func application(_ app: NSApplication, shouldRestoreApplicationState coder: NSCoder) -> Bool {
        false
    }

    private func livePeerApplication() -> NSRunningApplication? {
        guard let bundleID = Bundle.main.bundleIdentifier,
              EngineServer.isSocketLive(at: GrannyPaths.engineSocketURL)
        else { return nil }
        let myPID = ProcessInfo.processInfo.processIdentifier
        return NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first { $0.processIdentifier != myPID && !$0.isTerminated }
    }

    /// The streak notification: granny's own line from the model tier when
    /// it answers, the template otherwise - a notification never waits on a
    /// slow model.
    private func announceStreak(kept: Bool, count: Int, template: String) {
        Task { [weak self] in
            let line = await self?.context.engine.streakLine(kept: kept, count: count)
            await MainActor.run {
                postNotification(body: line ?? template)
            }
        }
    }

    /// Greeting while the day's list is still empty, the task list otherwise.
    private func presentInitialWindow() {
        let (state, phase) = context.snapshot()
        if phase == .awaitingTasks || state.tasks.isEmpty {
            presentGreeting(force: true)
        } else {
            presentTasks()
        }
    }

    /// An accessory app has no visible menu bar, but Edit key equivalents
    /// (Cmd+V and friends) only route through the main menu, so the greeting
    /// TextEditor needs one to accept paste.
    private func buildMainMenu() {
        let mainMenu = NSMenu()

        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About Granny Agent", action: nil, keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Granny Agent", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let appItem = NSMenuItem()
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let editItem = NSMenuItem()
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        NSApp.mainMenu = mainMenu
    }

    /// Opening an already-running app again should surface what is already
    /// open - a dock click after a trip to another app must leave settings
    /// as settings and the notebook as the notebook. Only an app with no
    /// window at all (closed, or started quietly at login) falls back to the
    /// greeting / task list.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            if window.isVisible || window.isMiniaturized {
                window.makeKeyAndOrderFront(nil)
                return true
            }
        }
        presentInitialWindow()
        return true
    }

    /// The morning intake is a lock: while the day's list is unwritten
    /// granny may not be hidden, so Cmd+H is undone on the spot (the same
    /// notebook, not a fresh one - half-typed lines survive).
    func applicationDidHide(_ notification: Notification) {
        guard context.phase() == .awaitingTasks else { return }
        NSApp.unhide(nil)
        window?.deminiaturize(nil)
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let label = "granny"
        item.button?.image = statusMark()
        item.button?.toolTip = label
        item.button?.setAccessibilityLabel(label)
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        statusItem = item
    }

    /// The drawing grid the mark is laid out on; `statusMarkSize` scales it.
    private static let markGrid: CGFloat = 18
    /// 22pt, the height the neighbours in the bar sit at.
    private static let statusMarkSize: CGFloat = 22

    /// granny's face in the bar: a round head with the bob and the bun, the
    /// glasses and the smile low. The glasses are what make her old rather
    /// than an auntie - a bun alone reads young at any size. Drawn black and
    /// marked as a template, so the bar paints it white or ink.
    private func statusMark(size: CGFloat = AppDelegate.statusMarkSize) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { _ in
            let scale = size / AppDelegate.markGrid
            let centre = AppDelegate.markGrid / 2
            let headY: CGFloat = 7
            let head = NSPoint(x: centre, y: headY)
            let headRadius: CGFloat = 5.4
            let headStroke: CGFloat = 1.4
            let bobRadius: CGFloat = 4.7
            let bobStroke: CGFloat = 1.9
            let bunSize: CGFloat = 4.2
            let bunY: CGFloat = 11.1
            let lensSize: CGFloat = 3
            let lensOffset: CGFloat = 2.3
            let lensY: CGFloat = 5.1
            let lensStroke: CGFloat = 1
            let bridgeStroke: CGFloat = 0.9
            let mouthY: CGFloat = 3.6
            let mouthRadius: CGFloat = 1.2
            let mouthStroke: CGFloat = 1.1
            let smile: (from: CGFloat, to: CGFloat) = (200, 340)
            let bob: (from: CGFloat, to: CGFloat) = (160, 20)

            NSColor.black.setFill()
            NSColor.black.setStroke()

            func oval(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) {
                NSBezierPath(ovalIn: NSRect(
                    x: x * scale, y: y * scale,
                    width: width * scale, height: height * scale)).fill()
            }
            func ring(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat,
                      width stroke: CGFloat) {
                let path = NSBezierPath(ovalIn: NSRect(
                    x: x * scale, y: y * scale,
                    width: width * scale, height: height * scale))
                path.lineWidth = stroke * scale
                path.stroke()
            }
            func arc(
                _ centre: NSPoint, _ radius: CGFloat,
                _ from: CGFloat, _ to: CGFloat, width: CGFloat, clockwise: Bool = false
            ) {
                let path = NSBezierPath()
                path.appendArc(
                    withCenter: NSPoint(x: centre.x * scale, y: centre.y * scale),
                    radius: radius * scale,
                    startAngle: from, endAngle: to, clockwise: clockwise)
                path.lineWidth = width * scale
                path.lineCapStyle = .round
                path.stroke()
            }

            arc(head, headRadius, 0, 360, width: headStroke)
            arc(head, bobRadius, bob.from, bob.to, width: bobStroke, clockwise: true)
            oval(centre - bunSize / 2, bunY, bunSize, bunSize)

            ring(centre - lensOffset - lensSize / 2, lensY, lensSize, lensSize,
                 width: lensStroke)
            ring(centre + lensOffset - lensSize / 2, lensY, lensSize, lensSize,
                 width: lensStroke)
            let bridge = NSBezierPath()
            bridge.move(to: NSPoint(
                x: (centre - lensOffset + lensSize / 2) * scale,
                y: (lensY + lensSize / 2) * scale))
            bridge.line(to: NSPoint(
                x: (centre + lensOffset - lensSize / 2) * scale,
                y: (lensY + lensSize / 2) * scale))
            bridge.lineWidth = bridgeStroke * scale
            bridge.stroke()

            arc(NSPoint(x: centre, y: mouthY), mouthRadius, smile.from, smile.to,
                width: mouthStroke)
            return true
        }
        image.isTemplate = true
        return image
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        addRoundRow(to: menu)
        menu.addItem(.separator())
        let (state, phase) = context.snapshot()
        let streak = displayStreak(state: state)
        let title = "\(GrannyLines.statusPrefix): \(phase.rawValue)\(state.dayOff ? " \(GrannyLines.dayOffTag)" : "")\(streak >= 2 ? " · 🔥 \(streak)" : "")"
        let status = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        menu.addItem(.separator())
        add(menu, "\(GrannyLines.tasksTitle)…", #selector(showTasks), "t")
        add(menu, GrannyLines.menuTodayList, #selector(showGreeting), "n")
        add(menu, GrannyLines.menuSchedule, #selector(showSchedule), "h")
        if state.dayOff {
            add(menu, GrannyLines.menuBackToWork, #selector(resumeWork), "d")
        } else {
            add(menu, GrannyLines.menuDayOff, #selector(takeDayOff), "d")
        }
        add(menu, GrannyLines.menuTestURL, #selector(testURL), "u")
        menu.addItem(.separator())
        add(menu, GrannyLines.menuSettings, #selector(showSettings), ",")
        add(menu, GrannyLines.menuInstallHelper, #selector(installHelper), "")
        if !context.extensionInstalled {
            add(menu, GrannyLines.menuInstallExtension, #selector(installExtension), "")
        }
        add(menu, GrannyLines.menuOpenConfig, #selector(openConfig), "")
        if let update = context.availableUpdate {
            add(menu, "\(GrannyLines.menuUpdateAvailable) (v\(update.version))", #selector(installUpdate), "g")
        }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: GrannyLines.menuQuit, action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    /// The tomato at the top of the menu: starting a round should not cost
    /// opening the notebook first.
    private func addRoundRow(to menu: NSMenu) {
        let viewModel = context.viewModel
        let row = MenuRoundView(
            width: 280,
            stage: viewModel.pomodoroStage,
            index: viewModel.pomodoroIndex,
            remaining: viewModel.pomodoroRemaining,
            total: viewModel.pomodoroTotal,
            running: viewModel.pomodoroRunning,
            onToggle: { [weak self] in
                self?.context.togglePomodoro()
                self?.statusItem?.menu?.cancelTracking()
            })
        let item = NSMenuItem()
        item.view = row
        menu.addItem(item)
    }

    private func add(_ menu: NSMenu, _ title: String, _ action: Selector, _ key: String) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        menu.addItem(item)
    }

    private func observeWake() {
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
    }

    @objc private func didWake() {
        context.scheduler.tick()
    }

    // MARK: - Actions

    @objc private func showTasks() { presentTasks() }
    @objc private func showGreeting() { presentGreeting(force: true) }
    @objc private func takeDayOff() { confirmDayOff() }
    @objc private func resumeWork() { context.clearDayOff() }

    @objc private func testURL() {
        let alert = NSAlert()
        alert.messageText = GrannyLines.testURLTitle
        alert.informativeText = GrannyLines.testURLBody
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = "https://facebook.com"
        alert.accessoryView = field
        alert.addButton(withTitle: GrannyLines.judgeButton)
        alert.addButton(withTitle: GrannyLines.cancelButton)
        guard alert.runModal() == .alertFirstButtonReturn, !field.stringValue.isEmpty else { return }
        let url = field.stringValue
        Task { [weak self] in
            guard let self else { return }
            let (state, phase) = self.context.snapshot()
            let decision = await self.context.engine.decide(url: url, title: nil, tasks: state.tasks, phase: phase)
            await MainActor.run {
                let result = NSAlert()
                result.messageText = "\(decision.action.rawValue) (\(decision.source))"
                result.informativeText = [decision.message, decision.reason]
                    .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
                result.runModal()
            }
        }
    }

    @objc private func installHelper() { context.installHelper() }

    /// Pilot onboarding for the extension: the dialog explains both consent
    /// paths, then opens the browser's extensions page or the packaged
    /// folder. Safari's final toggle is Apple's consent step, so it stays
    /// manual.
    @objc private func installExtension() {
        let alert = NSAlert()
        alert.messageText = GrannyLines.extensionInstallTitle
        alert.informativeText = GrannyLines.extensionInstallSteps
        alert.addButton(withTitle: GrannyLines.extensionOpenGuide)
        alert.addButton(withTitle: GrannyLines.extensionOpenSettings)
        alert.addButton(withTitle: GrannyLines.extensionShowFolder)
        alert.addButton(withTitle: GrannyLines.cancelButton)
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            NSWorkspace.shared.open(ExtensionCheck.guideURL)
        case .alertSecondButtonReturn:
            prepareExtensionFolder()
            openBrowserExtensionSettings()
        case .alertThirdButtonReturn:
            prepareExtensionFolder()
        default: break
        }
    }

    private var openTool: String {
        ProcessInfo.processInfo.environment[GrannyEnv.openTool] ?? "/usr/bin/open"
    }

    /// Copies the packaged extension out of the app bundle: a first-time
    /// user cannot navigate into a .app in the Load-unpacked picker, and
    /// ~/Applications is one click away. Reveals the copy in Finder.
    @discardableResult
    private func prepareExtensionFolder() -> URL? {
        guard let source = Bundle.main.resourceURL?.appendingPathComponent("extension"),
              FileManager.default.fileExists(atPath: source.path) else {
            showAlert(title: GrannyLines.extensionInstallTitle, body: GrannyLines.extensionFolderMissing)
            return nil
        }
        let destination = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications/granny-extension", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.copyItem(at: source, to: destination)
        } catch {
            showAlert(title: GrannyLines.extensionInstallTitle, body: GrannyLines.extensionFolderMissing)
            return nil
        }
        revealInFinder(destination)
        return destination
    }

    private func revealInFinder(_ url: URL) {
        // `open -R` is the reliable reveal: NSWorkspace's file-viewer calls
        // did nothing on the pilot machines.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: openTool)
        process.arguments = ["-R", url.path]
        try? process.run()
    }

    private func openBrowserExtensionSettings() {
        let browsers = [
            ("com.google.Chrome", "Google Chrome"),
            ("com.brave.Browser", "Brave Browser"),
            ("com.microsoft.edgemac", "Microsoft Edge"),
            ("company.thebrowser.Browser", "Arc"),
            ("org.chromium.Chromium", "Chromium"),
        ]
        for (bundleID, name) in browsers
        where NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) != nil {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: openTool)
            process.arguments = ["-a", name, "chrome://extensions"]
            try? process.run()
            return
        }
        // No Chromium-family browser installed: Safari's Extensions pane is
        // the only host, and macOS gives no deep link to it.
        if let safari = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Safari") {
            NSWorkspace.shared.openApplication(at: safari, configuration: .init(), completionHandler: nil)
        }
    }

    @objc private func showSettings() {
        openMain(on: .settings)
    }

    @objc private func showSchedule() {
        openMain(on: .timetable)
    }

    /// One window, opened straight onto a tab: a second window meant leaving
    /// the notebook behind every time a key was pasted.
    private func openMain(on tab: GrannyTab) {
        if windowKind == .main, let window, window.isVisible {
            tabs.current = tab
            window.makeKeyAndOrderFront(nil)
            return
        }
        presentTasks()
        tabs.current = tab
    }

    private func presentChallenge(_ question: String) {
        let alert = NSAlert()
        alert.messageText = GrannyLines.challengeTitle
        alert.informativeText = question
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        alert.accessoryView = field
        alert.addButton(withTitle: GrannyLines.answerButton)
        alert.addButton(withTitle: GrannyLines.cancelButton)
        guard alert.runModal() == .alertFirstButtonReturn, !field.stringValue.isEmpty else { return }
        context.answerChallenge(field.stringValue)
    }

    private func confirmDayOff() {
        let alert = NSAlert()
        alert.messageText = GrannyLines.grannyAsks
        alert.informativeText = GrannyLines.dayOffConfirm()
        alert.addButton(withTitle: GrannyLines.agreeButton)
        alert.addButton(withTitle: GrannyLines.backButton)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        context.setDayOff()
    }

    private func offerRelaunch() {
        let alert = NSAlert()
        alert.messageText = GrannyLines.savedTitle
        alert.informativeText = GrannyLines.relaunchBody
        alert.addButton(withTitle: GrannyLines.relaunchNow)
        alert.addButton(withTitle: GrannyLines.relaunchLater)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        relaunch()
    }

    private func relaunch() {
        try? updater.relaunch(currentBundle: Bundle.main.bundleURL)
        NSApp.terminate(nil)
    }

    private func showAlert(title: String, body: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = body
        alert.runModal()
    }

    @objc private func openConfig() { NSWorkspace.shared.open(GrannyPaths.configURL) }

    /// Installs the release behind the menu item: brew-managed copies are
    /// upgraded by brew, everything else swaps its bundle from the release
    /// zip. Either way granny comes back on the new version.
    @objc private func installUpdate() {
        guard let update = context.availableUpdate else { return }
        let confirm = NSAlert()
        confirm.messageText = GrannyLines.updateAvailable(version: update.version)
        confirm.informativeText = GrannyLines.updateConfirm(version: update.version)
        confirm.addButton(withTitle: GrannyLines.updateNowButton)
        confirm.addButton(withTitle: GrannyLines.cancelButton)
        guard confirm.runModal() == .alertFirstButtonReturn else { return }

        postNotification(body: GrannyLines.updateStarted(version: update.version))
        updater.install(version: update.version, currentBundle: Bundle.main.bundleURL) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(.upgradedByBrew):
                self.relaunch()
            case .success(.willSwap):
                NSApp.terminate(nil)
            case .failure(let error):
                self.showAlert(title: GrannyLines.updateFailed, body: GrannyLines.updateFailure(error))
                NSWorkspace.shared.open(update.url)
            }
        }
    }

    // MARK: - Windows

    private enum WindowKind {
        case greeting
        /// The one window: notebook, timetable and settings are tabs.
        case main
    }

    /// Which tab the window is on, so the menu can open it in the right place.
    private let tabs = GrannyTabs()

    /// What the current window holds. The intake lock needs it: a visible
    /// window only counts as the notebook when it is the notebook tab.
    private var windowKind: WindowKind?

    /// How long the yellow button buys before the intake reminder returns.
    private static let intakeSnooze: TimeInterval = 5 * 60
    /// Set when the user minimizes the intake notebook; the reminder stays
    /// parked until it expires.
    private var intakeSnoozeUntil: Date?

    /// Keeps the intake notebook on screen while the day's list is still
    /// unwritten. The notebook itself is left alone - re-presenting every
    /// tick would wipe half-typed lines and steal focus - while a closed
    /// window, an empty Today list (the last task was dropped, or the day
    /// rolled over), comes back as the notebook. Settings counts as open:
    /// it was reached from the greeting, and the notebook returns when it
    /// closes. The yellow button parks the reminder for `intakeSnooze`.
    private func remindIntake() {
        guard let window else {
            presentGreeting(force: true)
            return
        }
        if window.isMiniaturized {
            let deadline = intakeSnoozeUntil ?? Date().addingTimeInterval(Self.intakeSnooze)
            intakeSnoozeUntil = deadline
            guard Date() >= deadline else { return }
            intakeSnoozeUntil = nil
            window.deminiaturize(nil)
            window.makeKeyAndOrderFront(nil)
            return
        }
        guard window.isVisible else {
            intakeSnoozeUntil = nil
            presentGreeting(force: true)
            return
        }
        intakeSnoozeUntil = nil
        // A window on the timetable is still a window with no list, but
        // replacing it would take an unsaved timetable with it: bring the
        // notebook tab forward instead.
        if windowKind == .main, tabs.current != .notebook {
            tabs.current = .notebook
            return
        }
        if windowKind == .main, windowKind != .greeting,
           IntakePrompt.shouldAsk(
               tasksEmpty: context.store.state.tasks.isEmpty,
               carriedEmpty: context.store.state.carried.isEmpty,
               greeted: context.store.state.greeted,
               hasDraft: context.hasDraft) {
            // The day rolled over under an open notebook: an empty list is not
            // an answer to "what are today's tasks", so granny asks. Not
            // forced - once a day is enough, and a draft blocks it above.
            presentGreeting()
            return
        }
        if windowKind != .greeting, windowKind != .main {
            presentGreeting(force: true)
        }
    }

    private func presentGreeting(force: Bool = false) {
        guard force || !context.store.state.greeted else { return }
        context.markGreeted()
        let view = GreetingView(
            needsSetup: context.needsSetupKey,
            needsHelper: !context.helperInstalled,
            carried: context.store.state.carried.map(\.title),
            streak: displayStreak(state: context.store.state),
            onOpenSettings: { [weak self] in self?.openMain(on: .settings) },
            onInstallHelper: { [weak self] in self?.context.installHelper() },
            onSave: { [weak self] text in
                self?.window?.close()
                self?.context.submitTasks(text) { [weak self] question in
                    self?.presentChallenge(question)
                }
            },
            onDayOff: { [weak self] in
                self?.window?.close()
                self?.confirmDayOff()
            },
            onEatFrogs: { [weak self] in
                guard let self else { return }
                guard self.context.eatCarriedFrogs() else { return }
                self.window?.close()
                self.presentTasks()
            })
        show(view, title: GrannyLines.windowTitle, styleMask: [.titled, .miniaturizable, .resizable])
        window?.setContentSize(NSSize(width: 530, height: context.needsSetupKey ? 540 : 480))
        window?.minSize = NSSize(width: 520, height: 420)
        windowKind = .greeting
        // AppKit makes the Stage Manager behaviors mutually exclusive, so
        // the green button's standard expand glyph (only full-screen-capable
        // windows get it) has a price: during the intake lock, when the
        // notebook *is* the point, it opts into full screen and may take the
        // stage. Outside the lock it keeps .canJoinAllApplications, like the
        // task list and settings, and never displaces the current app set.
        if context.phase() == .awaitingTasks {
            window?.level = .floating
            window?.collectionBehavior = [.moveToActiveSpace, .fullScreenPrimary]
        } else {
            window?.collectionBehavior = [.moveToActiveSpace, .canJoinAllApplications]
        }
    }

    private func presentTasks() {
        context.viewModel.refresh(from: context)
        let view = GrannyRootView(
            context: context,
            tabs: tabs,
            viewModel: context.viewModel,
            onScheduleSave: { [weak self] slots, tags in
                guard let self else { return }
                do {
                    try self.context.saveSchedule(slots, tags: tags)
                    self.tabs.current = .notebook
                } catch {
                    self.showAlert(title: GrannyLines.configSaveFailed,
                                   body: error.localizedDescription)
                }
            },
            onSettingsSave: { [weak self] updated in
                // Settings edits a launch-time copy and writes it whole; the
                // timetable it holds is that same old copy, so the live one
                // wins - otherwise saving a key would revert the day.
                var updated = updated
                updated.schedule = self?.context.schedule.slots ?? updated.schedule
                updated.tags = self?.context.tags ?? updated.tags
                do {
                    try updated.save()
                    GrannyLines.language = updated.language
                    GrannyTheme.configure(appearance: updated.appearance)
                    self?.offerRelaunch()
                } catch {
                    self?.showAlert(title: GrannyLines.configSaveFailed,
                                    body: error.localizedDescription)
                }
            })
        show(view, title: GrannyLines.windowTitle,
             styleMask: [.titled, .closable, .miniaturizable, .resizable])
        window?.setContentSize(NSSize(width: 760, height: 620))
        window?.minSize = NSSize(width: 640, height: 520)
        windowKind = .main
        tabs.current = .notebook
    }

    private func show<Content: View>(_ view: Content, title: String, styleMask: NSWindow.StyleMask) {
        window?.close()
        let newWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 420),
            styleMask: styleMask.union(.fullSizeContentView),
            backing: .buffered,
            defer: false)
        newWindow.title = title
        newWindow.appearance = GrannyTheme.windowAppearance
        // Transparent so the glass backdrop (or the parchment below macOS 26)
        // shows through instead of an opaque slab. fullSizeContentView lets
        // that backdrop reach under the titlebar, so the top bar is tinted
        // like the rest of the window instead of showing the desktop raw.
        newWindow.isOpaque = false
        newWindow.backgroundColor = .clear
        // The system titlebar keeps its own scroll-edge material: settings'
        // scroll view passes under it, and a fully transparent bar would let
        // the text collide with the title.
        newWindow.titlebarAppearsTransparent = false
        // No title: the window is the day, and the pill below says which
        // page of it. The mark lives in that pill, not up here.
        newWindow.titleVisibility = .hidden
        newWindow.contentView = NSHostingView(rootView: view)
        newWindow.setContentSize(newWindow.contentView?.fittingSize ?? NSSize(width: 560, height: 420))
        newWindow.center()
        // A summoned window belongs to the space the user is on and stays
        // there: floating/all-spaces made granny ride along every Space and
        // stay above whatever app the user switched to. `.moveToActiveSpace`
        // brings her to the current Space when summoned from another one,
        // and `.canJoinAllApplications` keeps Stage Manager from replacing
        // the current app's window set - granny opens beside Terminal, not
        // in place of it. (Implying full-screen auxiliary, it is exclusive
        // with .fullScreenAuxiliary.)
        newWindow.level = .normal
        newWindow.collectionBehavior = [.moveToActiveSpace, .canJoinAllApplications]
        newWindow.isRestorable = false
        newWindow.isReleasedWhenClosed = false
        newWindow.makeKeyAndOrderFront(nil)
        newWindow.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
        window = newWindow
    }
}
