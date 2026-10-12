//
//  PlayApp.swift
//  PlayCover
//

import Cocoa
import Foundation
import IOKit.pwr_mgt

enum PlayAppLaunchMode: String {
    case normal
    case fresh
}

struct PlayAppLaunchResult {
    let requestAccepted: Bool
    let runningApplication: NSRunningApplication?

    static let failed = PlayAppLaunchResult(requestAccepted: false, runningApplication: nil)
}

enum NativeScalingChangeResult {
    case applied
    case appRunning
    case failed
}

class PlayApp: BaseApp {
    // MARK: - Static
    public static let bundleIDCacheURL = PlayTools.playCoverContainer.appendingPathComponent("CACHE")

    public static var bundleIDCache: [String] {
        get throws {
            (try String(contentsOf: bundleIDCacheURL))
                .split(whereSeparator: \.isNewline)
                .map { String($0) }
        }
    }

    // MARK: - Instance State
    var displaySleepAssertionID: IOPMAssertionID?
    public var isStarting = false
    var sessionDisableKeychain: Bool = false

    // MARK: - Init
    override init(appUrl: URL) {
        super.init(appUrl: appUrl)

        keymapping.reloadKeymapCache()

        removeAlias()
        createAlias()

        loadDiscordIPC()
    }

    // MARK: - Computed
    var searchText: String {
        info.displayName.lowercased()
            .appending(" ")
            .appending(info.bundleName)
            .lowercased()
    }

    var name: String {
        info.displayName.isEmpty ? info.bundleName : info.displayName
    }

    // MARK: - Paths / Singletons
    static let aliasDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Applications")
        .appendingPathComponent("PlayCover")

    lazy var aliasURL = PlayApp.aliasDirectory.appendingPathComponent(name).appendingPathExtension("app")
    lazy var playChainURL = KeyCover.playChainPath.appendingPathComponent(info.bundleIdentifier)

    lazy var settings = AppSettings(info)
    lazy var keymapping = Keymapping(info)
    lazy var container = AppContainer(bundleId: info.bundleIdentifier)

    // MARK: - Launch
    @discardableResult
    func launch(mode: PlayAppLaunchMode = .normal,
                runningTimeout: TimeInterval = 5) async -> PlayAppLaunchResult {
        isStarting = true
        defer { isStarting = false }

        do {
            guard try await prepareForLaunch() else { return .failed }
            clearDebugAffectingEnvironment()

            if settings.openWithLLDB {
                guard mode == .normal else {
                    throw "Fresh launch is unavailable while LLDB launch is enabled"
                }
                applyNativeMacOSScaling()
                try Shell.lldb(executable, withTerminalWindow: settings.openLLDBWithTerminal)
                let runningApp = await waitForRunningApplication(timeout: runningTimeout)
                if let runningApp = runningApp {
                    monitorApplication(runningApp)
                }
                return PlayAppLaunchResult(requestAccepted: true, runningApplication: runningApp)
            }
            return try await runAppExec(mode: mode, runningTimeout: runningTimeout)
        } catch {
            Log.shared.error(error)
        }
        return .failed
    }

    private func prepareForLaunch() async throws -> Bool {
        if prohibitedToPlay {
            await clearAllCache()
            throw PlayCoverError.appProhibited
        } else if maliciousProhibited {
            await clearAllCache()
            deleteApp()
            throw PlayCoverError.appMaliciousProhibited
        }

        AppsVM.shared.fetchApps()
        if await VersionCheck.shared.checkNewVersion(myApp: self) { return false }

        settings.sync()

        // Assemble PlugIns/localizations before signing so the seal covers the final bundle.
        var resourcesChanged = false
        if hasPlayTools() {
            resourcesChanged = try PlayTools.installPluginInIPA(url)
        }

        var verifiedWithoutModification = false
        if try !Entitlements.areEntitlementsValid(app: self) {
            try sign()
        } else if resourcesChanged {
            // codesign -dv still reports Info.plist entries after a resource changes.
            try Shell.signApp(executable)
        } else if !isBundleSignatureValid() {
            try Shell.signApp(executable)
        } else if try !isInfoPlistSigned() {
            try Shell.signApp(executable)
        } else {
            verifiedWithoutModification = true
        }
        if !verifiedWithoutModification {
            guard isBundleSignatureValid() else {
                Log.shared.error("The app signature is still invalid after signing, so launch was stopped.")
                return false
            }
        }

        // LaunchServices opens aliasURL. Rebuild after inject/sign so the copied
        // Info.plist matches the sealed bundle (macOS 27 -54 / "open (null)").
        removeAlias()
        createAlias()

        await unlockKeyCover()
        guard try PlayTools.isInstalled() else {
            Log.shared.error("PlayTools are not installed! Please move PlayCover.app into Applications!")
            return false
        }
        guard try Macho.isMachoValidArch(executable) else {
            Log.shared.error("The app threw an error during conversion.")
            return false
        }
        return true
    }
}

