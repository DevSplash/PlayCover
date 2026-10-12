//
//  PlayTools.swift
//  PlayCover
//

import CryptoKit
import Foundation
import injection

// This has so many functionality in it that 250 lines is darn near impossible
// swiftlint:disable:next type_body_length
class PlayTools {
    private static let frameworksURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library")
        .appendingPathComponent("Frameworks")
    private static let playToolsFramework = frameworksURL
        .appendingPathComponent("PlayTools")
        .appendingPathExtension("framework")
    private static let playToolsPath = playToolsFramework
        .appendingPathComponent("PlayTools")
    private static let akInterfacePath = playToolsFramework
        .appendingPathComponent("PlugIns")
        .appendingPathComponent("AKInterface")
        .appendingPathExtension("bundle")
    private static let bundledPlayToolsFramework = Bundle.main.bundleURL
        .appendingPathComponent("Contents")
        .appendingPathComponent("Frameworks")
        .appendingPathComponent("PlayTools")
        .appendingPathExtension("framework")

    public static var playCoverContainer: URL {
        let playCoverPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library")
            .appendingPathComponent("Containers")
            .appendingPathComponent("io.playcover.PlayCover")
        if !FileManager.default.fileExists(atPath: playCoverPath.path) {
            do {
                try FileManager.default.createDirectory(at: playCoverPath,
                                                        withIntermediateDirectories: true,
                                                        attributes: [:])
            } catch {
                Log.shared.error(error)
            }
        }

        return playCoverPath
    }

    static func installOnSystem() {
        Task(priority: .background) {
            do {
                Log.shared.log("Installing PlayTools")

                // Check if Frameworks folder exists, if not, create it
                if !FileManager.default.fileExists(atPath: frameworksURL.path) {
                    try FileManager.default.createDirectory(
                        atPath: frameworksURL.path,
                        withIntermediateDirectories: true,
                        attributes: [:])
                }

                // Check if a version of PlayTools is already installed, if so remove it
                FileManager.default.delete(at: URL(fileURLWithPath: playToolsFramework.path))

                // Install version of PlayTools bundled with PlayCover
                Log.shared.log("Copying PlayTools to Frameworks")
                if FileManager.default.fileExists(atPath: playToolsFramework.path) {
                    try FileManager.default.removeItem(at: playToolsFramework)
                }
                try FileManager.default.copyItem(at: bundledPlayToolsFramework, to: playToolsFramework)
            } catch {
                Log.shared.error(error)
            }
        }
    }

    static func installInIPA(_ exec: URL) async throws {
        var binary = try Data(contentsOf: exec)
        try Macho.stripBinary(&binary)

        Inject.injectMachO(machoPath: exec.path,
                           cmdType: .loadDylib,
                           backup: false,
                           injectPath: playToolsPath.path,
                           finishHandle: { result in
            if result {
                do {
                    let payload = exec.deletingLastPathComponent()
                    _ = try installPluginInIPA(payload)

                    let info = AppInfo(contentsOf: payload.appendingPathComponent("Info")
                                                          .appendingPathExtension("plist"))
                    try syncUserDylibs(bundleIdentifier: info.bundleIdentifier, into: exec)

                    try Shell.signApp(exec)
                } catch {
                    Log.shared.error(error)
                }
            }
        })
    }

    static func installPluginInIPA(_ payload: URL) throws -> Bool {
        var changed = false
        let allFiles = try FileManager.default.contentsOfDirectory(
            at: bundledPlayToolsFramework, includingPropertiesForKeys: [])
        for localizationDirectory in allFiles where localizationDirectory.pathExtension == "lproj" {
            if try copyAsset(target: payload,
                             directoryName: localizationDirectory.lastPathComponent,
                             component: "Playtools", pathExtension: "strings") {
                changed = true
            }
        }

        let bundledPlayToolsResources = bundledPlayToolsFramework
            .appendingPathComponent("Versions")
            .appendingPathComponent("A")
            .appendingPathComponent("Resources")
        if FileManager.default.fileExists(atPath: bundledPlayToolsResources.path) {
            let allFiles = try FileManager.default.contentsOfDirectory(
                at: bundledPlayToolsResources, includingPropertiesForKeys: [])
            for localizationDirectory in allFiles where localizationDirectory.pathExtension == "lproj" {
                if try copyAsset(source: bundledPlayToolsResources,
                                 target: payload,
                                 directoryName: localizationDirectory.lastPathComponent,
                                 component: "Playtools", pathExtension: "strings") {
                    changed = true
                }
            }
        }

        if try installComponentBundles(into: payload) {
            changed = true
        }
        return changed
    }

