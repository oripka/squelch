import AppKit
import Security

/// Squelch has to be in the Applications folder: macOS runs an app opened from Downloads or a disk image from a
/// hidden read-only copy, refuses its camera extension there, and forgets the permissions given to it.
@MainActor
enum ApplicationsMover {
    static let target = URL(fileURLWithPath: "/Applications/Squelch.app")

    static var isInApplications: Bool {
        Bundle.main.bundleURL.resolvingSymlinksInPath().path.hasPrefix("/Applications/")
    }

    /// Asks once at every start outside Applications. `--move-to-applications` moves without asking (for tests).
    /// Returns true when Squelch is about to quit in favour of the copy in Applications.
    static func offer() -> Bool {
        guard !isInApplications, Bundle.main.bundlePath.hasSuffix(".app") else { return false }
        if !CommandLine.arguments.contains("--move-to-applications") {
            let alert = NSAlert()
            alert.messageText = "Move Squelch to the Applications folder?"
            alert.informativeText = "Squelch only works fully from there. Its camera cannot be set up from any other place."
            alert.addButton(withTitle: "Move and Reopen")
            alert.addButton(withTitle: "Not Now")
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertFirstButtonReturn else { return false }
        }
        do {
            quitOtherCopies()
            if !installedCopyIsCurrent { try install() }
        } catch {
            NSLog("Squelch: could not move to Applications: %@", error.localizedDescription)
            let alert = NSAlert()
            alert.messageText = "Squelch could not be moved"
            alert.informativeText = "\(error.localizedDescription)\n\nPlease quit Squelch, drag it into the Applications folder in Finder and open it there."
            alert.runModal()
            return false
        }
        reopen(target)
        return true
    }

    /// Quits and opens the app again, with the Setup window: macOS applies Input Monitoring only to a fresh start.
    static func restartForSetup() { reopen(Bundle.main.bundleURL, arguments: ["--setup"]) }

    private static func reopen(_ app: URL, arguments: [String] = []) {
        SquelchMicHost.shared.stop()
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.arguments = arguments
        NSWorkspace.shared.openApplication(at: app, configuration: configuration) { _, error in
            if let error { NSLog("Squelch: could not reopen: %@", error.localizedDescription) }
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    /// The copy in Applications is this build or a newer one, and intact: nothing to copy.
    private static var installedCopyIsCurrent: Bool {
        guard let theirs = Bundle(url: target)?.infoDictionary?["CFBundleVersion"] as? String,
              let ours = Bundle.main.infoDictionary?["CFBundleVersion"] as? String else { return false }
        return theirs.compare(ours, options: .numeric) != .orderedAscending && (try? checkSignature(target)) != nil
    }

    /// A Squelch already running from Applications would be replaced under its feet, or run twice.
    private static func quitOtherCopies() {
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "").filter { $0 != .current }
        others.forEach { $0.terminate() }
        let deadline = Date(timeIntervalSinceNow: 4)
        while others.contains(where: { !$0.isTerminated }), Date() < deadline { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1)) }
        others.filter { !$0.isTerminated }.forEach { $0.forceTerminate() }
    }

    private static func install() throws {
        let files = FileManager.default
        // Copy next to the target first, so a failed copy never leaves half an app behind.
        let fresh = target.deletingLastPathComponent().appendingPathComponent(".Squelch-\(UUID().uuidString).app")
        defer { try? files.removeItem(at: fresh) }
        try files.copyItem(at: Bundle.main.bundleURL, to: fresh)
        try checkSignature(fresh)
        // The user has already agreed to open this app. With the download mark, macOS would run the copy from
        // a hidden place again.
        removeDownloadMark(fresh)
        if files.fileExists(atPath: target.path) {
            _ = try files.replaceItemAt(target, withItemAt: fresh)
        } else {
            try files.moveItem(at: fresh, to: target)
        }
    }

    private static func checkSignature(_ url: URL) throws {
        var code: SecStaticCode?
        var status = SecStaticCodeCreateWithPath(url as CFURL, [], &code)
        if status == errSecSuccess, let code {
            status = SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode), nil)
        }
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: [NSLocalizedDescriptionKey: "The copy of Squelch is damaged (\(status))."])
        }
    }

    private static func removeDownloadMark(_ app: URL) {
        let mark = "com.apple.quarantine"
        removexattr(app.path, mark, XATTR_NOFOLLOW)
        guard let all = FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil) else { return }
        for case let file as URL in all { removexattr(file.path, mark, XATTR_NOFOLLOW) }
    }
}
