import Foundation
import AppKit

/// Optional SyncWave sound output (an Audio Server plug-in shipped inside the app).
/// Installing it needs an administrator password, which macOS asks for in its own
/// dialog; SyncWave never sees it. System Audio also works without it (macOS 14.2+).
enum DriverInstaller {
    static let installed = URL(fileURLWithPath: "/Library/Audio/Plug-Ins/HAL/SyncWave.driver")
    static var bundled: URL? {
        let u = Bundle.main.resourceURL?.appendingPathComponent("SyncWave.driver")
        return u.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
    }

    enum Status { case notBundled, notInstalled, installed, updateAvailable }

    static var status: Status {
        guard let b = bundled else { return FileManager.default.fileExists(atPath: installed.path) ? .installed : .notBundled }
        guard FileManager.default.fileExists(atPath: installed.path) else { return .notInstalled }
        return version(b) > version(installed) ? .updateAvailable : .installed
    }

    private static func version(_ u: URL) -> Int {
        Int(Bundle(url: u)?.infoDictionary?["CFBundleVersion"] as? String ?? "0") ?? 0
    }

    /// Runs a fixed shell command as root after macOS's own password prompt.
    /// Returns nil on success, "Cancelled." if the user cancels, otherwise the error.
    private static func runAsAdmin(_ command: String) -> String? {
        let escaped = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let script = NSAppleScript(source: "do shell script \"\(escaped)\" with administrator privileges with prompt \"SyncWave wants to install or remove its sound output.\"")
        var err: NSDictionary?
        script?.executeAndReturnError(&err)
        guard let err else { return nil }
        if (err[NSAppleScript.errorNumber] as? Int) == -128 { return "Cancelled." }
        return err[NSAppleScript.errorMessage] as? String ?? "Unknown error."
    }

    private static func q(_ path: String) -> String { "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// Copies the bundled driver into place and restarts Core Audio (sound pauses ~2 s).
    static func install() -> String? {
        guard let b = bundled else { return "This copy of SyncWave doesn't include the sound output." }
        let dst = installed.path
        return runAsAdmin("rm -rf \(q(dst)) && /usr/bin/ditto \(q(b.path)) \(q(dst)) && /usr/sbin/chown -R root:wheel \(q(dst)) && (/usr/bin/xattr -dr com.apple.quarantine \(q(dst)) || true) && /usr/bin/killall coreaudiod; exit 0")
    }

    static func uninstall() -> String? {
        runAsAdmin("rm -rf \(q(installed.path)) && /usr/bin/killall coreaudiod; exit 0")
    }

    /// Menu actions with confirmation and result alerts.
    @MainActor static func confirmAndInstall() {
        let update = status == .updateAvailable
        let a = NSAlert()
        a.messageText = update ? "Update the SyncWave sound output?" : "Install the SyncWave sound output?"
        a.informativeText = "This adds “SyncWave” as a sound output in System Settings › Sound. Pick it there to send everything your Mac plays to SyncWave without needing the System Audio Recording permission.\n\nmacOS will ask for an administrator password. All sound on this Mac pauses for about two seconds while Core Audio restarts.\n\nThis is optional: System Audio works without it."
        a.addButton(withTitle: update ? "Update" : "Install")
        a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        report(install(), ok: "The SyncWave sound output is installed. Choose “SyncWave” in System Settings › Sound › Output to use it.")
    }

    @MainActor static func confirmAndUninstall() {
        let a = NSAlert()
        a.messageText = "Remove the SyncWave sound output?"
        a.informativeText = "macOS will ask for an administrator password. All sound pauses for about two seconds. SyncWave itself keeps working, including System Audio."
        a.addButton(withTitle: "Remove")
        a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        report(uninstall(), ok: "The SyncWave sound output was removed.")
    }

    @MainActor private static func report(_ error: String?, ok: String) {
        if error == "Cancelled." { return }
        let a = NSAlert()
        a.messageText = error == nil ? "Done" : "Couldn't complete that"
        a.informativeText = error ?? ok
        a.alertStyle = error == nil ? .informational : .warning
        a.runModal()
    }
}