    static func installComponentBundles(into payload: URL) throws -> Bool {
        let pluginsSource = bundledPlayToolsFramework.appendingPathComponent("PlugIns")
        let pluginsTarget = payload.appendingPathComponent("PlugIns")
        try FileManager.default.createDirectory(at: pluginsTarget, withIntermediateDirectories: true)

        let bundleNames = try FileManager.default.contentsOfDirectory(atPath: pluginsSource.path)
        let bundles = bundleNames
            .map { pluginsSource.appendingPathComponent($0) }
            .filter { $0.pathExtension == "bundle" }

        var changed = false
        for bundleSource in bundles {
            let bundleTarget = pluginsTarget.appendingPathComponent(bundleSource.lastPathComponent)
            let bundleName = bundleSource.lastPathComponent
            let sourceFingerprint = try installImageFingerprint(of: bundleSource)
            let installed = FileManager.default.fileExists(atPath: bundleTarget.path)
            let installedFingerprint = installed ? try installImageFingerprint(of: bundleTarget) : nil
            let record = recordedInstallRecord(payload: payload, bundleName: bundleName)
            // Version is the signature-stable image of this bundle, not the path's cache entry.
            // A valid signature is a separate check. Either failure reinstalls from the source.
            let versionMatches = installedFingerprint != nil
                && installedFingerprint == sourceFingerprint
                && record?.source == sourceFingerprint
                && record?.installed == installedFingerprint
            if versionMatches && codeSignatureValid(bundleTarget) {
                continue
            }
            if installed {
                try FileManager.default.removeItem(at: bundleTarget)
            }
            try FileManager.default.copyItem(at: bundleSource, to: bundleTarget)
            // FinderInfo or resource-fork xattrs copied from a build artifact make codesign fail.
            _ = try Shell.run("/usr/bin/xattr", "-cr", bundleTarget.path)
            try bundleTarget.fixExecutable()
            try Shell.signMacho(bundleTarget)
            let refreshed = try installImageFingerprint(of: bundleTarget)
            try rememberInstallRecord(source: sourceFingerprint,
                                     installed: refreshed,
                                     payload: payload,
                                     bundleName: bundleName)
            changed = true
        }
        return changed
    }

    static func copyAsset(source: URL = bundledPlayToolsFramework, target: URL, directoryName: String,
                          component: String, pathExtension: String) throws -> Bool {
        let directory = target.appendingPathComponent(directoryName)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let destination = directory
                    .appendingPathComponent(component)
                    .appendingPathExtension(pathExtension)

        let sourceFile = source
                    .appendingPathComponent(directoryName)
                    .appendingPathComponent(component)
                    .appendingPathExtension(pathExtension)
        if FileManager.default.fileExists(atPath: destination.path),
           fileContentsMatch(sourceFile, destination) {
            return false
        }
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.copyItem(at: sourceFile, to: destination)
        return true
    }

    private static func fileContentsMatch(_ lhs: URL, _ rhs: URL) -> Bool {
        guard let left = try? Data(contentsOf: lhs),
              let right = try? Data(contentsOf: rhs) else {
            return false
        }
        return left == right
    }

    private static func installImageFingerprint(of root: URL) throws -> String {
        let manager = FileManager.default
        let paths = try manager.subpathsOfDirectory(atPath: root.path).sorted()
        var hasher = SHA256()
        for relative in paths {
            let item = root.appendingPathComponent(relative)
            var isDirectory: ObjCBool = false
            guard manager.fileExists(atPath: item.path, isDirectory: &isDirectory),
                  !isDirectory.boolValue else {
                continue
            }
            if relative.split(separator: "/").contains("_CodeSignature") {
                continue
            }
            hasher.update(data: Data(relative.utf8))
            hasher.update(data: Data([0]))
            let bytes = try Data(contentsOf: item)
            hasher.update(data: Macho.signatureStableImage(bytes))
            hasher.update(data: Data([0]))
        }
        return hasher.finalize().map { String(format: "%02hhx", $0) }.joined()
    }

    private static func pluginStampURL(payload: URL, bundleName: String) -> URL {
        let identity = SHA256.hash(data: Data(payload.standardizedFileURL.path.utf8))
            .map { String(format: "%02hhx", $0) }
            .joined()
        return playCoverContainer
            .appendingPathComponent("PluginStamps")
            .appendingPathComponent(identity)
            .appendingPathComponent(bundleName)
            .appendingPathExtension("fingerprint")
    }

    private struct InstallRecord {
        var source: String
        var installed: String
    }

