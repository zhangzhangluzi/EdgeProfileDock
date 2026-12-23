import Foundation
import Carbon
import XCTest
@testable import EdgeProfileDock

final class EdgeProfileDockTests: XCTestCase {
    func testQuitRecoversWithoutPressingTwice() throws {
        var now = 0.0
        let budget = WindowQueryBudget(deadline: 8, now: { now })
        var presses = 0
        let result = try budget.closeOnce(press: {
            presses += 1
            return .cannotComplete
        }, isOpen: {
            if now < 2 { throw WindowQueryBudget.Failure.unavailable }
            if now < 4 { return nil }
            return now < 5
        }, pause: { now += $0 })
        XCTAssertEqual(result, .closed)
        XCTAssertEqual(presses, 1)
    }

    func testQuitDistinguishesMissingResponseFromOpenWindow() throws {
        var now = 0.0
        let budget = WindowQueryBudget(deadline: 1, now: { now })
        XCTAssertThrowsError(try budget.closeOnce(press: { .success }, isOpen: { nil }, pause: { now += $0 })) {
            XCTAssertEqual($0 as? WindowQueryBudget.Failure, .unavailable)
        }
        now = 0
        XCTAssertEqual(try budget.closeOnce(press: { .success }, isOpen: { true }, pause: { now += $0 }), .stillOpen)
        XCTAssertLessThanOrEqual(now, 1)
    }

    func testQuitRetriesMissingButtonButStopsOnPermissionError() throws {
        var now = 0.0
        let budget = WindowQueryBudget(deadline: 1, now: { now })
        let button: Int = try budget.quitRead(pause: { now += $0 }) { now < 0.2 ? nil : 1 }
        XCTAssertEqual(button, 1)
        XCTAssertThrowsError(try budget.quitRead(pause: { _ in XCTFail() }) { () -> Int? in
            throw WindowQueryBudget.Failure.accessibilityRequired
        })
    }

    func testTimedOutReadAbortsScanButDoesNotRepeatActions() throws {
        let budget = WindowQueryBudget(deadline: 1, now: { 0 })
        XCTAssertThrowsError(try budget.readAttribute { .cannotComplete }) {
            XCTAssertEqual($0 as? WindowQueryBudget.Failure, .unavailable)
        }
        XCTAssertEqual(try budget.readAttribute { .noValue }, .noValue)
        XCTAssertEqual(try budget.accessibilityCall { .cannotComplete }, .cannotComplete)
    }

    func testFocusRetryKeepsExistingOnlyAndDropsObsoleteRequests() {
        let request = UUID()
        func action(_ latest: UUID, enabled: Bool = true) -> ProfileOpenRetry.Action? {
            ProfileOpenRetry.action(existingOnly: true, request: request, latest: latest, enabled: enabled)
        }
        XCTAssertEqual(action(request), .focusExisting)
        XCTAssertNil(action(UUID()))
        XCTAssertNil(action(request, enabled: false))
        XCTAssertEqual(ProfileOpenRetry.action(
            existingOnly: false, request: request, latest: UUID(), enabled: false
        ), .reloadProfiles)
    }

    func testProfileOpenRetriesOnlyOnceWithinDeadline() {
        var retry = ProfileOpenRetry()
        XCTAssertFalse(retry.take(for: .handled, remaining: 2))
        XCTAssertFalse(retry.take(for: .browserClosed, remaining: 2))
        XCTAssertFalse(retry.take(for: .accessibilityRequired, remaining: 2))
        XCTAssertFalse(retry.take(for: .unavailable, remaining: 0.4))
        XCTAssertTrue(retry.take(for: .unavailable, remaining: 1))
        XCTAssertFalse(retry.take(for: .unavailable, remaining: 0.8))
    }

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("EdgeProfileDockTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    @MainActor
    func testProfileQuitUsesKernelPeerPIDAndReturnsWindowResult() async throws {
        let pid = ProcessInfo.processInfo.processIdentifier
        let server = try XCTUnwrap(ProfileQuitServer { peerPID, reply in
            XCTAssertEqual(peerPID, pid)
            reply(.stillOpen)
        })
        let path = server.path
        let result = await Task.detached {
            ProfileQuitChannel.request(at: path, from: pid)
        }.value
        withExtendedLifetime(server) { XCTAssertEqual(result, .stillOpen) }
    }

    private func profile(_ name: String, browser: EdgeBrowser = .edge, directory: String = "Default") -> EdgeProfile {
        EdgeProfile(browser: browser, directory: directory, displayName: name, account: "", isAvailable: true, avatarURL: nil)
    }

    private func launcher(at url: URL, for profile: EdgeProfile) throws {
        let contents = url.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let info: [String: Any] = [
            "EPDOwner": "EdgeProfileDock",
            "EPDBrowser": profile.browser.rawValue,
            "EPDProfileDirectory": profile.directory
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))
    }

