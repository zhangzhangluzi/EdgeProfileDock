import AppKit
import ApplicationServices
import Combine
import OSLog

struct ProfileOpenRetry {
    enum Action { case focusExisting, reloadProfiles }

    static func action(existingOnly: Bool, request: UUID, latest: UUID, enabled: Bool) -> Action? {
        guard existingOnly else { return .reloadProfiles }
        return enabled && request == latest ? .focusExisting : nil
    }

    private var retried = false

    mutating func take(for result: WindowDock.OpenResult, remaining: TimeInterval) -> Bool {
        guard !retried, result == .unavailable, remaining >= 0.5 else { return false }
        retried = true
        return true
    }
}

struct LauncherRetryState {
    private(set) var attempts = 0
    private(set) var retryAfter: TimeInterval = 0

    var exhausted: Bool { attempts >= 3 }

    mutating func recordFailure(at time: TimeInterval) {
        attempts += 1
        retryAfter = time + (attempts == 1 ? 1 : 4)
    }

    func canRetry(at time: TimeInterval) -> Bool {
        !exhausted && time >= retryAfter
    }
}

struct UnrecognizedProfileRefresh {
    private var requestedNames: Set<String> = []

    mutating func shouldReadProfiles(for names: Set<String>) -> Bool {
        guard !names.isSubset(of: requestedNames) else { return false }
        requestedNames.formUnion(names)
        return true
    }
}

@MainActor
final class ProfileWindowMonitor: ObservableObject {
    typealias ProfileResult = Result<[EdgeProfile], ProfileReaderError>

    private struct ProfileLoad {
        let token = UUID()
        var completions: [(ProfileResult) -> Void] = []
    }

    @Published var isEnabled: Bool {
        didSet {
            guard oldValue != isEnabled else { return }
            defaults.set(isEnabled, forKey: "ShowProfileWindowIcons")
            updateMonitoring()
        }
    }
    @Published private(set) var hasAccessibility: Bool
    @Published private(set) var displayedCount = 0
    @Published private(set) var supportsWindowIcons = false
    @Published private(set) var failedCount = 0

    private let defaults: UserDefaults
    private let accessibilityCheck: () -> Bool
    private var launchers: [String: CreatedLauncher] = [:]
    private var profileResults: [EdgeBrowser: ProfileResult] = [:]
    private var profileLoads: [EdgeBrowser: ProfileLoad] = [:]
    private var unrecognizedProfileRefreshes: [EdgeBrowser: UnrecognizedProfileRefresh] = [:]
    private var profileReadsSuspended = false
    private var trackers: [EdgeBrowser: EdgeWindows] = [:]
    private var snapshots: [EdgeBrowser: Set<String>] = [:]
    private var scanning: [EdgeBrowser: UUID] = [:]
    private var rescan: Set<EdgeBrowser> = []
    private var recovering: Set<EdgeBrowser> = []
    private var followingUp: Set<EdgeBrowser> = []
    private var desired: Set<String> = []
    private var running: [String: NSRunningApplication] = [:]
    private var pending: Set<String> = []
    private var closing: Set<String> = []
    private lazy var quitServer = ProfileQuitServer { [weak self] pid, reply in
        guard let self else { reply(.unavailable); return }
        self.closeProfileRequest(from: pid, reply: reply)
    }
    private var failed: [String: LauncherRetryState] = [:]
    private var timer: Timer?
    private(set) var isObservingEvents = false
    private var refreshWork: DispatchWorkItem?
    private var followUpsRemaining = 3
    private var showingFocusError = false
    private var latestOpen = UUID()
    private let focusLog = Logger(subsystem: "com.local.EdgeProfileDock", category: "focus")
    /// 首次读取资料完成、启动器列表就绪前收到的打开请求。
    private var configured = false
    private var waitingRequests: [Notification] = []
    var onProfilesChanged: ((EdgeBrowser, ProfileResult) -> Void)?
    var onNeedsAttention: ((EdgeBrowser) -> Void)?

