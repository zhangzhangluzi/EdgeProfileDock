import AppKit
import Foundation
import Security
import ServiceManagement

enum UninstallMode {
    case keepLaunchers
    case removeEverything
}

enum UninstallError: LocalizedError {
    case invalidApp
    case moveNotConfirmed(String)
    case restoreFailed([String], Error)

    var errorDescription: String? {
        switch self {
        case .invalidApp: return "无法确认当前 EdgeProfileDock 应用的位置。"
        case .moveNotConfirmed(let name): return "未能将「\(name)」移至废纸篓。"
        case .restoreFailed(let names, let error):
            return "\(error.localizedDescription) 以下项目需要从废纸篓恢复：\(names.joined(separator: "、"))。"
        }
    }
}

enum InstallError: LocalizedError {
    case invalidSignature
    case incompatibleSignature
    case relaunchFailed

    var errorDescription: String? {
        switch self {
        case .invalidSignature: return "新版应用的签名无效。"
        case .incompatibleSignature: return "新版应用与已安装版本的签名身份不同。"
        case .relaunchFailed: return "已安装应用，但无法安排重新打开，请从「应用程序」打开。"
        }
    }
}

enum UninstallService {
    static func preferredInstallPath() -> String {
        "/Applications/EdgeProfileDock.app"
    }

    static func currentAppURL() -> URL {
        Bundle.main.bundleURL
    }

    static func isRunningFromApplications() -> Bool {
        let path = currentAppURL().path
        return path.hasPrefix("/Applications/") || path.hasPrefix(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path + "/")
    }

    /// Copy this app to /Applications (or ~/Applications fallback) and relaunch.
    static func moveToApplications() throws -> URL {
        let fm = FileManager.default
        let source = currentAppURL()
        var destination = URL(fileURLWithPath: preferredInstallPath())

        let appsDir = URL(fileURLWithPath: "/Applications")
        if !fm.isWritableFile(atPath: appsDir.path) {
            let userApps = fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
            try fm.createDirectory(at: userApps, withIntermediateDirectories: true)
            destination = userApps.appendingPathComponent("EdgeProfileDock.app")
        }

        guard source.standardizedFileURL.path != destination.standardizedFileURL.path else {
            return destination
        }
        try installCopy(from: source, to: destination)
        do {
            try relaunchAfterExit(destination, waitingFor: ProcessInfo.processInfo.processIdentifier)
        } catch {
            throw InstallError.relaunchFailed
        }
        DispatchQueue.main.async {
            NSApp.terminate(nil)
        }
        return destination
    }

    @discardableResult
    static func relaunchAfterExit(
        _ destination: URL,
        waitingFor pid: pid_t,
        using opener: URL = URL(fileURLWithPath: "/usr/bin/open")
    ) throws -> Process {
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = ["-c", """
            attempt=0
            while kill -0 "$1" 2>/dev/null; do
                [ "$attempt" -lt 100 ] || exit 1
                /bin/sleep 0.1
                attempt=$((attempt + 1))
            done
            exec "$3" -a "$2"
            """, "EdgeProfileDock", String(pid), destination.path, opener.path]
        helper.standardInput = FileHandle.nullDevice
        helper.standardOutput = FileHandle.nullDevice
        helper.standardError = FileHandle.nullDevice
        try helper.run()
        return helper
    }

    static func installCopy(from source: URL, to destination: URL) throws {
        let fm = FileManager.default
        let stage = try fm.url(
            for: .itemReplacementDirectory,
            in: .userDomainMask,
            appropriateFor: destination.deletingLastPathComponent(),
            create: true
        )
        defer { try? fm.removeItem(at: stage) }
        let candidate = stage.appendingPathComponent(destination.lastPathComponent)
        try fm.copyItem(at: source, to: candidate)
        guard Bundle(url: candidate)?.bundleIdentifier == WindowDock.managerBundleIdentifier else {
            throw InstallError.invalidSignature
        }

        var candidateCode: SecStaticCode?
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate)
        guard SecStaticCodeCreateWithPath(candidate as CFURL, [], &candidateCode) == errSecSuccess,
              let candidateCode,
              SecStaticCodeCheckValidity(candidateCode, flags, nil) == errSecSuccess else {
            throw InstallError.invalidSignature
        }

        if fm.fileExists(atPath: destination.path) {
            var installedCode: SecStaticCode?
            var requirement: SecRequirement?
            guard SecStaticCodeCreateWithPath(destination as CFURL, [], &installedCode) == errSecSuccess,
                  let installedCode,
                  SecCodeCopyDesignatedRequirement(installedCode, [], &requirement) == errSecSuccess,
                  let requirement,
                  SecStaticCodeCheckValidity(candidateCode, flags, requirement) == errSecSuccess else {
                throw InstallError.incompatibleSignature
            }
            _ = try fm.replaceItemAt(destination, withItemAt: candidate, options: .usingNewMetadataOnly)
        } else {
            try fm.moveItem(at: candidate, to: destination)
        }
    }

    static func performUninstall(mode: UninstallMode) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try uninstall(mode: mode) })
            }
        }
    }

    private static func uninstall(mode: UninstallMode) throws {
        let app = currentAppURL()
        guard app.pathExtension == "app", Bundle.main.bundleIdentifier == WindowDock.managerBundleIdentifier else {
            throw UninstallError.invalidApp
        }
        let loginItem = SMAppService.mainApp
        var items = [app]
        if mode == .removeEverything {
            items += ManifestStore.load().map { URL(fileURLWithPath: $0.appPath) }
        }
        if FileManager.default.fileExists(atPath: ManifestStore.supportDirectory.path) {
            items.append(ManifestStore.supportDirectory)
        }
        try moveToTrash(items) {
            if loginItem.status == .enabled || loginItem.status == .requiresApproval {
                try loginItem.unregister()
            }
        }
        UserDefaults.standard.removePersistentDomain(forName: WindowDock.managerBundleIdentifier)
    }

    static func moveToTrash(
        _ items: [URL], using recycle: (URL) throws -> URL = trashItem, then finish: () throws -> Void
    ) throws {
        let fm = FileManager.default
        var moved: [(source: URL, destination: URL)] = []
        do {
            for item in items {
                let destination = try recycle(item)
                guard !fm.fileExists(atPath: item.path), fm.fileExists(atPath: destination.path) else {
                    throw UninstallError.moveNotConfirmed(item.lastPathComponent)
                }
                moved.append((item, destination))
            }
            try finish()
        } catch {
            var failed: [String] = []
            for item in moved.reversed() {
                do { try fm.moveItem(at: item.destination, to: item.source) }
                catch { failed.append(item.source.lastPathComponent) }
            }
            if !failed.isEmpty { throw UninstallError.restoreFailed(failed, error) }
            throw error
        }
    }

    private static func trashItem(_ url: URL) throws -> URL {
        var destination: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &destination)
        guard let destination else { throw UninstallError.moveNotConfirmed(url.lastPathComponent) }
        return destination as URL
    }
}
