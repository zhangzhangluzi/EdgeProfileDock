import AppKit
import ApplicationServices

struct WindowQueryBudget {
    let deadline: TimeInterval
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    enum Failure: Error { case deadline, accessibilityRequired, unavailable }

    func call<T>(on element: AXUIElement? = nil, _ operation: () throws -> T) throws -> T {
        let remaining = deadline - now()
        guard remaining >= 0.03 else { throw Failure.deadline }
        if let element {
            AXUIElementSetMessagingTimeout(element, Float(min(remaining, 0.25)))
        }
        return try operation()
    }

    func readAttribute(on element: AXUIElement? = nil, _ operation: () -> AXError) throws -> AXError {
        let result = try accessibilityCall(on: element, operation)
        // Edge 暂停时读取超时，不能把缺失的属性当作窗口或资料已经消失。
        if result == .cannotComplete { throw Failure.unavailable }
        return result
    }

    func accessibilityCall(on element: AXUIElement? = nil, _ operation: () -> AXError) throws -> AXError {
        let result = try call(on: element, operation)
        if result == .apiDisabled { throw Failure.accessibilityRequired }
        return result
    }
}

extension WindowQueryBudget {
    // 仅重试读取。按下关闭按钮即使超时也可能已经生效。
    func quitRead<T>(pause: (TimeInterval) -> Void = Thread.sleep(forTimeInterval:),
                     _ read: () throws -> T?) throws -> T {
        while true {
            do {
                if let value = try call(read) { return value }
            } catch Failure.unavailable {}
            guard deadline - now() > 0.15 else { throw Failure.unavailable }
            pause(0.10)
        }
    }

    func closeOnce(press: () throws -> AXError, isOpen: () throws -> Bool?,
                   pause: (TimeInterval) -> Void = Thread.sleep(forTimeInterval:)) throws -> ProfileQuitResult {
        let result = try press()
        guard result == .success || result == .cannotComplete else { return .unavailable }
        while true {
            guard try quitRead(pause: pause, isOpen) else { return .closed }
            guard deadline - now() > 0.15 else { return .stillOpen }
            pause(0.10)
        }
    }
}

struct WindowScan {
    let directories: Set<String>
    let observesWindowChanges: Bool
    let needsFollowUp: Bool
    let unrecognizedProfileNames: Set<String>
}

final class EdgeWindows: @unchecked Sendable {
    private struct TrackedWindow {
        let element: AXUIElement
        var profileName: String?
        var observesDestruction = false
        var nameLookups = 0
        var nextNameLookup: TimeInterval = 0
        var onCurrentSpace = true
    }

    private final class ChangeHandler {
        let notify: () -> Void
        init(_ notify: @escaping () -> Void) { self.notify = notify }
    }

    private static let maxNameLookups = 4
    private static let nameLookupCooldown: TimeInterval = 30

    let application: NSRunningApplication
    // 窗口缓存、AX 对象和所有同步 AX 调用都归这个队列。
    private let queue = DispatchQueue(label: "com.local.EdgeProfileDock.windows", qos: .userInitiated)
    private lazy var element = AXUIElementCreateApplication(application.processIdentifier)
    private let changeHandler: ChangeHandler
    private var observer: AXObserver?
    private var observesCreation = false
    private var profiles: [EdgeProfile] = []
    private var windows: [TrackedWindow] = []
    private var lastMapping: [String: [AXUIElement]] = [:]
    private var unrecognizedProfileNames: Set<String> = []
    private var needsFollowUp = false
    private var openingUntil: [String: TimeInterval] = [:]

    init(application: NSRunningApplication, onChange: @escaping () -> Void) {
        self.application = application
        changeHandler = ChangeHandler(onChange)
    }

    deinit {
        if let observer {
            // AX 回调运行在主循环。移除源之前保留回调上下文，避免队列结束时释放它。
            let handler = changeHandler
            DispatchQueue.main.async {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
                withExtendedLifetime(handler) {}
            }
        }
    }