// MARK: - Environment Management
extension PlayApp {
    static let introspection: String = "/usr/lib/system/introspection"
    static let iosFrameworks: String = "/System/iOSSupport/System/Library/Frameworks"

    /// Common Metal and capture related environment keys used in multiple places
    private static let metalEnvKeys: [String] = [
        "METAL_DEVICE_WRAPPER_TYPE",
        "METAL_DEBUG_LAYER",
        "MTL_DEBUG_LAYER",
        "METAL_API_VALIDATION",
        "METAL_SHADER_VALIDATION",
        "METAL_SHADER_VALIDATION_OPTIONS",
        "METAL_CAPTURE_ENABLED",
        "METAL_CAPTURE_OUTPUT_FILE",
        "METAL_CAPTURE_TYPE",
        "METAL_FORCE_LAZY_COMPILATION",
        "METAL_FRAME_CAPTURE_ENABLED",
        "METAL_ERROR_MODE",
        "MTLCaptureEnabled"
    ]

    // clear environment variables that can force debug wrappers or validation layers
    func clearDebugAffectingEnvironment() {
        // Clear DYLD_* variables inherited from Xcode or other debuggers
        for (key, _) in ProcessInfo.processInfo.environment where key.hasPrefix("DYLD_") {
            unsetenv(key)
        }

        // Clear common Metal debug and capture related variables
        for key in PlayApp.metalEnvKeys {
            unsetenv(key)
        }
    }

    // MARK: - Native Scaling
    @discardableResult
    func resetSettings() -> Bool {
        guard !isAppRunning() else { return false }

        return NativeScalingPreferences.apply(
            bundleIdentifier: info.bundleIdentifier,
            container: container,
            enabled: false,
            commit: {
                guard !self.isAppRunning() else { return false }
                return self.settings.reset()
            }
        )
    }

    func changeNativeMacOSScaling(enabled: Bool,
                                  updatedSettings: AppSettingsData) -> NativeScalingChangeResult {
        guard !isAppRunning() else { return .appRunning }

        var candidate = updatedSettings
        candidate.bundleIdentifier = info.bundleIdentifier
        candidate.macOSNativeScaling = enabled
        var blockedByRunningApp = false
        let applied = NativeScalingPreferences.apply(
            bundleIdentifier: info.bundleIdentifier,
            container: container,
            enabled: enabled,
            commit: {
                guard !self.isAppRunning() else {
                    blockedByRunningApp = true
                    return false
                }
                return self.settings.replace(with: candidate)
            }
        )
        if applied {
            return .applied
        }
        return blockedByRunningApp || isAppRunning() ? .appRunning : .failed
    }

    @discardableResult
    func applyNativeMacOSScaling(enabled: Bool? = nil) -> Bool {
        NativeScalingPreferences.apply(
            bundleIdentifier: info.bundleIdentifier,
            container: container,
            enabled: enabled ?? settings.settings.usesMacOSNativeScaling
        )
    }

    func isAppRunning() -> Bool {
        NSRunningApplication
            .runningApplications(withBundleIdentifier: info.bundleIdentifier)
            .contains { !$0.isTerminated }
    }