    private static func recordedInstallRecord(payload: URL, bundleName: String) -> InstallRecord? {
        guard let text = try? String(contentsOf: pluginStampURL(payload: payload, bundleName: bundleName),
                                     encoding: .utf8) else {
            return nil
        }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        guard lines.count >= 2 else { return nil }
        return InstallRecord(source: lines[0], installed: lines[1])
    }

    private static func rememberInstallRecord(source: String,
                                             installed: String,
                                             payload: URL,
                                             bundleName: String) throws {
        let stamp = pluginStampURL(payload: payload, bundleName: bundleName)
        try FileManager.default.createDirectory(at: stamp.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data("\(source)\n\(installed)\n".utf8).write(to: stamp, options: .atomic)
    }

    private static func codeSignatureValid(_ url: URL) -> Bool {
        do {
            _ = try Shell.run(print: false, "/usr/bin/codesign", "--verify", "--strict", url.path)
            return true
        } catch {
            return false
        }
    }

    static func injectInIPA(_ exec: URL, payload: URL) throws {
        var binary = try Data(contentsOf: exec)
        try Macho.stripBinary(&binary)

        Inject.injectMachO(machoPath: exec.path,
                           cmdType: .loadDylib,
                           backup: false,
                           injectPath: "@executable_path/Frameworks/PlayTools.dylib",
                           finishHandle: { result in
            if result {
                Task(priority: .background) {
                    do {
                        if !FileManager.default.fileExists(atPath: payload.appendingPathComponent("Frameworks").path) {
                            try FileManager.default.createDirectory(
                                at: payload.appendingPathComponent("Frameworks"),
                                withIntermediateDirectories: true)
                        }

                        let libraryTarget = payload.appendingPathComponent("Frameworks")
                            .appendingPathComponent("PlayTools")
                            .appendingPathExtension("dylib")

                        let tools = bundledPlayToolsFramework
                            .appendingPathComponent("PlayTools")

                        if FileManager.default.fileExists(atPath: libraryTarget.path) {
                            try FileManager.default.removeItem(at: libraryTarget)
                        }
                        try FileManager.default.copyItem(at: tools, to: libraryTarget)

                        try libraryTarget.fixExecutable()
                        _ = try installPluginInIPA(payload)
                    } catch {
                        Log.shared.error(error)
                    }
                }
            }
        })
    }

    static func removeFromApp(_ exec: URL) async {
        Inject.removeMachO(machoPath: exec.path,
                           cmdType: .loadDylib,
                           backup: false,
                           injectPath: playToolsPath.path,
                           finishHandle: { result in
            if result {
                do {
                    let pluginsUrl = exec.deletingLastPathComponent()
                        .appendingPathComponent("PlugIns")
                    for name in playToolsPluginBundleNames() {
                        let pluginUrl = pluginsUrl.appendingPathComponent(name)
                        if FileManager.default.fileExists(atPath: pluginUrl.path) {
                            try FileManager.default.removeItem(at: pluginUrl)
                        }
                    }
                    if let leftover = try? FileManager.default.contentsOfDirectory(atPath: pluginsUrl.path),
                       leftover.isEmpty {
                        try FileManager.default.removeItem(at: pluginsUrl)
                    }
                    try Shell.signApp(exec)
                } catch {
                    Log.shared.error(error)
                }
            }
        })
    }

    static func installedInExec(atURL url: URL) throws -> Bool {
        var binary = try Data(contentsOf: url)
        try Macho.stripBinary(&binary)
        var result = false
        try _ = Macho.iterateLoadCommands(binary: binary) { offset, shouldSwap in
            let loadCommand = try binary.extract(load_command.self, offset: offset,
                                                 swap: shouldSwap ? swap_load_command:nil)
            if loadCommand.cmd == UInt32(LC_LOAD_DYLIB) {
                let dylibCommand = try binary.extract(dylib_command.self, offset: offset,
                                                      swap: shouldSwap ? swap_dylib_command:nil)

                let dylibName = try String(data: binary,
                                       offset: offset,
                                       commandSize: Int(dylibCommand.cmdsize),
                                       loadCommandString: dylibCommand.dylib.name)
                if dylibName == playToolsPath.esc {
                    result = true
                    return true
                }
            }
            return false
        }
        return result
    }

    static func isInstalled() throws -> Bool {
        try FileManager.default.fileExists(atPath: playToolsPath.path)
            && FileManager.default.fileExists(atPath: akInterfacePath.path)
            && Macho.isMachoValidArch(playToolsPath)
    }

    // User plugins loading
    private static func userPluginsStore(bundleIdentifier: String) -> URL {
        playCoverContainer
            .appendingPathComponent("PlayTools")
            .appendingPathComponent("UserPlugins")
            .appendingPathComponent(bundleIdentifier)
    }

    static func userDylibs(bundleIdentifier: String) -> [URL] {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: userPluginsStore(bundleIdentifier: bundleIdentifier), includingPropertiesForKeys: nil) else {
            return []
        }
        return files.filter { $0.pathExtension == "dylib" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    static func addUserDylib(at sourceURL: URL, bundleIdentifier: String, appExecutable: URL) throws {
        let store = userPluginsStore(bundleIdentifier: bundleIdentifier)
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)

        let canonical = store.appendingPathComponent(sourceURL.lastPathComponent)
        let incoming = canonical.appendingPathExtension("incoming")
        if FileManager.default.fileExists(atPath: incoming.path) {
            try FileManager.default.removeItem(at: incoming)
        }
        try FileManager.default.copyItem(at: sourceURL, to: incoming)

        do {
            // Validate and convert before replacing a plugin that is already installed.
            if try !Macho.isMachoValidArch(incoming) {
                try Macho.convertMacho(incoming)
            }
        } catch {
            try? FileManager.default.removeItem(at: incoming)
            throw PlayCoverError.invalidUserDylib
        }

        // Downloaded files carry a quarantine flag that blocks dlopen(); best-effort clear it.
        _ = try? Shell.run(print: false, "/usr/bin/xattr", "-d", "com.apple.quarantine", incoming.path)

        let backup = canonical.appendingPathExtension("previous")
        if FileManager.default.fileExists(atPath: backup.path) {
            try FileManager.default.removeItem(at: backup)
        }
        if FileManager.default.fileExists(atPath: canonical.path) {
            try FileManager.default.moveItem(at: canonical, to: backup)
        }
        do {
            try FileManager.default.moveItem(at: incoming, to: canonical)
        } catch {
            if FileManager.default.fileExists(atPath: backup.path) &&
                !FileManager.default.fileExists(atPath: canonical.path) {
                try? FileManager.default.moveItem(at: backup, to: canonical)
            }
            throw error
        }
        if FileManager.default.fileExists(atPath: backup.path) {
            try? FileManager.default.removeItem(at: backup)
        }

        try syncUserDylibs(bundleIdentifier: bundleIdentifier, into: appExecutable)
    }

    static func removeUserDylib(named name: String, bundleIdentifier: String, appExecutable: URL) throws {
        let canonical = userPluginsStore(bundleIdentifier: bundleIdentifier).appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: canonical.path) {
            try FileManager.default.removeItem(at: canonical)
        }
        try syncUserDylibs(bundleIdentifier: bundleIdentifier, into: appExecutable)
    }

