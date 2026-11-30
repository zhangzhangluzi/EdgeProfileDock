import AppKit
import Foundation

enum LauncherBuilderError: LocalizedError {
    case applicationsNotWritable
    case browserMissing(EdgeBrowser)
    case stubMissing
    case launcherNotOwned(String)
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .applicationsNotWritable:
            return "无法写入 ~/Applications，请检查文件夹权限。"
        case .browserMissing(let browser):
            return "未找到 \(browser.displayName)。"
        case .stubMissing:
            return "缺少启动器内核（LauncherStub）。请重新运行 ./scripts/build.sh。"
        case .launcherNotOwned(let name):
            return "已取消删除「\(name)」。此操作仅适用于 EdgeProfileDock 创建的启动器。"
        case .writeFailed(let message):
            return "创建启动器失败：\(message)"
        }
    }
}

enum LauncherBuilder {
    static var applicationsDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
    }

    /// 优先使用 App 内的启动器内核。
    static func stubBinaryURL() -> URL? {
        let candidates: [URL] = [
            Bundle.main.resourceURL?
                .appendingPathComponent("LauncherStub"),
            Bundle.main.bundleURL
                .deletingLastPathComponent()
                .appendingPathComponent("LauncherStub"),
            URL(fileURLWithPath: NSHomeDirectory())
                .appendingPathComponent("EdgeProfileDock/build/LauncherStub")
        ].compactMap { $0 }

        let fm = FileManager.default
        for url in candidates {
            if fm.isExecutableFile(atPath: url.path) {
                return url
            }
        }
        return nil
    }

    static func ensureApplicationsDirectory() throws {
        let fm = FileManager.default
        let dir = applicationsDirectory
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else {
            throw LauncherBuilderError.applicationsNotWritable
        }
        guard fm.isWritableFile(atPath: dir.path) else {
            throw LauncherBuilderError.applicationsNotWritable
        }
    }

    static func launcherURL(for profile: EdgeProfile, in directory: URL = applicationsDirectory) -> URL {
        let fm = FileManager.default
        let existing = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        if let owned = existing.sorted(by: { $0.path < $1.path }).first(where: { url in
            guard let info = ownedLauncherInfo(at: url, in: directory) else { return false }
            return belongsToProfile(info, profile: profile)
        }) {
            return directory.appendingPathComponent(owned.lastPathComponent)
        }

        let name = "Edge Profile - \(sanitizeFileName(profile.displayName))"
        let preferred = directory.appendingPathComponent("\(name).app")
        guard fm.fileExists(atPath: preferred.path) else { return preferred }

        let suffix = "\(profile.browser.displayName) \(sanitizeFileName(profile.directory))"
        var candidate = directory.appendingPathComponent("\(name) (\(suffix)).app")
        var number = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(name) (\(suffix) \(number)).app")
            number += 1
        }
        return candidate
    }

    static func ownedLauncherInfo(at url: URL, in directory: URL = applicationsDirectory) -> NSDictionary? {
        guard url.pathExtension == "app",
              url.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path,
              let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              values.isDirectory == true, values.isSymbolicLink == false,
              let info = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist")),
              info["EPDOwner"] as? String == "EdgeProfileDock" else { return nil }
        return info
    }

    private static func belongsToProfile(_ info: NSDictionary, profile: EdgeProfile) -> Bool {
        return info["EPDBrowser"] as? String == profile.browser.rawValue
            && info["EPDProfileDirectory"] as? String == profile.directory
    }

    /// 创建独立资料入口，供快捷启动与窗口图标使用。
    @discardableResult
    static func create(for profile: EdgeProfile) throws -> CreatedLauncher {
        try ensureApplicationsDirectory()
        let fm = FileManager.default
        guard fm.fileExists(atPath: profile.browser.appPath) else {
            throw LauncherBuilderError.browserMissing(profile.browser)
        }
        guard let stubSource = stubBinaryURL() else {
            throw LauncherBuilderError.stubMissing
        }

        let appURL = launcherURL(for: profile)
        let stagingDirectory = try fm.url(
            for: .itemReplacementDirectory,
            in: .userDomainMask,
            appropriateFor: applicationsDirectory,
            create: true
        )
        defer { try? fm.removeItem(at: stagingDirectory) }
        let stagedApp = stagingDirectory.appendingPathComponent(appURL.lastPathComponent)
        let contents = stagedApp.appendingPathComponent("Contents")
        let macos = contents.appendingPathComponent("MacOS")
        let resources = contents.appendingPathComponent("Resources")
        try fm.createDirectory(at: macos, withIntermediateDirectories: true)
        try fm.createDirectory(at: resources, withIntermediateDirectories: true)

        let execName = "EdgeProfileLauncher"
        let execURL = macos.appendingPathComponent(execName)
        try fm.copyItem(at: stubSource, to: execURL)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: execURL.path)

        let baseDisplay = "Edge Profile - \(sanitizeFileName(profile.displayName))"
        let fileName = appURL.deletingPathExtension().lastPathComponent
        let display = fileName.hasPrefix(baseDisplay + " (") ? fileName : baseDisplay
        let bundleID = bundleIdentifier(browser: profile.browser, directory: profile.directory)
        let usedAvatar = try ProfileArtwork.writeIcon(for: profile, to: resources.appendingPathComponent("AppIcon.icns"))

        let info: [String: Any] = [
            "CFBundleDevelopmentRegion": "zh-Hans",
            "CFBundleDisplayName": display,
            "CFBundleExecutable": execName,
            "CFBundleIconFile": "AppIcon",
            "CFBundleIdentifier": bundleID,
            "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleName": display,
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "1.0",
            "CFBundleVersion": "6",
            "LSMinimumSystemVersion": "14.0",
            "LSUIElement": true,
            "NSHighResolutionCapable": true,
            "NSSupportsAutomaticTermination": false,
            "NSSupportsSuddenTermination": false,
            "EPDOwner": "EdgeProfileDock",
            "EPDBrowser": profile.browser.rawValue,
            "EPDProfileDirectory": profile.directory,
            "EPDWrapperStyle": WindowDock.style,
            "EPDIconSource": usedAvatar ? "local-avatar" : "initial"
        ]

        let infoURL = contents.appendingPathComponent("Info.plist")
        let plistData = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try plistData.write(to: infoURL, options: .atomic)
        try "APPL????".write(to: contents.appendingPathComponent("PkgInfo"), atomically: true, encoding: .utf8)

        try sealBundle(at: stagedApp)

        if fm.fileExists(atPath: appURL.path) {
            guard let info = ownedLauncherInfo(at: appURL), belongsToProfile(info, profile: profile) else {
                throw LauncherBuilderError.writeFailed("目标位置已被占用，请重试。")
            }
            // 保留外层 App 的文件标识，程序坞的固定引用才能继续指向它。
            let installedContents = appURL.appendingPathComponent("Contents", isDirectory: true)
            _ = try fm.replaceItemAt(installedContents, withItemAt: contents, options: .usingNewMetadataOnly)
        } else {
            try fm.moveItem(at: stagedApp, to: appURL)
        }

        let launcher = CreatedLauncher(
            browser: profile.browser,
            profileDirectory: profile.directory,
            displayName: profile.displayName,
            appPath: appURL.path,
            createdAt: Date()
        )
        try ManifestStore.upsert(launcher)
        return launcher
    }

    static func windowDockIdentifier(for launcher: CreatedLauncher) -> String? {
        let url = URL(fileURLWithPath: launcher.appPath)
        let identifier = bundleIdentifier(browser: launcher.browser, directory: launcher.profileDirectory)
        guard let info = ownedLauncherInfo(at: url),
              info["EPDWrapperStyle"] as? String == WindowDock.style,
              info["EPDBrowser"] as? String == launcher.browser.rawValue,
              info["EPDProfileDirectory"] as? String == launcher.profileDirectory,
              info["CFBundleIdentifier"] as? String == identifier else { return nil }
        return identifier
    }

    static func sealBundle(at url: URL) throws {
        // 在图标和 Info.plist 就位后为整个启动器签名。
        for arguments in [["--force", "--sign", "-"], ["--verify", "--strict"]] {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            task.arguments = arguments + [url.path]
            let output = Pipe()
            task.standardOutput = output
            task.standardError = output
            try task.run()
            let details = output.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            guard task.terminationStatus == 0 else {
                let message = String(decoding: details, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                throw LauncherBuilderError.writeFailed(message.isEmpty ? "启动器签名验证失败。" : message)
            }
        }
    }

    static func delete(appPaths: [String]) throws {
        let fm = FileManager.default
        let existing = appPaths.filter { fm.fileExists(atPath: $0) }.map { URL(fileURLWithPath: $0) }
        if let foreign = existing.first(where: { ownedLauncherInfo(at: $0) == nil }) {
            throw LauncherBuilderError.launcherNotOwned(foreign.lastPathComponent)
        }
        for url in existing {
            try fm.removeItem(at: url)
        }
        try ManifestStore.remove(appPaths: Set(appPaths))
    }

    static func deleteAllOwnedLaunchers() throws {
        try delete(appPaths: ManifestStore.load().map(\.appPath))
    }

    static func sanitizeFileName(_ name: String) -> String {
        let invalid = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        let parts = name.components(separatedBy: invalid)
        let joined = parts.joined(separator: "_").trimmingCharacters(in: .whitespacesAndNewlines)
        return joined.isEmpty ? "Profile" : joined
    }

    private static func sanitizeBundleToken(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics
        return String(value.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
    }

    private static func bundleIdentifier(browser: EdgeBrowser, directory: String) -> String {
        "com.local.EdgeProfileDock.launcher.\(browser.rawValue).\(sanitizeBundleToken(directory))"
    }
}
