import AppKit
import Combine
import Foundation
import ServiceManagement

/// 主程序在程序坞和菜单栏的显示方式。两者至少保留一个，否则应用没有入口。
struct AppearanceSettings: Equatable {
    static let dockKey = "ShowInDock"
    static let menuBarKey = "ShowInMenuBar"

    private(set) var showInDock: Bool
    private(set) var showInMenuBar: Bool

    init(showInDock: Bool, showInMenuBar: Bool) {
        self.showInDock = showInDock
        // 损坏或手动改写的偏好设置也不能让两个入口同时消失。
        self.showInMenuBar = showInMenuBar || !showInDock
    }

    /// 默认与旧版一致：只在菜单栏显示。
    static func load(from defaults: UserDefaults = .standard) -> AppearanceSettings {
        AppearanceSettings(
            showInDock: defaults.object(forKey: dockKey) as? Bool ?? false,
            showInMenuBar: defaults.object(forKey: menuBarKey) as? Bool ?? true
        )
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(showInDock, forKey: Self.dockKey)
        defaults.set(showInMenuBar, forKey: Self.menuBarKey)
    }

    /// 关掉最后一个入口时，自动打开另一个。
    func settingDock(_ visible: Bool) -> AppearanceSettings {
        AppearanceSettings(showInDock: visible, showInMenuBar: visible ? showInMenuBar : true)
    }

    func settingMenuBar(_ visible: Bool) -> AppearanceSettings {
        AppearanceSettings(showInDock: visible ? showInDock : true, showInMenuBar: visible)
    }
}

@MainActor
final class AppModel: ObservableObject {
    let windowMonitor = ProfileWindowMonitor()
    @Published var selectedBrowser: EdgeBrowser = .edge
    @Published var availableBrowsers: [EdgeBrowser] = []
    @Published var profiles: [EdgeProfile] = []
    @Published var selectedProfileIDs: Set<String> = []
    @Published var createdLaunchers: [CreatedLauncher] = []
    @Published var selectedLauncherIDs: Set<String> = []
    @Published var statusMessage: String?
    @Published var errorMessage: String?
    @Published private(set) var loginItemStatus = SMAppService.mainApp.status
    @Published private(set) var appearance = AppearanceSettings.load()
    /// 读取 Edge 资料被系统的「访问其他 App 的数据」保护拒绝。
    @Published private(set) var needsDataAccess = false
    @Published private(set) var isLoadingProfiles = false
    private var didBootstrap = false
    private var dataAccessTimer: Timer?
    private var dataAccessChecksLeft = 0
    private var dataAccessCheckRunning = false
    private var profileLoadToken = 0
    private var hintAllowPrompt = false

    func bootstrap() {
        guard !didBootstrap else {
            windowMonitor.checkAccessibility()
            return
        }
        didBootstrap = true
        // 首次读取 Edge 资料可能触发系统授权窗口，读取会等待数秒。
        // 先在后台完成这次读取，再启动窗口监听，避免监听在主线程读取时卡住界面。
        refreshBrowsers()
        refreshProfiles { [weak self] in self?.refreshCreated() }
    }

    func refreshLoginItemStatus() {
        let status = SMAppService.mainApp.status
        if loginItemStatus != status { loginItemStatus = status }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        let service = SMAppService.mainApp
        do {
            if enabled && service.status != .enabled && service.status != .requiresApproval {
                try service.register()
            } else if !enabled && (service.status == .enabled || service.status == .requiresApproval) {
                try service.unregister()
            }
            errorMessage = nil
        } catch {
            errorMessage = "无法更新登录启动设置：\(error.localizedDescription)"
        }
        refreshLoginItemStatus()
        if enabled && loginItemStatus == .requiresApproval {
            errorMessage = "请在系统设置的「登录项与扩展」中允许 EdgeProfileDock。"
            SMAppService.openSystemSettingsLoginItems()
        }
    }

    func setShowInDock(_ visible: Bool) {
        let updated = appearance.settingDock(visible)
        apply(updated, autoEnabled: !visible && !appearance.showInMenuBar ? "菜单栏" : nil)
    }

    func setShowInMenuBar(_ visible: Bool) {
        let updated = appearance.settingMenuBar(visible)
        apply(updated, autoEnabled: !visible && !appearance.showInDock ? "程序坞" : nil)
    }

    private func apply(_ updated: AppearanceSettings, autoEnabled place: String?) {
        errorMessage = nil
        statusMessage = place.map { "至少保留一个入口，已改为在\($0)显示。" }
        guard updated != appearance else { return }
        updated.save()
        appearance = updated
    }

    func refresh() {
        refreshBrowsers()
        refreshProfiles()
        refreshCreated()
    }

    func refreshBrowsers() {
        availableBrowsers = BrowserDetector.availableBrowsers()
        if !availableBrowsers.contains(selectedBrowser), let first = availableBrowsers.first {
            selectedBrowser = first
        }
    }

    func refreshProfiles(then completion: (() -> Void)? = nil) {
        errorMessage = nil
        statusMessage = nil
        guard BrowserDetector.isInstalled(selectedBrowser) else {
            profileLoadToken += 1
            isLoadingProfiles = false
            profiles = []
            selectedProfileIDs.removeAll()
            errorMessage = "未安装 \(selectedBrowser.displayName)。"
            completion?()
            return
        }
        let browser = selectedBrowser
        profileLoadToken += 1
        let token = profileLoadToken
        isLoadingProfiles = true
        Task { [weak self] in
            let result = await Self.loadInBackground(browser)
            guard let self else { return }
            // 读取期间切换了浏览器或再次刷新时，只采用最新一次的结果。
            if token == self.profileLoadToken {
                self.isLoadingProfiles = false
                self.applyProfiles(result, for: browser)
            }
            completion?()
        }
    }