    func testSameNameUsesDistinctPathsAndPreservesExistingLauncher() throws {
        let first = profile("同名")
        let beta = profile("同名", browser: .edgeBeta)
        let existing = LauncherBuilder.launcherURL(for: first, in: directory)
        try launcher(at: existing, for: first)

        let other = LauncherBuilder.launcherURL(for: beta, in: directory)
        XCTAssertNotEqual(existing, other)
        XCTAssertTrue(other.lastPathComponent.contains("Microsoft Edge Beta"))
        XCTAssertEqual(LauncherBuilder.launcherURL(for: first, in: directory).path, existing.path)

        try launcher(at: other, for: beta)
        XCTAssertEqual(LauncherBuilder.launcherURL(for: beta, in: directory).path, other.path)
        XCTAssertNotNil(LauncherBuilder.ownedLauncherInfo(at: existing, in: directory))
    }

    func testRenamedProfileKeepsItsOriginalPath() throws {
        let original = profile("原名称", directory: "Profile 1")
        let existing = LauncherBuilder.launcherURL(for: original, in: directory)
        try launcher(at: existing, for: original)

        let renamed = profile("新名称", directory: "Profile 1")
        XCTAssertEqual(LauncherBuilder.launcherURL(for: renamed, in: directory).path, existing.path)
    }