    init(defaults: UserDefaults = .standard, accessibilityCheck: @escaping () -> Bool = AXIsProcessTrusted) {
        self.defaults = defaults
        self.accessibilityCheck = accessibilityCheck
        isEnabled = defaults.bool(forKey: "ShowProfileWindowIcons")
        hasAccessibility = accessibilityCheck()
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.25)
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(openProfileRequest(_:)), name: WindowDock.openProfileNotification,
            object: nil, suspensionBehavior: .deliverImmediately
        )
        // 系统在辅助功能授权变化时发出此通知，比定时检查更及时，也省去频繁唤醒。
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(accessibilityChanged(_:)), name: Notification.Name("com.apple.accessibility.api"),
            object: nil, suspensionBehavior: .deliverImmediately
        )
    }

    deinit {
        timer?.invalidate()
        refreshWork?.cancel()
        DistributedNotificationCenter.default().removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    @objc private func accessibilityChanged(_ notification: Notification) {
        // 通知可能早于授权状态写入，稍后再读。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.checkAccessibility() }
    }

    func configure(_ launchers: [CreatedLauncher]) {
        var tracked: [String: CreatedLauncher] = [:]
        for launcher in launchers {
            if let id = LauncherBuilder.windowDockIdentifier(for: launcher) {
                tracked[id] = launcher
            }
        }
        self.launchers = tracked
        supportsWindowIcons = !tracked.isEmpty
        failed.removeAll()
        updateFailedCount()
        if !configured {
            configured = true
            let waiting = waitingRequests
            waitingRequests.removeAll()
            waiting.forEach(openProfileRequest)
        }
        updateMonitoring()
    }

    var activityDescription: String {
        guard isEnabled else { return "监听已暂停" }
        guard hasAccessibility else { return "等待辅助功能授权" }
        guard supportsWindowIcons else { return "等待创建资料启动器" }
        if failedCount > 0 { return "\(failedCount) 个资料图标启动失败 · 请刷新资料" }
        return "正在监听 · \(displayedCount) 个资料图标"
    }

    func openAccessibilitySettings() {
        if let settings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(settings)
        }
    }

    func requestAccessibility() {
        let flag = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        updateAccessibility(AXIsProcessTrustedWithOptions([flag: true] as CFDictionary))
    }

    func checkAccessibility() {
        updateAccessibility(accessibilityCheck())
    }

    func cachedProfiles(for browser: EdgeBrowser) -> ProfileResult? { profileResults[browser] }

    func loadProfiles(for browser: EdgeBrowser, then completion: ((ProfileResult) -> Void)? = nil) {
        guard !profileReadsSuspended else { return }
        if profileLoads[browser] != nil {
            if let completion { profileLoads[browser]?.completions.append(completion) }
            return
        }
        var load = ProfileLoad()
        if let completion { load.completions.append(completion) }
        profileLoads[browser] = load
        let token = load.token
        Task { [weak self] in
            let result = await ProfileReader.loadInBackground(for: browser)
            guard let self, self.profileLoads[browser]?.token == token,
                  let finished = self.profileLoads.removeValue(forKey: browser) else { return }
            let previous = self.profileResults.updateValue(result, forKey: browser)
            if previous != result {
                if case .failure = result { self.removeTracker(for: browser) }
                self.onProfilesChanged?(browser, result)
                if self.isEnabled { self.scheduleRefresh() }
            }
            finished.completions.forEach { $0(result) }
        }
    }

    func suspendProfileReads() {
        profileReadsSuspended = true
        profileLoads.removeAll()
        profileResults.removeAll()
        unrecognizedProfileRefreshes.removeAll()
    }

    func resumeProfileReads() {
        profileReadsSuspended = false
        if isEnabled { scheduleRefresh() }
    }

    func refreshIcons(for launchers: [CreatedLauncher]) {
        for launcher in launchers {
            if let id = LauncherBuilder.windowDockIdentifier(for: launcher), let app = running[id], app.terminate() {
                running.removeValue(forKey: id)
            }
        }
        refresh()
        scheduleRefresh()
    }

    private func updateAccessibility(_ trusted: Bool) {
        if hasAccessibility != trusted { hasAccessibility = trusted }
        if !trusted {
            stopTracking()
        } else if configured && isEnabled {
            scheduleRefresh()
        }
    }

    private func updateMonitoring() {
        guard isEnabled, configured else {
            stopTracking()
            DistributedNotificationCenter.default().removeObserver(self, name: WindowDock.focusNotification, object: nil)
            NSWorkspace.shared.notificationCenter.removeObserver(self)
            isObservingEvents = false
            failed.removeAll()
            updateFailedCount()
            return
        }

        if !isObservingEvents {
            DistributedNotificationCenter.default().addObserver(
                self, selector: #selector(focusRequest(_:)), name: WindowDock.focusNotification,
                object: nil, suspensionBehavior: .deliverImmediately
            )
            for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
                         NSWorkspace.didWakeNotification, NSWorkspace.activeSpaceDidChangeNotification] {
                NSWorkspace.shared.notificationCenter.addObserver(
                    self, selector: #selector(workspaceChanged(_:)), name: name, object: nil
                )
            }
            isObservingEvents = true
        }
        refresh()
    }

    @objc private func workspaceChanged(_ notification: Notification) {
        guard hasAccessibility, !launchers.isEmpty else { return }
        if notification.name == NSWorkspace.didLaunchApplicationNotification ||
            notification.name == NSWorkspace.didTerminateApplicationNotification {
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  let browser = launchers.values.first(where: { $0.browser.bundleIdentifier == app.bundleIdentifier })?.browser
            else { return }
            if notification.name == NSWorkspace.didLaunchApplicationNotification,
               profileResults[browser] == .failure(.localStateMissing) {
                profileResults.removeValue(forKey: browser)
            }
        }
        scheduleRefresh()
    }

    private func scheduleRefresh() {
        followUpsRemaining = 3
        enqueueRefresh(after: 0.15)
    }

    private func enqueueRefresh(after delay: TimeInterval) {
        guard refreshWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.refreshWork = nil
            self?.refresh()
        }
        refreshWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    var fallbackInterval: TimeInterval? { timer?.timeInterval }

    static func fallbackInterval(trackingWindows: Bool, needsRecovery: Bool) -> TimeInterval? {
        guard trackingWindows else { return nil }
        return needsRecovery ? 2.5 : 60
    }

    private func setFallbackInterval(_ interval: TimeInterval?) {
        guard timer?.timeInterval != interval else { return }
        timer?.invalidate()
        timer = nil
        guard let interval else { return }
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
        timer.tolerance = interval / 12
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func refresh() {
        guard isEnabled, configured else { return }
        guard hasAccessibility else {
            stopTracking()
            return
        }

        let browsers = Set(launchers.values.map(\.browser))
        for browser in EdgeBrowser.allCases {
            guard browsers.contains(browser),
                  let app = NSRunningApplication.runningApplications(withBundleIdentifier: browser.bundleIdentifier)
                      .first(where: { !$0.isTerminated }) else {
                removeTracker(for: browser)
                continue
            }
            if profileResults[browser] == nil { loadProfiles(for: browser) }
            guard case .success(let profiles) = profileResults[browser] else { continue }
            let tracker = tracker(for: browser, application: app)
            guard scanning[browser] == nil else {
                rescan.insert(browser)
                continue
            }
            let scan = UUID()
            scanning[browser] = scan
            Task { [weak self] in
                let result = await tracker.scan(profiles: profiles)
                guard let self, self.isEnabled, self.trackers[browser] === tracker,
                      self.scanning[browser] == scan else { return }
                self.scanning.removeValue(forKey: browser)
                if case .failure(.accessibilityRequired) = result {
                    self.updateAccessibility(false)
                    return
                }
                if self.profileResults[browser] == .success(profiles) {
                    self.updateSnapshot(try? result.get(), for: browser)
                }
                if self.rescan.remove(browser) != nil { self.enqueueRefresh(after: 0.15) }
                self.updateDisplayedIcons()
            }
        }
        updateDisplayedIcons()
    }

    private func updateSnapshot(_ scan: WindowScan?, for browser: EdgeBrowser) {
        guard let scan else {
            recovering.insert(browser)
            return
        }
        snapshots[browser] = scan.directories
        if scan.observesWindowChanges { recovering.remove(browser) } else { recovering.insert(browser) }
        if scan.needsFollowUp { followingUp.insert(browser) } else { followingUp.remove(browser) }
        if unrecognizedProfileRefreshes[browser, default: UnrecognizedProfileRefresh()]
            .shouldReadProfiles(for: scan.unrecognizedProfileNames) {
            loadProfiles(for: browser)
        }
    }

    private func updateDisplayedIcons() {
        let displayed = Set(launchers.compactMap { id, launcher in
            snapshots[launcher.browser]?.contains(launcher.profileDirectory) == true ? id : nil
        })
        let waitingForLauncher = reconcile(displayed)
        let needsRecovery = !recovering.isEmpty
        setFallbackInterval(Self.fallbackInterval(
            trackingWindows: !trackers.isEmpty, needsRecovery: needsRecovery || waitingForLauncher
        ))
        if needsRecovery || !followingUp.isEmpty || waitingForLauncher {
            // 窗口创建通知有时早于工具栏出现。
            if followUpsRemaining > 0 && refreshWork == nil {
                followUpsRemaining -= 1
                enqueueRefresh(after: 0.4)
            }
        } else {
            followUpsRemaining = 3
        }
    }

    private func stopTracking() {
        setFallbackInterval(nil)
        refreshWork?.cancel()
        refreshWork = nil
        EdgeBrowser.allCases.forEach { removeTracker(for: $0) }
        followUpsRemaining = 3
        reconcile([])
    }

    private func removeTracker(for browser: EdgeBrowser) {
        unrecognizedProfileRefreshes.removeValue(forKey: browser)
        trackers.removeValue(forKey: browser)
        snapshots.removeValue(forKey: browser)
        scanning.removeValue(forKey: browser)
        rescan.remove(browser)
        recovering.remove(browser)
        followingUp.remove(browser)
    }

    private func tracker(for browser: EdgeBrowser, application app: NSRunningApplication) -> EdgeWindows {
        if let tracker = trackers[browser], tracker.application.processIdentifier == app.processIdentifier {
            return tracker
        }
        removeTracker(for: browser)
        let tracker = EdgeWindows(application: app) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isEnabled else { return }
                self.scheduleRefresh()
            }
        }
        trackers[browser] = tracker
        return tracker
    }

    @discardableResult
    private func reconcile(_ ids: Set<String>) -> Bool {
        desired = ids
        failed = failed.filter { ids.contains($0.key) }
        updateFailedCount()
        for (id, app) in running where app.isTerminated || !ids.contains(id) {
            if closing.contains(id), !app.isTerminated { continue }
            if !app.isTerminated { app.terminate() }
            running.removeValue(forKey: id)
        }
        updateDisplayedCount()

        var waitingForLauncher = false
        for id in ids where running[id] == nil && !pending.contains(id) && !closing.contains(id) {
            if let retry = failed[id], !retry.canRetry(at: ProcessInfo.processInfo.systemUptime) {
                waitingForLauncher = waitingForLauncher || !retry.exhausted
                continue
            }
            guard let launcher = launchers[id] else { continue }
            let url = URL(fileURLWithPath: launcher.appPath)
            guard !NSRunningApplication.runningApplications(withBundleIdentifier: id).contains(where: { !$0.isTerminated }) else {
                waitingForLauncher = true
                continue
            }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            configuration.addsToRecentItems = false
            configuration.promptsUserIfNeeded = false
            configuration.arguments = [WindowDock.monitorArgument, String(ProcessInfo.processInfo.processIdentifier)]
            if let path = quitServer?.path { configuration.arguments.append(path) }
            pending.insert(id)
            NSWorkspace.shared.openApplication(at: url, configuration: configuration) { [weak self] app, error in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.pending.remove(id)
                    guard self.desired.contains(id), self.launchers[id]?.appPath == launcher.appPath else {
                        app?.terminate()
                        return
                    }
                    if error == nil, let app, !app.isTerminated {
                        self.failed.removeValue(forKey: id)
                        self.updateFailedCount()
                        self.running[id] = app
                        self.updateDisplayedCount()
                    } else {
                        var retry = self.failed[id] ?? LauncherRetryState()
                        retry.recordFailure(at: ProcessInfo.processInfo.systemUptime)
                        self.failed[id] = retry
                        self.updateFailedCount()
                        if !retry.exhausted { self.scheduleRefresh() }
                    }
                }
            }
        }
        return waitingForLauncher
    }

    private func updateDisplayedCount() {
        if displayedCount != running.count { displayedCount = running.count }
    }

    private func updateFailedCount() {
        let count = failed.values.filter(\.exhausted).count
        if failedCount != count { failedCount = count }
    }

    private func closeProfileRequest(from pid: pid_t, reply: @escaping (ProfileQuitResult) -> Void) {
        // 通过套接字的系统进程凭据查找本次运行的头像，关窗目标由管理工具决定。
        guard isEnabled,
              let id = running.first(where: { $0.value.processIdentifier == pid && !$0.value.isTerminated })?.key,
              let launcher = launchers[id], !closing.contains(id) else {
            reply(.unavailable)
            return
        }
        guard hasAccessibility else { reply(.accessibilityRequired); return }
        latestOpen = UUID()
        let browser = launcher.browser
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: browser.bundleIdentifier)
            .first(where: { !$0.isTerminated }) else {
            reply(.closed)
            return
        }
        guard case .success(let profiles) = profileResults[browser] else { reply(.unavailable); return }

        let tracker = tracker(for: browser, application: app)
        let deadline = ProcessInfo.processInfo.systemUptime + ProfileQuitChannel.closeTimeout
        closing.insert(id)
        Task { [weak self] in
            let result = await tracker.close(launcher.profileDirectory, profiles: profiles, deadline: deadline)
            if let self {
                self.closing.remove(id)
                if self.trackers[browser] === tracker {
                    if result == .closed {
                        self.snapshots[browser]?.remove(launcher.profileDirectory)
                        // 关闭前启动的扫描无法反映本次关窗。
                        self.scanning.removeValue(forKey: browser)
                    } else if result == .accessibilityRequired {
                        self.updateAccessibility(false)
                    }
                }
                if self.isEnabled { self.scheduleRefresh() } else { self.reconcile([]) }
            }
            reply(result)
        }
    }

    @objc private func openProfileRequest(_ notification: Notification) {
        guard let id = notification.object as? String,
              let token = notification.userInfo?["request"] as? String, UUID(uuidString: token) != nil,
              let pid = notification.userInfo?["pid"] as? NSNumber,
              let sender = NSRunningApplication(processIdentifier: pid.int32Value), !sender.isTerminated,
              sender.bundleIdentifier == id else { return }
        guard configured else {
            // 首次读取资料（可能在等系统授权弹窗）完成后才知道有哪些启动器。
            // 启动器最多等 3 秒回复，快到时间仍未就绪就打开管理窗说明原因。
            waitingRequests.append(notification)
            if waitingRequests.count == 1 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in self?.answerWaitingRequests() }
            }
            return
        }
        guard let launcher = launchers[id],
              sender.bundleURL?.resolvingSymlinksInPath().path ==
                  URL(fileURLWithPath: launcher.appPath).resolvingSymlinksInPath().path else { return }

        openProfile(launcher, existingOnly: false) { [weak self] result in
            self?.reply(to: token, result)
        }
    }

    private func answerWaitingRequests() {
        guard !configured, !waitingRequests.isEmpty else { return }
        let waiting = waitingRequests
        waitingRequests.removeAll()
        for notification in waiting {
            if let token = notification.userInfo?["request"] as? String { reply(to: token, .handled) }
        }
        onNeedsAttention?(.edge)
    }

    private func reply(to token: String, _ result: WindowDock.OpenResult) {
        DistributedNotificationCenter.default().postNotificationName(
            WindowDock.openProfileReply, object: token, userInfo: ["result": result.rawValue], deliverImmediately: true
        )
    }

    private func openProfile(
        _ launcher: CreatedLauncher, existingOnly: Bool, completion: @escaping (WindowDock.OpenResult) -> Void
    ) {
        let request = UUID()
        latestOpen = request
        func retryAction() -> ProfileOpenRetry.Action? {
            ProfileOpenRetry.action(
                existingOnly: existingOnly, request: request, latest: self.latestOpen, enabled: self.isEnabled
            )
        }
        let browser = launcher.browser
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: browser.bundleIdentifier)
            .first(where: { !$0.isTerminated }) else {
            if existingOnly { focusLog.error("Switch failed: browser closed") }
            completion(.browserClosed)
            return
        }

        let deadline = ProcessInfo.processInfo.systemUptime + 2.2
        var finished = false
        var waitingForProfiles = false
        func finish(_ result: WindowDock.OpenResult) {
            guard !finished else { return }
            finished = true
            if retryAction() == nil { completion(.handled); return }
            if existingOnly && result != .handled {
                self.focusLog.error("Switch failed: \(result.rawValue, privacy: .public), remaining ms: \(Int((deadline - ProcessInfo.processInfo.systemUptime) * 1000))")
            }
            completion(result)
        }

        // 回复时限单独由主线程控制。等待系统文件授权或浏览器 AX 调用时也能及时回复。
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, !finished else { return }
            if waitingForProfiles {
                finish(.handled)
                self.onNeedsAttention?(browser)
            } else {
                finish(.unavailable)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: timeout)

        var retry = ProfileOpenRetry()
        func open(_ result: ProfileResult) {
            guard !finished, retryAction() != nil else { return }
            waitingForProfiles = false
            guard case .success(let profiles) = result else {
                timeout.cancel()
                finish(.handled)
                self.onNeedsAttention?(browser)
                return
            }
            guard self.hasAccessibility else {
                timeout.cancel()
                finish(.accessibilityRequired)
                return
            }
            guard !app.isTerminated else {
                timeout.cancel()
                finish(.browserClosed)
                return
            }
            let tracker = self.tracker(for: browser, application: app)
            Task { [weak self] in
                guard !finished, retryAction() != nil else { return }
                let result = await tracker.open(
                    launcher.profileDirectory, profiles: profiles, existingOnly: existingOnly, deadline: deadline
                )
                guard !finished else { return }
                if let self, retryAction() != nil,
                   retry.take(for: result, remaining: deadline - ProcessInfo.processInfo.systemUptime) {
                    // 给 Edge 时间更新窗口列表，沿用第一次请求的截止时间。
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                        guard !finished, let action = retryAction() else { return }
                        if action == .focusExisting {
                            self.focusLog.notice("Retrying existing window after unavailable")
                            open(.success(profiles))
                        } else {
                            self.loadProfiles(for: browser, then: open)
                        }
                    }
                    return
                }
                timeout.cancel()
                finish(result)
                guard let self else { return }
                if result == .accessibilityRequired && self.trackers[browser] === tracker {
                    self.updateAccessibility(false)
                } else if self.isEnabled && self.hasAccessibility {
                    self.scheduleRefresh()
                }
            }
        }
        if let result = profileResults[browser] {
            if case .success(let profiles) = result,
               !profiles.contains(where: { $0.isAvailable && $0.directory == launcher.profileDirectory }) {
                waitingForProfiles = true
                loadProfiles(for: browser, then: open)
            } else {
                open(result)
            }
        } else {
            waitingForProfiles = true
            loadProfiles(for: browser, then: open)
        }
    }

    @objc private func focusRequest(_ notification: Notification) {
        guard isEnabled, let id = notification.object as? String, let launcher = launchers[id] else { return }
        openProfile(launcher, existingOnly: true) { [weak self] result in
            switch result {
            case .handled: break
            case .accessibilityRequired:
                self?.showFocusError("请在系统设置中允许 EdgeProfileDock 使用辅助功能。")
            case .browserClosed, .unavailable:
                self?.showFocusError("暂时无法确认该资料的窗口。请刷新资料后重试。")
            }
        }
    }

    private func showFocusError(_ message: String) {
        guard !showingFocusError else { return }
        showingFocusError = true
        defer { showingFocusError = false }
        let alert = NSAlert()
        alert.messageText = "无法切换资料窗口"
        alert.informativeText = message
        alert.addButton(withTitle: "好")
        NSApp.activate()
        alert.runModal()
    }
}