    func scan(profiles: [EdgeProfile]) async -> Result<WindowScan, WindowQueryBudget.Failure> {
        let budget = WindowQueryBudget(deadline: ProcessInfo.processInfo.systemUptime + 1.2)
        return await onQueue {
            self.updateProfiles(profiles)
            do {
                guard let mapping = try self.byProfileDirectory(using: budget) else { return .failure(.unavailable) }
                return .success(WindowScan(
                    directories: Set(mapping.keys),
                    observesWindowChanges: self.observesCreation && self.windows.allSatisfy(\.observesDestruction),
                    needsFollowUp: self.needsFollowUp,
                    unrecognizedProfileNames: self.unrecognizedProfileNames
                ))
            } catch let failure as WindowQueryBudget.Failure {
                return .failure(failure)
            } catch {
                return .failure(.unavailable)
            }
        }
    }

    func open(
        _ directory: String, profiles: [EdgeProfile], existingOnly: Bool, deadline: TimeInterval
    ) async -> WindowDock.OpenResult {
        await onQueue {
            self.updateProfiles(profiles)
            let budget = WindowQueryBudget(deadline: deadline)
            do {
                return try self.open(directory, existingOnly: existingOnly, using: budget)
            } catch WindowQueryBudget.Failure.accessibilityRequired {
                return .accessibilityRequired
            } catch {
                return .unavailable
            }
        }
    }

    func close(_ directory: String, profiles: [EdgeProfile], deadline: TimeInterval) async -> ProfileQuitResult {
        await onQueue {
            if self.application.isTerminated { return .closed }
            self.updateProfiles(profiles)
            let budget = WindowQueryBudget(deadline: deadline)
            do {
                return try self.close(directory, using: budget)
            } catch WindowQueryBudget.Failure.accessibilityRequired {
                return .accessibilityRequired
            } catch {
                return self.application.isTerminated ? .closed : .unavailable
            }
        }
    }

