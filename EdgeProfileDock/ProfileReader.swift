import AppKit
import Darwin
import Foundation

enum ProfileReaderError: LocalizedError {
    case localStateMissing
    case localStateUnreadable
    case accessDenied
    case invalidJSON

    var errorDescription: String? {
        switch self {
        case .localStateMissing:
            return "未找到 Edge 资料配置（Local State）。"
        case .localStateUnreadable:
            return "无法读取 Edge 资料配置。"
        case .accessDenied:
            return "需要允许 EdgeProfileDock「访问其他 App 的数据」，才能读取 Edge 资料。"
        case .invalidJSON:
            return "Edge 资料配置格式无效。"
        }
    }
}

enum ProfileReader {
    private struct FileStamp: Equatable {
        let device: dev_t
        let fileNumber: ino_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
    }

    /// Local State 有数百 KB。管理窗和每个浏览器的窗口监听都会读取它，
    /// 文件未变化时共用上一次的解析结果。
    private static let cacheLock = NSLock()
    private static var parsedCache: [String: (stamp: FileStamp, infoCache: [String: Any])] = [:]
    private static var parsedFiles = 0

    static var parseCount: Int { cacheLock.withLock { parsedFiles } }

    static func loadProfiles(for browser: EdgeBrowser) throws -> [EdgeProfile] {
        try loadProfiles(for: browser, localStateURL: browser.localStateURL, userDataRoot: browser.userDataRoot)
    }