    func runAppExec(mode: PlayAppLaunchMode = .normal,
                    runningTimeout: TimeInterval = 5) async throws -> PlayAppLaunchResult {
        // Prevent propagating debugging-related variables to child process
        for (key, _) in ProcessInfo.processInfo.environment where key.hasPrefix("DYLD_") {
            unsetenv(key)
        }
        for key in PlayApp.metalEnvKeys {
            unsetenv(key)
        }

        applyNativeMacOSScaling()

        var result: PlayAppLaunchResult
        switch mode {
        case .normal:
            result = try await openApplicationNormally()
        case .fresh:
            try Shell.run(print: false, "/usr/bin/open", "-F", aliasURL.path)
            result = PlayAppLaunchResult(requestAccepted: true, runningApplication: nil)
        }

        if result.runningApplication == nil {
            let runningApp = await waitForRunningApplication(timeout: runningTimeout)
            result = PlayAppLaunchResult(
                requestAccepted: result.requestAccepted,
                runningApplication: runningApp
            )
        }

        if let runningApp = result.runningApplication {
            monitorApplication(runningApp)
        }
        return result
    }

    private func openApplicationNormally() async throws -> PlayAppLaunchResult {
        let config = NSWorkspace.OpenConfiguration()
        return try await withCheckedThrowingContinuation { continuation in
            NSWorkspace.shared.openApplication(
                at: aliasURL,
                configuration: config,
                completionHandler: { runningApp, error in
                    if let error = error {
                        continuation.resume(throwing: error)
                        return
                    }
                    continuation.resume(returning: PlayAppLaunchResult(
                        requestAccepted: true,
                        runningApplication: runningApp
                    ))
                }
            )
        }
    }

    private func waitForRunningApplication(timeout: TimeInterval) async -> NSRunningApplication? {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if let runningApp = NSRunningApplication
                .runningApplications(withBundleIdentifier: info.bundleIdentifier)
                .first(where: { !$0.isTerminated }) {
                return runningApp
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        } while Date() < deadline
        return nil
    }

    private func monitorApplication(_ runningApp: NSRunningApplication) {
        // Run a thread loop in the background to handle background tasks.
        Task(priority: .background) {
            while !runningApp.isTerminated {
                if runningApp.isActive {
                    self.disableTimeOut()
                } else {
                    self.enableTimeOut()
                }
                sleep(1)
            }
            sleep(1)
            // Things that are run after the app is closed.
            self.lockKeyCover()
        }
    }
}

// MARK: - Management
extension PlayApp {
    func disableTimeOut() {
        if displaySleepAssertionID != nil { return }

        let reason = "PlayCover: \(info.bundleIdentifier) is disabling sleep" as CFString
        var assertionID: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypeNoDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason,
            &assertionID
        )
        if result == kIOReturnSuccess {
            displaySleepAssertionID = assertionID
        }
    }

    func enableTimeOut() {
        if let assertionID = displaySleepAssertionID {
            IOPMAssertionRelease(assertionID)
            displaySleepAssertionID = nil
        }
    }
}

// MARK: - KeyCover
extension PlayApp {
    func unlockKeyCover() async {
        if KeyCover.shared.isKeyCoverEnabled() {
            let keychain = KeyCover.shared.listKeychains()
                .first(where: { $0.appBundleID == self.info.bundleIdentifier })

            if let keychain = keychain, keychain.chainEncryptionStatus {
                try? await KeyCover.shared.unlockChain(keychain)

                if KeyCover.shared.keyCoverPlainTextKey == nil {
                    // Pop an alert telling the user that keychain was not unlocked
                    // and keychain is disabled for the session
                    Task { @MainActor in
                        let alert = NSAlert()
                        alert.messageText = NSLocalizedString("keycover.alert.title", comment: "")
                        alert.informativeText = NSLocalizedString("keycover.alert.content", comment: "")
                        alert.alertStyle = .warning
                        alert.addButton(withTitle: NSLocalizedString("button.OK", comment: ""))
                        alert.runModal()
                    }
                    settings.settings.playChain = false
                    sessionDisableKeychain = true
                }
            }
        }
    }

    func lockKeyCover() {
        if KeyCover.shared.isKeyCoverEnabled() {
            if sessionDisableKeychain {
                settings.settings.playChain = true
                sessionDisableKeychain = false
                return
            }

            let keychain = KeyCover.shared.listKeychains()
                .first(where: { $0.appBundleID == self.info.bundleIdentifier })

            if let keychain = keychain, !keychain.chainEncryptionStatus {
                try? KeyCover.shared.lockChain(keychain)
            }
        }
    }
}