    private func onQueue<T>(_ operation: @escaping () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: operation()) }
        }
    }

    private func updateProfiles(_ profiles: [EdgeProfile]) {
        let available = profiles.filter(\.isAvailable)
        guard available != self.profiles else { return }
        self.profiles = available
        lastMapping.removeAll()
        // 不在当前桌面空间的窗口暂时保留已识别的资料名。
        for index in windows.indices where windows[index].onCurrentSpace {
            windows[index].profileName = nil
            windows[index].nameLookups = 0
            windows[index].nextNameLookup = 0
        }
    }

    private func startObserving(using budget: WindowQueryBudget) throws {
        guard observer == nil else { return }

        var observer: AXObserver?
        let result = try budget.accessibilityCall {
            AXObserverCreate(application.processIdentifier, { _, _, _, context in
                guard let context else { return }
                Unmanaged<ChangeHandler>.fromOpaque(context).takeUnretainedValue().notify()
            }, &observer)
        }
        if result == .success, let observer {
            self.observer = observer
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
    }

    private func byProfileDirectory(
        using budget: WindowQueryBudget, refreshUnresolved: Bool = false
    ) throws -> [String: [AXUIElement]]? {
        try startObserving(using: budget)
        if !observesCreation {
            observesCreation = try observe(kAXWindowCreatedNotification, on: element, using: budget)
        }
        guard let live: [AXUIElement] = try attribute(element, kAXWindowsAttribute, using: budget) else { return nil }
        needsFollowUp = false
        let now = ProcessInfo.processInfo.systemUptime
        var visible: [TrackedWindow] = []
        var enumerated = false
        defer {
            if !enumerated {
                // 超时的扫描不发布部分结果，但保留已识别窗口供下一轮继续。
                windows = visible + windows.filter { previous in
                    !visible.contains { CFEqual($0.element, previous.element) }
                }
            }
        }
        for element in live {
            let previous = windows.first { CFEqual($0.element, element) }
            if previous == nil {
                guard let subrole: String = try attribute(element, kAXSubroleAttribute, using: budget) else {
                    needsFollowUp = true
                    continue
                }
                guard subrole == kAXStandardWindowSubrole else { continue }
            }
            var window = previous ?? TrackedWindow(element: element)
            window.onCurrentSpace = true
            // 快速重试耗尽后，沿用已有扫描低频补读。点击资料时立即重新尝试。
            if window.profileName == nil,
               refreshUnresolved || window.nameLookups < Self.maxNameLookups || now >= window.nextNameLookup {
                window.nameLookups = min(window.nameLookups + 1, Self.maxNameLookups)
                window.nextNameLookup = now + Self.nameLookupCooldown
                do {
                    window.profileName = try profileName(in: element, using: budget)
                } catch {
                    visible.append(window)
                    throw error
                }
            }
            if !window.observesDestruction {
                visible.append(window)
                visible[visible.count - 1].observesDestruction = try observe(
                    kAXUIElementDestroyedNotification, on: element, using: budget
                )
            } else {
                visible.append(window)
            }
        }
        windows = try visible + offSpaceWindows(excluding: live, visibleCount: visible.count, using: budget)
        enumerated = true

        let profilesByName = Dictionary(grouping: profiles, by: \.displayName)
        var directories = profilesByName.compactMapValues { $0.count == 1 ? $0.first?.directory : nil }
        if windows.contains(where: { $0.profileName.map { profilesByName[$0] == nil } ?? false }),
           let alias = Self.profileMenuAlias(try profileMenuItems(using: budget).map(\.name), profiles: profiles) {
            directories[alias.name] = alias.directory
        }
        var result: [String: [AXUIElement]] = [:]
        unrecognizedProfileNames.removeAll()
        for index in windows.indices {
            let window = windows[index]
            if let directory = window.profileName.flatMap({ directories[$0] }) {
                result[directory, default: []].append(window.element)
                openingUntil.removeValue(forKey: directory)
            } else {
                if let name = window.profileName, profilesByName[name] == nil {
                    unrecognizedProfileNames.insert(name)
                }
                if window.nameLookups < Self.maxNameLookups { needsFollowUp = true }
                windows[index].profileName = nil
            }
        }
        lastMapping = result
        return result
    }

    /// 跨桌面时保留已识别、尚未关闭的窗口。以窗口服务器的普通窗口总数为上限。
    private func offSpaceWindows(
        excluding live: [AXUIElement], visibleCount: Int, using budget: WindowQueryBudget
    ) throws -> [TrackedWindow] {
        let candidates = windows.filter { tracked in
            tracked.profileName != nil && !live.contains { CFEqual($0, tracked.element) }
        }
        guard !candidates.isEmpty else { return [] }
        let capacity = try budget.call { max(0, Self.normalWindowCount(pid: application.processIdentifier) - visibleCount) }
        var remaining: [TrackedWindow] = []
        for var window in candidates {
            if remaining.count == capacity { break }
            var value: CFTypeRef?
            let status = try budget.accessibilityCall(on: window.element) {
                AXUIElementCopyAttributeValue(window.element, kAXRoleAttribute as CFString, &value)
            }
            if status != .invalidUIElement {
                window.onCurrentSpace = false
                remaining.append(window)
            }
        }
        return remaining
    }

    /// 排除菜单、提示框等小窗口。读取窗口位置和大小不需要屏幕录制权限。
    static func normalWindowCount(pid: pid_t) -> Int {
        guard let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return 0 }
        return list.filter { info in
            guard (info[kCGWindowOwnerPID as String] as? Int).map(pid_t.init) == pid,
                  info[kCGWindowLayer as String] as? Int == 0,
                  let bounds = info[kCGWindowBounds as String] as? [String: Double] else { return false }
            return (bounds["Width"] ?? 0) >= 300 && (bounds["Height"] ?? 0) >= 200
        }.count
    }

    private func open(
        _ directory: String, existingOnly: Bool, using budget: WindowQueryBudget
    ) throws -> WindowDock.OpenResult {
        guard profiles.contains(where: { $0.directory == directory }) else { return .unavailable }
        if let target = lastMapping[directory]?.first, try focus(target, using: budget) {
            return .handled
        }
        guard let mapping = try byProfileDirectory(using: budget, refreshUnresolved: true) else { return .unavailable }
        if let target = mapping[directory]?.first {
            return try focus(target, using: budget) ? .handled : .unavailable
        }
        guard !existingOnly else { return .unavailable }
        let now = ProcessInfo.processInfo.systemUptime
        openingUntil = openingUntil.filter { $0.value > now }
        if openingUntil[directory] != nil { return .handled }
        guard !needsFollowUp,
              let result = try openFromProfileMenu(directory, using: budget),
              result == .success || result == .cannotComplete else { return .unavailable }
        // Edge 可能已接到开窗动作，即便 AX 返回超时也防止连续点击创建重复窗口。
        openingUntil[directory] = now + 8
        return .handled
    }

    private func close(_ directory: String, using budget: WindowQueryBudget) throws -> ProfileQuitResult {
        guard profiles.contains(where: { $0.directory == directory }) else { return .unavailable }
        func snapshot() throws -> [String: [AXUIElement]]? {
            if application.isTerminated { return [:] }
            guard let current = try byProfileDirectory(using: budget, refreshUnresolved: true) else { return nil }
            if current[directory] == nil && windows.contains(where: { $0.profileName == nil }) { return nil }
            return current
        }
        var mapping = try budget.quitRead { try snapshot() }
        let targets = mapping[directory] ?? []
        for target in targets {
            if application.isTerminated { return .closed }
            guard mapping[directory]?.contains(where: { CFEqual($0, target) }) == true else { continue }
            let button: AXUIElement = try budget.quitRead {
                guard let button: AXUIElement = try attribute(target, kAXCloseButtonAttribute, using: budget),
                      (try attribute(button, kAXEnabledAttribute, using: budget) as Bool?) != false else { return nil }
                return button
            }
            let result = try budget.closeOnce(press: {
                try budget.accessibilityCall(on: button) { AXUIElementPerformAction(button, kAXPressAction as CFString) }
            }, isOpen: {
                guard let observed = try snapshot() else { return nil }
                mapping = observed
                return observed[directory]?.contains(where: { CFEqual($0, target) }) == true
            })
            guard result == .closed else { return result }
        }
        return mapping[directory]?.isEmpty != false ? .closed : .stillOpen
    }

    private func focus(_ window: AXUIElement, using budget: WindowQueryBudget) throws -> Bool {
        if (try attribute(window, kAXMinimizedAttribute, using: budget) as Bool?) == true {
            _ = try budget.accessibilityCall(on: window) {
                AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            }
        }
        let raised = try budget.accessibilityCall(on: window) { AXUIElementPerformAction(window, kAXRaiseAction as CFString) }
        guard raised == .success else { return false }
        let main = try? budget.call(on: window) {
            AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        }
        if main == .apiDisabled { throw WindowQueryBudget.Failure.accessibilityRequired }
        let frontmost = try? budget.call(on: element) {
            AXUIElementSetAttributeValue(element, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        }
        if frontmost == .apiDisabled { throw WindowQueryBudget.Failure.accessibilityRequired }
        return frontmost == .success || application.isActive || (try? budget.call { application.activate() }) == true
    }

    private func openFromProfileMenu(_ directory: String, using budget: WindowQueryBudget) throws -> AXError? {
        guard let profile = profiles.first(where: { $0.directory == directory }) else { return nil }
        let items = try profileMenuItems(using: budget)
        let names = items.map(\.name)
        let expected = Set(profiles.map(\.displayName))
        let actual = Set(names)
        guard expected.count == profiles.count, names.count == profiles.count, actual.count == names.count else { return nil }
        let alias = Self.profileMenuAlias(names, profiles: profiles)
        guard actual == expected || alias != nil else { return nil }
        let title = alias.flatMap { $0.directory == directory ? $0.name : nil } ?? profile.displayName
        guard let item = items.first(where: { $0.name == title }),
              (try attribute(item.element, kAXEnabledAttribute, using: budget) as Bool?) == true else { return nil }
        return try budget.accessibilityCall(on: item.element) {
            AXUIElementPerformAction(item.element, kAXPressAction as CFString)
        }
    }

    private func observe(_ notification: String, on element: AXUIElement, using budget: WindowQueryBudget) throws -> Bool {
        guard let observer else { return false }
        let result = try budget.accessibilityCall(on: element) {
            AXObserverAddNotification(
                observer, element, notification as CFString, Unmanaged.passUnretained(changeHandler).toOpaque()
            )
        }
        return result == .success || result == .notificationAlreadyRegistered
    }

    private func attribute<T>(_ element: AXUIElement, _ key: String, using budget: WindowQueryBudget) throws -> T? {
        var value: CFTypeRef?
        let result = try budget.readAttribute(on: element) { AXUIElementCopyAttributeValue(element, key as CFString, &value) }
        return result == .success ? value as? T : nil
    }

    private func children(of element: AXUIElement, using budget: WindowQueryBudget) throws -> [AXUIElement] {
        try attribute(element, kAXChildrenAttribute, using: budget) ?? []
    }

    private func profileName(in window: AXUIElement, using budget: WindowQueryBudget) throws -> String? {
        let names = Set(try toolbars(in: window, using: budget).flatMap { toolbar in
            try children(of: toolbar, using: budget).compactMap { button -> String? in
                guard (try attribute(button, kAXRoleAttribute, using: budget) as String?) == kAXButtonRole,
                      let label: String = try attribute(button, kAXTitleAttribute, using: budget) else { return nil }
                for suffix in [" 个人资料", " 個人資料", " 設定檔", ", profile", " profile"] {
                    if let range = label.range(of: suffix, options: [.anchored, .backwards, .caseInsensitive]) {
                        let name = label[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
                        return name.isEmpty ? nil : name
                    }
                }
                return nil
            }
        })
        return names.count == 1 ? names.first : nil
    }

    private func toolbars(in element: AXUIElement, depth: Int = 0, using budget: WindowQueryBudget) throws -> [AXUIElement] {
        guard depth <= 10 else { return [] }
        let role: String? = try attribute(element, kAXRoleAttribute, using: budget)
        if role == kAXToolbarRole { return [element] }
        guard depth == 0 || role == kAXGroupRole else { return [] }
        return try children(of: element, using: budget).flatMap { try toolbars(in: $0, depth: depth + 1, using: budget) }
    }

    private func profileMenuItems(using budget: WindowQueryBudget) throws -> [(name: String, element: AXUIElement)] {
        guard let menuBar: AXUIElement = try attribute(element, kAXMenuBarAttribute, using: budget),
              let item = try children(of: menuBar, using: budget).first(where: {
                  let title: String? = try attribute($0, kAXTitleAttribute, using: budget)
                  return ["个人资料", "個人資料", "設定檔", "Profiles"].contains(title ?? "")
              }),
              let menu = try children(of: item, using: budget).first else { return [] }

        var profiles: [(name: String, element: AXUIElement)] = []
        // 第一个分隔符以上是资料，以下是管理命令。
        for item in try children(of: menu, using: budget) {
            guard (try attribute(item, kAXRoleAttribute, using: budget) as String?) == kAXMenuItemRole,
                  let name: String = try attribute(item, kAXTitleAttribute, using: budget), !name.isEmpty else { break }
            profiles.append((name, item))
        }
        return profiles
    }

    static func profileMenuAlias(_ names: [String], profiles: [EdgeProfile]) -> (name: String, directory: String)? {
        guard Set(names).count == profiles.count, names.count == profiles.count else { return nil }
        let profileNames = Set(profiles.map(\.displayName))
        let aliases = Set(names).subtracting(profileNames)
        let missing = profiles.filter { !names.contains($0.displayName) }
        guard aliases.count == 1, let name = aliases.first, missing.count == 1, let profile = missing.first else { return nil }
        return (name, profile.directory)
    }
}