    static func loadInBackground(for browser: EdgeBrowser) async -> Result<[EdgeProfile], ProfileReaderError> {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                do {
                    continuation.resume(returning: .success(try loadProfiles(for: browser)))
                } catch {
                    continuation.resume(returning: .failure(error as? ProfileReaderError ?? .localStateUnreadable))
                }
            }
        }
    }

    static func loadProfiles(for browser: EdgeBrowser, localStateURL: URL, userDataRoot: URL) throws -> [EdgeProfile] {
        let infoCache = try parsedInfoCache(at: localStateURL)
        var profiles: [EdgeProfile] = []
        for (directory, value) in infoCache {
            guard let meta = value as? [String: Any] else { continue }
            let rawName = (meta["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let account = firstNonEmpty([
                meta["user_name"] as? String,
                meta["gaia_name"] as? String,
                meta["user_email"] as? String
            ]) ?? ""
            let displayName: String
            if rawName.isEmpty {
                displayName = directory == "Default" ? "Profile" : directory
            } else {
                displayName = rawName
            }

            let profileDir = userDataRoot.appendingPathComponent(directory)
            let available = FileManager.default.fileExists(atPath: profileDir.path)

            profiles.append(
                EdgeProfile(
                    browser: browser,
                    directory: directory,
                    displayName: displayName,
                    account: account,
                    isAvailable: available,
                    avatarURL: localAvatar(in: profileDir, fileName: meta["gaia_picture_file_name"] as? String)
                )
            )
        }

        return profiles.sorted { lhs, rhs in
            profileSortKey(lhs.directory) < profileSortKey(rhs.directory)
        }
    }

    private static func parsedInfoCache(at url: URL) throws -> [String: Any] {
        // 先打开文件，再检查缓存。即使文件戳没变，系统也可能已经撤销读取权限。
        let file: FileHandle
        do {
            file = try FileHandle(forReadingFrom: url)
        } catch {
            cacheLock.withLock { _ = parsedCache.removeValue(forKey: url.path) }
            if isPermissionDenied(error) { throw ProfileReaderError.accessDenied }
            let underlying = error as NSError
            if underlying.domain == NSCocoaErrorDomain &&
                [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(underlying.code) {
                throw ProfileReaderError.localStateMissing
            }
            throw ProfileReaderError.localStateUnreadable
        }
        defer { try? file.close() }
        let stamp = fileStamp(file)
        if let stamp, let cached = cacheLock.withLock({ parsedCache[url.path] }), cached.stamp == stamp {
            return cached.infoCache
        }

        let data: Data
        do {
            data = try file.readToEnd() ?? Data()
        } catch {
            cacheLock.withLock { _ = parsedCache.removeValue(forKey: url.path) }
            throw isPermissionDenied(error) ? ProfileReaderError.accessDenied : ProfileReaderError.localStateUnreadable
        }
        guard
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            let profile = json["profile"] as? [String: Any],
            let infoCache = profile["info_cache"] as? [String: Any]
        else {
            throw ProfileReaderError.invalidJSON
        }

        // 读取前后文件戳一致才缓存，避免把写入中途的内容当成最新结果。
        let finalStamp = fileStamp(file)
        cacheLock.withLock {
            parsedFiles += 1
            if let stamp, finalStamp == stamp {
                parsedCache[url.path] = (stamp, infoCache)
            } else {
                parsedCache.removeValue(forKey: url.path)
            }
        }
        return infoCache
    }

    private static func fileStamp(_ file: FileHandle) -> FileStamp? {
        var info = stat()
        guard fstat(file.fileDescriptor, &info) == 0 else { return nil }
        return FileStamp(
            device: info.st_dev, fileNumber: info.st_ino, size: info.st_size,
            modifiedSeconds: info.st_mtimespec.tv_sec, modifiedNanoseconds: info.st_mtimespec.tv_nsec
        )
    }

    static func isPermissionDenied(_ error: Error) -> Bool {
        let error = error as NSError
        if error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoPermissionError { return true }
        let candidates = [error, error.userInfo[NSUnderlyingErrorKey] as? NSError].compactMap { $0 }
        return candidates.contains { $0.domain == NSPOSIXErrorDomain && ($0.code == Int(EPERM) || $0.code == Int(EACCES)) }
    }

    private static func localAvatar(in directory: URL, fileName: String?) -> URL? {
        let root = directory.resolvingSymlinksInPath()
        for name in [fileName, "Edge Profile Picture.png"].compactMap({ $0 }) where !name.isEmpty {
            guard (name as NSString).lastPathComponent == name else { continue }
            let candidate = root.appendingPathComponent(name).resolvingSymlinksInPath()
            guard candidate.deletingLastPathComponent().path == root.path,
                  (try? candidate.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            return candidate
        }
        return nil
    }

    private static func firstNonEmpty(_ values: [String?]) -> String? {
        for value in values {
            if let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return value
            }
        }
        return nil
    }

    private static func profileSortKey(_ directory: String) -> (Int, Int, String) {
        if directory == "Default" { return (0, 0, directory) }
        if directory.hasPrefix("Profile ") {
            let n = Int(directory.dropFirst("Profile ".count)) ?? Int.max
            return (1, n, directory)
        }
        return (2, Int.max, directory)
    }
}

/// macOS 的「访问其他 App 的数据」授权。首次读取 Edge 资料时系统会自动询问；
/// 被拒绝后不会再问，需要清除本应用的记录后重新读取，或在
/// 「隐私与安全性 → 文件与文件夹 → EdgeProfileDock」中打开 Microsoft Edge。
/// 授权按签名证书记录，用同一证书构建的升级版本会沿用授权。
enum EdgeDataAccess {
    static let services = ["SystemPolicyAppData", "SystemPolicyAppDataDetailed"]
    static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders")!

    /// 只清除本应用在这两项服务中的记录，下次读取时系统会重新弹出授权窗口。
    static func resetDecisionInBackground() async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: resetDecision())
            }
        }
    }

    private static func resetDecision(bundleIdentifier: String = WindowDock.managerBundleIdentifier) -> Bool {
        services.map { service in
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            task.arguments = ["reset", service, bundleIdentifier]
            task.standardOutput = FileHandle.nullDevice
            task.standardError = FileHandle.nullDevice
            guard (try? task.run()) != nil else { return false }
            task.waitUntilExit()
            return task.terminationStatus == 0
        }.contains(true)
    }

    static func openSettings() {
        NSWorkspace.shared.open(settingsURL)
    }
}