    nonisolated private static func loadInBackground(_ browser: EdgeBrowser) async -> Result<[EdgeProfile], Error> {
        await Task.detached(priority: .userInitiated) {
            Result { try ProfileReader.loadProfiles(for: browser) }
        }.value
    }

    private func applyProfiles(_ result: Result<[EdgeProfile], Error>, for browser: EdgeBrowser) {
        switch result {
        case .success(let loaded):
            hintAllowPrompt = false
            profiles = loaded
            selectedProfileIDs.formIntersection(profiles.filter(\.isAvailable).map(\.id))
            windowMonitor.updateProfiles(profiles, for: browser)
            setNeedsDataAccess(false)
        case .failure(let error):
            profiles = []
            selectedProfileIDs.removeAll()
            if case ProfileReaderError.accessDenied = error {
                // 管理窗中有专门的授权提示，这里不再重复显示错误。
                setNeedsDataAccess(true)
                if hintAllowPrompt { statusMessage = "请在系统弹出的窗口中点击「允许」。" }
            } else {
                setNeedsDataAccess(false)
                errorMessage = error.localizedDescription
            }
        }
    }

    /// 清除本应用的数据访问记录并重新读取，系统会再次弹出授权窗口。
    func requestDataAccess() {
        errorMessage = nil
        statusMessage = nil
        guard EdgeDataAccess.resetDecision() else {
            errorMessage = "无法重新申请授权。请点击「打开文件与文件夹设置…」，在 EdgeProfileDock 下打开 Microsoft Edge。"
            return
        }
        stopDataAccessChecks()
        hintAllowPrompt = true
        refreshProfiles()
    }

    func openDataAccessSettings() { EdgeDataAccess.openSettings() }

    private func setNeedsDataAccess(_ needed: Bool) {
        if needsDataAccess != needed { needsDataAccess = needed }
        if needed { startDataAccessChecks() } else { stopDataAccessChecks() }
    }

    /// 授权窗口出现期间读取会被拒绝。点击「允许」后应用不一定回到前台，所以短时间内反复检查。
    private func startDataAccessChecks() {
        guard dataAccessTimer == nil else { return }
        dataAccessChecksLeft = 60
        let timer = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.checkDataAccess() }
        }
        RunLoop.main.add(timer, forMode: .common)
        dataAccessTimer = timer
    }

    private func checkDataAccess() {
        guard !dataAccessCheckRunning else { return }
        dataAccessCheckRunning = true
        let browser = selectedBrowser
        Task { [weak self] in
            let readable = (try? await Self.loadInBackground(browser).get()) != nil
            guard let self else { return }
            self.dataAccessCheckRunning = false
            guard self.dataAccessTimer != nil else { return }
            self.dataAccessChecksLeft -= 1
            if readable {
                self.stopDataAccessChecks()
                self.refresh()
                self.statusMessage = "已获得授权，资料已刷新。"
            } else if self.dataAccessChecksLeft <= 0 {
                self.stopDataAccessChecks()
            }
        }
    }

    private func stopDataAccessChecks() {
        dataAccessTimer?.invalidate()
        dataAccessTimer = nil
    }

    func refreshCreated() {
        createdLaunchers = ManifestStore.load()
        selectedLauncherIDs = selectedLauncherIDs.intersection(Set(createdLaunchers.map(\.id)))
        windowMonitor.configure(createdLaunchers)
    }

    func toggleProfile(_ profile: EdgeProfile) {
        guard profile.isAvailable else { return }
        if selectedProfileIDs.contains(profile.id) {
            selectedProfileIDs.remove(profile.id)
        } else {
            selectedProfileIDs.insert(profile.id)
        }
    }

    func requestCreateSelected() {
        let chosen = profiles.filter { selectedProfileIDs.contains($0.id) && $0.isAvailable }
        guard !chosen.isEmpty else {
            errorMessage = "请先勾选要创建启动器的资料。"
            return
        }
        create(profiles: chosen)
    }

    private func create(profiles: [EdgeProfile]) {
        errorMessage = nil
        statusMessage = nil
        var saved: [CreatedLauncher] = []
        do {
            for profile in profiles {
                saved.append(try LauncherBuilder.create(for: profile))
                selectedProfileIDs.remove(profile.id)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        refreshCreated()
        windowMonitor.refreshIcons(for: saved)
        if !saved.isEmpty { statusMessage = "已保存 \(saved.count) 个资料启动器。" }
    }

    func deleteSelectedLaunchers() {
        let paths = createdLaunchers.filter { selectedLauncherIDs.contains($0.id) }.map(\.appPath)
        guard !paths.isEmpty else {
            errorMessage = "请先勾选要删除的启动器。"
            return
        }
        do {
            try LauncherBuilder.delete(appPaths: paths)
            selectedLauncherIDs.removeAll()
            refreshCreated()
            statusMessage = "已删除 \(paths.count) 个启动器。"
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func clearAllLaunchers() {
        do {
            try LauncherBuilder.deleteAllOwnedLaunchers()
            selectedLauncherIDs.removeAll()
            refreshCreated()
            statusMessage = "已清除全部启动器。"
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func moveToApplications() {
        do {
            _ = try UninstallService.moveToApplications()
        } catch {
            if error is InstallError {
                errorMessage = error.localizedDescription
            } else {
                errorMessage = "移动失败：\(error.localizedDescription)。请手动拖到「应用程序」文件夹。"
            }
        }
    }

    func uninstall(mode: UninstallMode) {
        do {
            try UninstallService.performUninstall(mode: mode)
        } catch {
            errorMessage = "卸载失败：\(error.localizedDescription)"
        }
    }
}