    func testAppKitUpgradeKeepsPinnedBundleAndArtwork() throws {
        let launcher = CreatedLauncher(
            browser: .edge, profileDirectory: "Default", displayName: "资料",
            appPath: directory.appendingPathComponent("Edge Profile - 资料.app").path, createdAt: Date()
        )
        let app = URL(fileURLWithPath: launcher.appPath)
        let contents = app.appendingPathComponent("Contents")
        let resources = contents.appendingPathComponent("Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let infoURL = contents.appendingPathComponent("Info.plist")
        let iconURL = resources.appendingPathComponent("AppIcon.icns")
        let frameworks = contents.appendingPathComponent("Frameworks")
        try FileManager.default.createDirectory(at: frameworks, withIntermediateDirectories: true)
        let library = frameworks.appendingPathComponent("LauncherAppKit.dylib")
        let libraryData = Data("launcher runtime from 1.2.23".utf8)
        try libraryData.write(to: library)
        let icon = Data("original artwork".utf8)
        try icon.write(to: iconURL)
        let identifier = "com.local.EdgeProfileDock.launcher.edge.Default"
        let info: [String: Any] = [
            "CFBundleIdentifier": identifier, "CFBundleExecutable": "EdgeProfileLauncher",
            "CFBundlePackageType": "APPL", "CFBundleVersion": "7", "LSUIElement": true,
            "EPDOwner": "EdgeProfileDock", "EPDBrowser": "edge", "EPDProfileDirectory": "Default",
            "EPDWrapperStyle": "window-dock"
        ]
        let original = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try original.write(to: infoURL)
        let identity = try FileManager.default.attributesOfItem(atPath: app.path)[.systemFileNumber] as? NSNumber
        XCTAssertNotNil(identity)
        let invalid = directory.appendingPathComponent("missing")
        XCTAssertThrowsError(try LauncherBuilder.upgradeRuntime(for: launcher, using: invalid, in: directory))
        XCTAssertEqual(try Data(contentsOf: infoURL), original)
        XCTAssertEqual(try Data(contentsOf: iconURL), icon)
        XCTAssertEqual(try Data(contentsOf: library), libraryData)

        let stub = URL(fileURLWithPath: "/usr/bin/true")
        try LauncherBuilder.upgradeRuntime(for: launcher, using: stub, in: directory)
        let updated = try XCTUnwrap(NSDictionary(contentsOf: infoURL))
        XCTAssertEqual(updated["CFBundleIdentifier"] as? String, identifier)
        XCTAssertEqual(updated["CFBundleVersion"] as? String, "10")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: app.path)[.systemFileNumber] as? NSNumber, identity)
        XCTAssertEqual(try Data(contentsOf: iconURL), icon)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: contents.appendingPathComponent("MacOS/EdgeProfileLauncher").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: frameworks.path))
        try LauncherBuilder.upgradeRuntime(for: launcher, using: invalid, in: directory)
    }

    func testForeignAndAlreadyOccupiedPathsAreNeverSelected() throws {
        let person = profile("资料", directory: "Profile 1")
        let preferred = LauncherBuilder.launcherURL(for: person, in: directory)
        try Data("foreign".utf8).write(to: preferred)
        let alternative = LauncherBuilder.launcherURL(for: person, in: directory)
        XCTAssertNotEqual(alternative, preferred)

        try Data("foreign".utf8).write(to: alternative)
        let numbered = LauncherBuilder.launcherURL(for: person, in: directory)
        XCTAssertNotEqual(numbered, preferred)
        XCTAssertNotEqual(numbered, alternative)
        XCTAssertEqual(try Data(contentsOf: preferred), Data("foreign".utf8))
        XCTAssertEqual(try Data(contentsOf: alternative), Data("foreign".utf8))
    }

    func testTransientLauncherFailuresHaveBoundedRetries() {
        var state = LauncherRetryState()
        XCTAssertTrue(state.canRetry(at: 0))
        state.recordFailure(at: 10)
        XCTAssertFalse(state.canRetry(at: 10.9))
        XCTAssertTrue(state.canRetry(at: 11))
        state.recordFailure(at: 11)
        XCTAssertFalse(state.canRetry(at: 14.9))
        XCTAssertTrue(state.canRetry(at: 15))
        state.recordFailure(at: 15)
        XCTAssertTrue(state.exhausted)
        XCTAssertFalse(state.canRetry(at: 100))
    }

    @MainActor
    func testStartupAccessibilityCheckDoesNotSkipEventRegistration() throws {
        let suite = "EdgeProfileDockTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "ShowProfileWindowIcons")
        let monitor = ProfileWindowMonitor(defaults: defaults)
        monitor.checkAccessibility()
        XCTAssertFalse(monitor.isObservingEvents)

        monitor.configure([])
        XCTAssertTrue(monitor.isObservingEvents)
        monitor.isEnabled = false
        XCTAssertFalse(monitor.isObservingEvents)
        monitor.isEnabled = true
        XCTAssertTrue(monitor.isObservingEvents)
        monitor.isEnabled = false
    }

    @MainActor
    func testWindowMonitoringReusesAccessibilityStatusUntilChecked() throws {
        let suite = "EdgeProfileDockTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "ShowProfileWindowIcons")
        var checks = 0
        var trusted = true
        let monitor = ProfileWindowMonitor(defaults: defaults) {
            checks += 1
            return trusted
        }
        XCTAssertEqual(checks, 1)
        monitor.configure([])
        monitor.isEnabled = false
        monitor.isEnabled = true
        XCTAssertEqual(checks, 1)
        XCTAssertNil(monitor.fallbackInterval)

        trusted = false
        monitor.checkAccessibility()
        XCTAssertEqual(checks, 2)
        XCTAssertFalse(monitor.hasAccessibility)
        XCTAssertNil(monitor.fallbackInterval)
        monitor.isEnabled = false
    }

    @MainActor
    func testFallbackStopsWithoutTrackedWindowsAndSlowsWhenStable() {
        XCTAssertNil(ProfileWindowMonitor.fallbackInterval(trackingWindows: false, needsRecovery: false))
        XCTAssertNil(ProfileWindowMonitor.fallbackInterval(trackingWindows: false, needsRecovery: true))
        XCTAssertEqual(ProfileWindowMonitor.fallbackInterval(trackingWindows: true, needsRecovery: true), 2.5)
        XCTAssertEqual(ProfileWindowMonitor.fallbackInterval(trackingWindows: true, needsRecovery: false), 60)
    }

    func testUnrecognizedProfilesRequestOneReadPerNewName() {
        var refresh = UnrecognizedProfileRefresh()
        XCTAssertFalse(refresh.shouldReadProfiles(for: []))
        XCTAssertTrue(refresh.shouldReadProfiles(for: ["新资料"]))
        XCTAssertFalse(refresh.shouldReadProfiles(for: ["新资料"]))
        XCTAssertTrue(refresh.shouldReadProfiles(for: ["新资料", "另一份资料"]))
        XCTAssertFalse(refresh.shouldReadProfiles(for: ["另一份资料"]))
    }

    func testWindowQueryReportsAccessDenialSeparatelyFromOtherFailures() throws {
        let budget = WindowQueryBudget(deadline: 1.2, now: { 0 })
        XCTAssertThrowsError(try budget.accessibilityCall { .apiDisabled }) {
            XCTAssertEqual($0 as? WindowQueryBudget.Failure, .accessibilityRequired)
        }
        XCTAssertEqual(try budget.accessibilityCall { .cannotComplete }, .cannotComplete)
    }

    func testWindowQueryUsesOneDeadlineAcrossOperations() throws {
        var now: TimeInterval = 0
        let budget = WindowQueryBudget(deadline: 1.2, now: { now })
        try budget.call { now += 0.5 }
        try budget.call { now += 0.5 }
        try budget.call { now += 0.18 }
        XCTAssertThrowsError(try budget.call { XCTFail("截止时限后不应再发出 AX 调用") })
    }

    func testOnlyUnambiguousProfileAliasIsAccepted() {
        let profiles = [profile("甲"), profile("乙", directory: "Profile 1")]
        let alias = EdgeWindows.profileMenuAlias(["甲", "别名"], profiles: profiles)
        XCTAssertEqual(alias?.name, "别名")
        XCTAssertEqual(alias?.directory, "Profile 1")
        XCTAssertNil(EdgeWindows.profileMenuAlias(["别名一", "别名二"], profiles: profiles))
        XCTAssertNil(EdgeWindows.profileMenuAlias(["甲", "甲"], profiles: profiles))
    }

    func testLoginLaunchStaysInBackground() {
        let event = NSAppleEventDescriptor(
            eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEOpenApplication),
            targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID)
        )
        XCTAssertFalse(LoginLaunch.startsInBackground(event: event, loginEnabled: true))
        event.setParam(NSAppleEventDescriptor(enumCode: AEKeyword(keyAELaunchedAsLogInItem)), forKeyword: AEKeyword(keyAEPropData))
        XCTAssertTrue(LoginLaunch.startsInBackground(event: event, loginEnabled: true))
        XCTAssertTrue(LoginLaunch.startsInBackground(event: nil, loginEnabled: true))
        XCTAssertFalse(LoginLaunch.startsInBackground(event: nil, loginEnabled: false))
    }

    private func signedFixture(version: String, name: String) throws -> URL {
        let app = directory.appendingPathComponent(name, isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        let macOS = contents.appendingPathComponent("MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: macOS.appendingPathComponent("Fixture"))
        let info: [String: Any] = [
            "CFBundleIdentifier": WindowDock.managerBundleIdentifier,
            "CFBundleExecutable": "Fixture",
            "CFBundleName": "Fixture",
            "CFBundlePackageType": "APPL",
            "CFBundleVersion": version
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))
        let signer = Process()
        signer.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        signer.arguments = ["--force", "--sign", "-", app.path]
        try signer.run()
        signer.waitUntilExit()
        XCTAssertEqual(signer.terminationStatus, 0)
        return app
    }

    func testInstallStagesSameSignatureAndRejectsDifferentSignature() throws {
        let source = try signedFixture(version: "1", name: "Source.app")
        let destination = directory.appendingPathComponent("Installed.app", isDirectory: true)
        try FileManager.default.copyItem(at: source, to: destination)
        try UninstallService.installCopy(from: source, to: destination)
        XCTAssertEqual(Bundle(url: destination)?.object(forInfoDictionaryKey: "CFBundleVersion") as? String, "1")

        let different = try signedFixture(version: "2", name: "Different.app")
        XCTAssertThrowsError(try UninstallService.installCopy(from: different, to: destination))
        let info = try Data(contentsOf: destination.appendingPathComponent("Contents/Info.plist"))
        let decoded = try XCTUnwrap(PropertyListSerialization.propertyList(from: info, format: nil) as? [String: Any])
        XCTAssertEqual(decoded["CFBundleVersion"] as? String, "1")
    }

    func testLauncherSigningSealsResources() throws {
        let app = try signedFixture(version: "1", name: "Launcher.app")
        let resources = app.appendingPathComponent("Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: false)
        let icon = resources.appendingPathComponent("AppIcon.icns")
        try Data("first icon".utf8).write(to: icon)
        try LauncherBuilder.sealBundle(at: app)

        let verify = Process()
        verify.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        verify.arguments = ["--verify", "--strict", app.path]
        try Data("changed icon".utf8).write(to: icon)
        verify.standardError = FileHandle.nullDevice
        try verify.run()
        verify.waitUntilExit()
        XCTAssertNotEqual(verify.terminationStatus, 0)
    }

    func testUninstallWaitsForConfirmedMoveBeforeCleanup() throws {
        let app = directory.appendingPathComponent("Installed.app")
        let settings = directory.appendingPathComponent("settings.json")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: false)
        try Data().write(to: settings)
        var didCleanUp = false

        XCTAssertThrowsError(try UninstallService.moveToTrash([app, settings], using: { $0 }) {
            didCleanUp = true
        })
        XCTAssertFalse(didCleanUp)
        XCTAssertTrue(FileManager.default.fileExists(atPath: app.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: settings.path))
    }

    func testUninstallRestoresAppIfMovingSettingsFails() throws {
        let app = directory.appendingPathComponent("Installed.app")
        let settings = directory.appendingPathComponent("settings.json")
        let trashApp = directory.appendingPathComponent("Trashed.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: false)
        try Data().write(to: settings)

        XCTAssertThrowsError(try UninstallService.moveToTrash([app, settings], using: { url in
            if url == settings { throw CocoaError(.fileWriteNoPermission) }
            try FileManager.default.moveItem(at: url, to: trashApp)
            return trashApp
        }) {
            XCTFail("所有项目移走之前不应注销登录项")
        })
        XCTAssertTrue(FileManager.default.fileExists(atPath: app.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: settings.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: trashApp.path))
    }

    func testRealSignedUpgradeWhenFixturesProvided() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let oldPath = environment["EPD_TEST_INSTALLED"],
              let newPath = environment["EPD_TEST_CANDIDATE"] else {
            throw XCTSkip("未提供签名升级测试用的应用路径")
        }
        let old = URL(fileURLWithPath: oldPath, isDirectory: true)
        let candidate = URL(fileURLWithPath: newPath, isDirectory: true)
        let destination = directory.appendingPathComponent("Installed.app", isDirectory: true)
        try FileManager.default.copyItem(at: old, to: destination)
        try UninstallService.installCopy(from: candidate, to: destination)
        let version = Bundle(url: candidate)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        XCTAssertNotNil(version)
        XCTAssertEqual(Bundle(url: destination)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String, version)
        let executable = "Contents/MacOS/EdgeProfileDock"
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent(executable)),
                       try Data(contentsOf: candidate.appendingPathComponent(executable)))
    }

    func testRelaunchWaitsForPreviousProcess() throws {
        let opener = directory.appendingPathComponent("test opener")
        try "#!/bin/sh\nprintf '%s' \"$1\" > \"$2.received\"\n".write(
            to: opener, atomically: true, encoding: .utf8
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: opener.path)
        let previous = Process()
        previous.executableURL = URL(fileURLWithPath: "/bin/sleep")
        previous.arguments = ["1"]
        try previous.run()
        let destination = directory.appendingPathComponent("Installed App.app")
        let marker = URL(fileURLWithPath: destination.path + ".received")
        let helper = try UninstallService.relaunchAfterExit(destination, waitingFor: previous.processIdentifier, using: opener)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        previous.waitUntilExit()
        helper.waitUntilExit()
        XCTAssertEqual(helper.terminationStatus, 0)
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "-a")
    }

    func testAppearanceDefaultsToMenuBarOnly() throws {
        let suite = "EdgeProfileDockTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppearanceSettings.load(from: defaults)
        XCTAssertFalse(settings.showInDock)
        XCTAssertTrue(settings.showInMenuBar)

        AppearanceSettings(showInDock: true, showInMenuBar: true).save(to: defaults)
        XCTAssertEqual(AppearanceSettings.load(from: defaults), AppearanceSettings(showInDock: true, showInMenuBar: true))
    }

    func testAppearanceTogglesAreIndependentAndMayBothBeOff() throws {
        let suite = "EdgeProfileDockTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let hidden = AppearanceSettings(showInDock: false, showInMenuBar: false)
        hidden.save(to: defaults)
        XCTAssertEqual(AppearanceSettings.load(from: defaults), hidden)

        let dockOnly = AppearanceSettings(showInDock: true, showInMenuBar: false)
        dockOnly.save(to: defaults)
        XCTAssertEqual(AppearanceSettings.load(from: defaults), dockOnly)
    }

    func testPermissionErrorsAreRecognizedAsDataAccessDenial() throws {
        let denied = NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError,
                             userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))])
        XCTAssertTrue(ProfileReader.isPermissionDenied(denied))
        XCTAssertTrue(ProfileReader.isPermissionDenied(NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))))
        XCTAssertFalse(ProfileReader.isPermissionDenied(NSError(domain: NSCocoaErrorDomain, code: NSFileReadCorruptFileError)))

        let unreadable = directory.appendingPathComponent("Local State")
        try Data("{}".utf8).write(to: unreadable)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: unreadable.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: unreadable.path) }
        XCTAssertThrowsError(try Data(contentsOf: unreadable)) { XCTAssertTrue(ProfileReader.isPermissionDenied($0)) }
    }

    func testLocalStateIsParsedOnceUntilFileChanges() throws {
        let localState = directory.appendingPathComponent("Local State")
        func write(_ name: String) throws {
            let json = #"{"profile":{"info_cache":{"Default":{"name":"\#(name)"}}}}"#
            try Data(json.utf8).write(to: localState, options: .atomic)
        }
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("Default"), withIntermediateDirectories: true)
        try write("第一")

        let before = ProfileReader.parseCount
        let first = try ProfileReader.loadProfiles(for: .edge, localStateURL: localState, userDataRoot: directory)
        XCTAssertEqual(first.map(\.displayName), ["第一"])
        XCTAssertTrue(first[0].isAvailable)
        _ = try ProfileReader.loadProfiles(for: .edge, localStateURL: localState, userDataRoot: directory)
        XCTAssertEqual(ProfileReader.parseCount - before, 1, "文件未变化时应复用解析结果")

        try write("第二个资料")
        let second = try ProfileReader.loadProfiles(for: .edge, localStateURL: localState, userDataRoot: directory)
        XCTAssertEqual(second.map(\.displayName), ["第二个资料"])
        XCTAssertEqual(ProfileReader.parseCount - before, 2)
    }

    func testCachedProfilesAreUnavailableAfterReadPermissionIsRevoked() throws {
        let localState = directory.appendingPathComponent("Local State")
        let json = #"{"profile":{"info_cache":{"Default":{"name":"资料"}}}}"#
        try Data(json.utf8).write(to: localState, options: .atomic)
        _ = try ProfileReader.loadProfiles(for: .edgeBeta, localStateURL: localState, userDataRoot: directory)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: localState.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: localState.path) }

        XCTAssertThrowsError(try ProfileReader.loadProfiles(for: .edgeBeta, localStateURL: localState, userDataRoot: directory)) {
            XCTAssertEqual($0 as? ProfileReaderError, .accessDenied)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: localState.path)
        let recovered = try ProfileReader.loadProfiles(for: .edgeBeta, localStateURL: localState, userDataRoot: directory)
        XCTAssertEqual(recovered.map(\.displayName), ["资料"])
    }
}