    // Resync
    private static func playToolsPluginBundleNames() -> [String] {
        var names = Set<String>(["AKInterface.bundle"])
        let pluginsSource = bundledPlayToolsFramework.appendingPathComponent("PlugIns")
        if let entries = try? FileManager.default.contentsOfDirectory(atPath: pluginsSource.path) {
            for entry in entries where (entry as NSString).pathExtension == "bundle" {
                names.insert(entry)
            }
        }
        return names.sorted()
    }

    static func syncUserDylibs(bundleIdentifier: String, into appExecutable: URL) throws {
        let targetDirectory = appExecutable.deletingLastPathComponent()
            .appendingPathComponent("Frameworks")
            .appendingPathComponent("UserPlugins")

        var changedBundle = false
        do {
            if FileManager.default.fileExists(atPath: targetDirectory.path) {
                try FileManager.default.removeItem(at: targetDirectory)
                changedBundle = true
            }

            let dylibs = userDylibs(bundleIdentifier: bundleIdentifier)
            if !dylibs.isEmpty {
                try FileManager.default.createDirectory(at: targetDirectory, withIntermediateDirectories: true)
                changedBundle = true
                for source in dylibs {
                    let target = targetDirectory.appendingPathComponent(source.lastPathComponent)
                    try FileManager.default.copyItem(at: source, to: target)
                    try target.fixExecutable()
                    try Shell.signMacho(target)
                }
            }
        } catch {
            if changedBundle {
                try? Shell.signApp(appExecutable)
            }
            throw error
        }
        if changedBundle {
            // codesign -dv still reports Info.plist entries after nested code changes,
            // so launch will not repair this seal on its own.
            try Shell.signApp(appExecutable)
        }
    }

	static func fetchEntitlements(_ exec: URL) throws -> String {
        do {
            return try Shell.run("/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", exec.path)
        } catch {
            if error.localizedDescription.contains("Document is empty") {
                // Empty entitlements
                return ""
            } else if error.localizedDescription.contains("code object is not signed at all") {
                // IPA not signed
                return ""
            } else {
                throw error
            }
        }
	}
}
