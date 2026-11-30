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
    private var didBootstrap = false

    func bootstrap() {
        guard !didBootstrap else {
            windowMonitor.checkAccessibility()
            return
        }
        didBootstrap = true
        refresh()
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

    func refreshProfiles() {
        errorMessage = nil
        statusMessage = nil
        guard BrowserDetector.isInstalled(selectedBrowser) else {
            profiles = []
            selectedProfileIDs.removeAll()
            errorMessage = "未安装 \(selectedBrowser.displayName)。"
            return
        }
        do {
            profiles = try ProfileReader.loadProfiles(for: selectedBrowser)
            selectedProfileIDs.formIntersection(profiles.filter(\.isAvailable).map(\.id))
            windowMonitor.updateProfiles(profiles, for: selectedBrowser)
        } catch {
            profiles = []
            selectedProfileIDs.removeAll()
            errorMessage = error.localizedDescription
        }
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