// MARK: - Tools
extension PlayApp {
    func hasPlayTools() -> Bool {
        do {
            return try PlayTools.installedInExec(atURL: url.appendingEscapedPathComponent(info.executableName))
        } catch {
            Log.shared.error(error)
            return true
        }
    }

    func changeDyldLibraryPath(set: Bool? = nil, path: String) async -> Bool {
        info.lsEnvironment["DYLD_LIBRARY_PATH"] = info.lsEnvironment["DYLD_LIBRARY_PATH"] ?? ""

        if let set = set {
            if set {
                info.lsEnvironment["DYLD_LIBRARY_PATH"]? += "\(path):"
            } else {
                info.lsEnvironment["DYLD_LIBRARY_PATH"] = info.lsEnvironment["DYLD_LIBRARY_PATH"]?
                    .replacingOccurrences(of: "\(path):", with: "")
            }

            do {
                try Shell.signApp(executable)
            } catch {
                Log.shared.error(error)
            }
        }

        guard let result = info.lsEnvironment["DYLD_LIBRARY_PATH"] else {
            return false
        }
        return result.contains(path)
    }
}

// MARK: - FS / Codesign
extension PlayApp {
    func hasAlias() -> Bool {
        FileManager.default.fileExists(atPath: aliasURL.path)
    }

    func isInfoPlistSigned() throws -> Bool {
        try Shell.run("/usr/bin/codesign", "-dv", executable.path).contains("Info.plist entries")
    }

    func isBundleSignatureValid() -> Bool {
        let bundle = executable.deletingLastPathComponent()
        do {
            _ = try Shell.run(print: false, "/usr/bin/codesign",
                              "--verify", "--deep", "--strict", bundle.path)
            return true
        } catch {
            return false
        }
    }

    func showInFinder() {
        URL(fileURLWithPath: url.path).showInFinderAndSelectLastComponent()
    }

    func openAppCache() {
        container.containerUrl.showInFinderAndSelectLastComponent()
    }

    func clearAllCache() async {
        Uninstaller.clearExternalCache(info.bundleIdentifier)
    }

    func clearPlayChain() {
        FileManager.default.delete(at: playChainURL)
        FileManager.default.delete(at: playChainURL.appendingPathExtension("keyCover"))
        FileManager.default.delete(at: playChainURL.appendingPathExtension("db"))
    }

    func deleteApp() {
        FileManager.default.delete(at: URL(fileURLWithPath: url.path))
        AppsVM.shared.fetchApps()
    }

    func sign() throws {
        let tmpDir = FileManager.default.temporaryDirectory
        let tmpEnts = tmpDir
            .appendingEscapedPathComponent(ProcessInfo().globallyUniqueString)
            .appendingPathExtension("plist")
        do {
            let conf = try Entitlements.composeEntitlements(self)
            try conf.store(tmpEnts)
            try Shell.signAppWith(executable, entitlements: tmpEnts)
            try FileManager.default.removeItem(at: tmpEnts)
        } catch {
            try? FileManager.default.removeItem(at: tmpEnts)
            throw error
        }
    }
}

// MARK: - Policies
extension PlayApp {
    var prohibitedToPlay: Bool {
        PlayApp.PROHIBITED_APPS.contains(info.bundleIdentifier)
    }

    var maliciousProhibited: Bool {
        PlayApp.MALICIOUS_APPS.contains(info.bundleIdentifier)
    }

    static let PROHIBITED_APPS = [
        "com.activision.callofduty.shooter",
        "com.ea.ios.apexlegendsmobilefps",
        "com.tencent.tmgp.cod",
        "com.tencent.ig",
        "com.pubg.newstate",
        "com.pubg.imobile",
        "com.tencent.tmgp.pubgmhd",
        "com.dts.freefireth",
        "com.dts.freefiremax",
        "vn.vng.codmvn",
        "com.ngame.allstar.eu",
        "com.axlebolt.standoff2",
        "com.tencent.lolm"
    ]

    static let MALICIOUS_APPS = [
        "com.zhiliaoapp.musically"
    ]
}
