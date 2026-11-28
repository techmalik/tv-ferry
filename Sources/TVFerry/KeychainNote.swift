import Cocoa
import Security

/// macOS asks "TV Ferry wants to use your confidential information stored in … in your keychain.
/// To allow this, enter the 'login' keychain password." the first time a newly updated copy reads a saved
/// password (builds aren't signed with a fixed Developer ID, so macOS treats each version as a new app).
/// Most people don't know the "login keychain password" is their Mac's login password, so this explains it
/// once per version, just before the prompt appears.
///
/// Call `KeychainNote.showIfNeeded(service:account:)` from `Main.main()` before anything reads the Keychain.
enum KeychainNote {
    private static let key = "keychainNoteShownFor"

    static func showIfNeeded(service: String, account: String) {
        let version = "\(AppInfo.version) (\(AppInfo.build))"
        let d = UserDefaults.standard
        guard d.string(forKey: key) != version else { return }
        defer { d.set(version, forKey: key) }

        // Only matters if a password is saved; first launches have nothing to ask about.
        // (Asking for the item's attributes, not its data, doesn't trigger the prompt.)
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: account,
                                kSecReturnAttributes as String: true]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess else { return }
        // A saved password + a version that hasn't run before = macOS is about to ask (the item was saved by
        // an earlier version, because this note runs on every launch before anything is saved).

        _ = NSApplication.shared
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "macOS will ask for your Mac password"
        a.informativeText = "\(AppInfo.name) was updated, so macOS checks it's allowed to read the password it saved.\n\nWhen asked for your \"login\" keychain password, type the password you use to log in to this Mac, then choose Always Allow. It won't ask again until the next update."
        a.addButton(withTitle: "Continue")
        a.runModal()
    }
}
