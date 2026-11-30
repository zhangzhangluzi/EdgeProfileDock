import AppKit
import Combine
import Foundation
import ServiceManagement

/// 主程序在程序坞和菜单栏的显示方式。两项各自独立，可以都关掉（与 Codex T3 Sync 一致）：
/// 都关掉时，从访达再次打开应用即可回到管理窗。
struct AppearanceSettings: Equatable {
    static let dockKey = "ShowInDock"
    static let menuBarKey = "ShowInMenuBar"

    var showInDock: Bool
    var showInMenuBar: Bool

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
}

@MainActor
final class AppModel: ObservableObject {
    let windowMonitor = ProfileWindowMonitor()
    @Published private(set) var selectedBrowser: EdgeBrowser = .edge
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
    private var isRequestingDataAccess = false
    private var isUninstalling = false

    init() {
        windowMonitor.onProfilesChanged = { [weak self] browser, result in
            guard let self, self.selectedBrowser == browser, !self.isLoadingProfiles else { return }
            self.applyProfiles(result)
        }
    }

    func bootstrap() {
        guard !didBootstrap else {
            windowMonitor.checkAccessibility()
            return
        }
        didBootstrap = true
        refreshBrowsers()
        refreshCreated()
        refreshProfiles()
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
        var updated = appearance
        updated.showInDock = visible
        apply(updated)
    }

    func setShowInMenuBar(_ visible: Bool) {
        var updated = appearance
        updated.showInMenuBar = visible
        apply(updated)
    }

    private func apply(_ updated: AppearanceSettings) {
        errorMessage = nil
        statusMessage = nil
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

    func selectBrowser(_ browser: EdgeBrowser) {
        if selectedBrowser != browser {
            selectedBrowser = browser
            profiles = []
            selectedProfileIDs.removeAll()
            hintAllowPrompt = false
            setNeedsDataAccess(false)
            if let cached = windowMonitor.cachedProfiles(for: browser) { applyProfiles(cached) }
        }
        refreshProfiles()
    }

    func refreshProfiles() {
        guard !isRequestingDataAccess else { return }
        errorMessage = nil
        statusMessage = nil
        guard BrowserDetector.isInstalled(selectedBrowser) else {
            profileLoadToken += 1
            isLoadingProfiles = false
            profiles = []
            selectedProfileIDs.removeAll()
            setNeedsDataAccess(false)
            errorMessage = "未安装 \(selectedBrowser.displayName)。"
            return
        }
        let browser = selectedBrowser
        profileLoadToken += 1
        let token = profileLoadToken
        isLoadingProfiles = true
        windowMonitor.loadProfiles(for: browser) { [weak self] result in
            guard let self, token == self.profileLoadToken, self.selectedBrowser == browser else { return }
            self.isLoadingProfiles = false
            self.applyProfiles(result)
        }
    }

    private func applyProfiles(_ result: ProfileWindowMonitor.ProfileResult) {
        switch result {
        case .success(let loaded):
            let wasDenied = needsDataAccess
            hintAllowPrompt = false
            profiles = loaded
            selectedProfileIDs.formIntersection(profiles.filter(\.isAvailable).map(\.id))
            setNeedsDataAccess(false)
            errorMessage = nil
            if wasDenied { statusMessage = "已获得授权，资料已刷新。" }
        case .failure(let error):
            profiles = []
            selectedProfileIDs.removeAll()
            if error == .accessDenied {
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
        guard !isRequestingDataAccess else { return }
        errorMessage = nil
        statusMessage = nil
        isRequestingDataAccess = true
        stopDataAccessChecks()
        windowMonitor.suspendProfileReads()
        Task { [weak self] in
            let reset = await EdgeDataAccess.resetDecisionInBackground()
            guard let self else { return }
            self.isRequestingDataAccess = false
            self.windowMonitor.resumeProfileReads()
            self.hintAllowPrompt = reset
            self.refreshProfiles()
            if !reset {
                self.errorMessage = "无法重新申请授权。请点击「打开文件与文件夹设置…」，在 EdgeProfileDock 下打开 Microsoft Edge。"
            }
        }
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
        guard !dataAccessCheckRunning, !isRequestingDataAccess else { return }
        dataAccessCheckRunning = true
        let browser = selectedBrowser
        windowMonitor.loadProfiles(for: browser) { [weak self] result in
            guard let self else { return }
            self.dataAccessCheckRunning = false
            guard self.dataAccessTimer != nil, self.selectedBrowser == browser else { return }
            self.dataAccessChecksLeft -= 1
            if case .success = result {
                self.applyProfiles(result)
            } else if self.dataAccessChecksLeft <= 0 {
                self.stopDataAccessChecks()
            }
        }
    }

    private func stopDataAccessChecks() {
        dataAccessTimer?.invalidate()
        dataAccessTimer = nil
        dataAccessCheckRunning = false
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
        guard !isUninstalling else { return }
        isUninstalling = true
        Task {
            do {
                try await UninstallService.performUninstall(mode: mode)
                NSApp.terminate(nil)
            } catch {
                isUninstalling = false
                errorMessage = "卸载失败：\(error.localizedDescription)"
            }
        }
    }
}
