import Cocoa
import CryptoKit
import SwiftUI

/// Installs a new release in place: downloads the release .zip from GitHub, checks it against the
/// release's SHA256SUMS.txt and its own code signature, swaps it in for the running copy and relaunches.
///
/// Because TV Ferry downloads the update itself (not a browser), macOS doesn't mark it as
/// "downloaded from the internet", so there is no "Apple could not verify" warning and nothing
/// lands in the Trash. Nothing about the Mac's security settings is changed.
enum SelfUpdater {
    struct Failure: LocalizedError {
        let message: String
        init(_ m: String) { message = m }
        var errorDescription: String? { message }
    }

    private static let bundleID = "io.github.techmalik.tvferry"

    static func sha256(of file: URL) throws -> String {
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The checksum SHA256SUMS.txt lists for `fileName`.
    static func expectedChecksum(in sums: String, for fileName: String) -> String? {
        for line in sums.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count >= 2 else { continue }
            let name = parts.last.map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "*")) }
            if name == fileName { return String(parts[0]).lowercased() }
        }
        return nil
    }

    private static func run(_ tool: String, _ args: [String]) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (-1, error.localizedDescription) }
        let out = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: out, as: UTF8.self))
    }

    private static func version(of app: URL) -> String? {
        (NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) as? [String: Any])?["CFBundleShortVersionString"] as? String
    }

    /// Where an update can't be installed in place, and what to tell the person instead.
    static func blockedReason(for target: URL) -> String? {
        if target.path.contains("/AppTranslocation/") {
            return "TV Ferry is running from a temporary location macOS made for it. Move TV Ferry into your Applications folder, open it from there, and check for updates again."
        }
        if !FileManager.default.isWritableFile(atPath: target.deletingLastPathComponent().path) {
            return "TV Ferry can't write to \(target.deletingLastPathComponent().path), so it can't replace itself there."
        }
        return nil
    }

    /// Checks the downloaded zip and swaps the app inside it in for `target`.
    /// Refuses anything whose checksum, bundle identifier, signature or version isn't right.
    @discardableResult
    static func installZip(_ zip: URL, expectedSHA256: String, replacing target: URL) throws -> String {
        guard try sha256(of: zip) == expectedSHA256.lowercased() else {
            throw Failure("The download doesn't match the release's checksum, so it wasn't installed.")
        }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("TVFerryUpdate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        let unzip = run("/usr/bin/ditto", ["-x", "-k", zip.path, work.path])
        guard unzip.status == 0 else { throw Failure("Couldn't unpack the update: \(unzip.output)") }
        let newApp = work.appendingPathComponent("TV Ferry.app")
        guard let info = NSDictionary(contentsOf: newApp.appendingPathComponent("Contents/Info.plist")) as? [String: Any],
              info["CFBundleIdentifier"] as? String == bundleID,
              let newVersion = info["CFBundleShortVersionString"] as? String else {
            throw Failure("The download isn't a TV Ferry app, so it wasn't installed.")
        }
        let current = version(of: target) ?? "0"
        guard Updates.isNewer(newVersion, than: current) else {
            throw Failure("The download (\(newVersion)) isn't newer than the installed TV Ferry (\(current)).")
        }
        let sig = run("/usr/bin/codesign", ["--verify", "--deep", "--strict", newApp.path])
        guard sig.status == 0 else { throw Failure("The update's code signature didn't check out, so it wasn't installed.") }

        // Swap: the old copy is removed only once the new one is in place.
        _ = try FileManager.default.replaceItemAt(target, withItemAt: newApp)
        return newVersion
    }

    /// Opens the app at `app` once this process has quit.
    static func relaunch(_ app: URL) {
        let pid = ProcessInfo.processInfo.processIdentifier
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "while /bin/kill -0 \(pid) 2>/dev/null; do /bin/sleep 0.2; done; /usr/bin/open \"$0\"", app.path]
        try? p.run()
    }

    // MARK: The in-app flow

    @MainActor
    static func installAndRelaunch(_ release: Updates.Release) {
        let target = Bundle.main.bundleURL
        if let reason = blockedReason(for: target) {
            Updates.alert("Can't update TV Ferry in place", reason + "\n\nYou can download the new version from the releases page instead.", page: release.page)
            return
        }
        guard let zipURL = release.zip, let sumsURL = release.sums else {
            Updates.alert("Can't update TV Ferry in place", "This release has no installable download.", page: release.page)
            return
        }
        if AppModel.shared.queue.isRunning {
            let a = NSAlert()
            a.messageText = "Files are still being sent to the TV."
            a.informativeText = "Updating restarts TV Ferry, which stops the current file part-way. You can update once the transfers finish."
            a.addButton(withTitle: "Update Later")
            a.addButton(withTitle: "Update Now")
            guard a.runModal() == .alertSecondButtonReturn else { return }
        }

        let progress = UpdateProgressWindow.show(version: release.version)
        Task { @MainActor in
            do {
                let (sumsData, sumsResponse) = try await URLSession.shared.data(from: sumsURL)
                guard (sumsResponse as? HTTPURLResponse)?.statusCode == 200,
                      let expected = expectedChecksum(in: String(decoding: sumsData, as: UTF8.self), for: zipURL.lastPathComponent) else {
                    throw Failure("Couldn't read the release's checksums.")
                }
                let (downloaded, response) = try await URLSession.shared.download(from: zipURL)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Failure("GitHub didn't send the update.") }
                defer { try? FileManager.default.removeItem(at: downloaded) }
                progress.status = "Installing…"
                let installed = try await Task.detached { try installZip(downloaded, expectedSHA256: expected, replacing: target) }.value
                progress.status = "Restarting TV Ferry \(installed)…"
                relaunch(target)
                try? await Task.sleep(nanoseconds: 600_000_000)
                NSApp.terminate(nil)
            } catch {
                progress.close()
                Updates.alert("Couldn't install the update", error.localizedDescription + "\n\nYou can download it from the releases page instead.", page: release.page)
            }
        }
    }
}

/// A small window that says what the updater is doing.
@MainActor
final class UpdateProgressWindow: ObservableObject {
    @Published var status: String
    private var window: NSWindow?

    private init(status: String) { self.status = status }

    static func show(version: String) -> UpdateProgressWindow {
        let model = UpdateProgressWindow(status: "Downloading TV Ferry \(version)…")
        let w = NSWindow(contentViewController: NSHostingController(rootView: UpdateProgressView(model: model)))
        w.title = "Updating TV Ferry"
        w.styleMask = [.titled]
        w.isReleasedWhenClosed = false
        w.center()
        model.window = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
        return model
    }

    func close() { window?.close() }
}

private struct UpdateProgressView: View {
    @ObservedObject var model: UpdateProgressWindow
    var body: some View {
        HStack(spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 48, height: 48).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 8) {
                Text(model.status).font(.system(size: 13, weight: .medium))
                ProgressView().progressViewStyle(.linear).tint(Palette.accent)
            }
        }
        .padding(20)
        .frame(width: 360)
    }
}
