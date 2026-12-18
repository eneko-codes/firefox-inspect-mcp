import Foundation

final class FirefoxProcess: @unchecked Sendable {
    static let profilePreferences = """
        user_pref("datareporting.policy.dataSubmissionEnabled", false);
        user_pref("datareporting.healthreport.uploadEnabled", false);
        user_pref("toolkit.telemetry.enabled", false);
        user_pref("toolkit.telemetry.unified", false);
        user_pref("toolkit.telemetry.reportingpolicy.firstRun", false);
        user_pref("app.shield.optoutstudies.enabled", false);
        user_pref("app.normandy.enabled", false);
        user_pref("browser.crashReports.unsubmittedCheck.enabled", false);
        user_pref("breakpad.reportURL", "");
        user_pref("app.update.auto", false);
        user_pref("app.update.enabled", false);
        user_pref("browser.shell.checkDefaultBrowser", false);
        user_pref("browser.startup.page", 0);
        user_pref("browser.newtabpage.activity-stream.feeds.telemetry", false);
        user_pref("browser.newtabpage.activity-stream.telemetry", false);
        user_pref("network.captive-portal-service.enabled", false);
        user_pref("network.connectivity-service.enabled", false);
        user_pref("browser.safebrowsing.malware.enabled", false);
        user_pref("browser.safebrowsing.phishing.enabled", false);
        user_pref("extensions.update.enabled", false);
        user_pref("extensions.getAddons.cache.enabled", false);
        """

    static let startupTimeout = Duration.seconds(30)

    private let process = Process()
    private let profileDirectory: URL
    private let lock = NSLock()
    private var stopped = false

    static func launch(executable: String) async throws -> (
        process: FirefoxProcess, endpoint: URL
    ) {
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            throw InspectError.firefoxNotFound(path: executable)
        }
        let profile = FileManager.default.temporaryDirectory
            .appendingPathComponent("firefox-inspect-mcp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: profile, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try Data(profilePreferences.utf8).write(to: profile.appendingPathComponent("user.js"))

        let instance = FirefoxProcess(profileDirectory: profile)
        do {
            let endpoint = try await instance.start(executable: executable)
            return (instance, endpoint)
        } catch {
            instance.stop()
            throw error
        }
    }

    private init(profileDirectory: URL) {
        self.profileDirectory = profileDirectory
    }

    private func start(executable: String) async throws -> URL {
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = [
            "--headless", "--no-remote", "--profile", profileDirectory.path,
            "--remote-debugging-port", "0", "about:blank",
        ]
        process.standardOutput = FileHandle.nullDevice
        let errorPipe = Pipe()
        process.standardError = errorPipe

        let announcement = Announcement()
        errorPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            announcement.feed(String(decoding: data, as: UTF8.self))
        }

        try process.run()

        let deadline = ContinuousClock.now.advanced(by: Self.startupTimeout)
        while ContinuousClock.now < deadline {
            if let endpoint = announcement.endpoint { return endpoint }
            if !process.isRunning { throw InspectError.firefoxExited }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw InspectError.firefoxDidNotStart
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped else { return }
        stopped = true
        if process.isRunning {
            process.terminate()
            let end = Date().addingTimeInterval(3)
            while process.isRunning && Date() < end { usleep(50_000) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        do {
            try FileManager.default.removeItem(at: profileDirectory)
        } catch {
            Diagnostics.profileNotRemoved(error: error)
        }
    }

    final class Announcement: @unchecked Sendable {
        private let lock = NSLock()
        private var buffer = ""
        private var found: URL?

        var endpoint: URL? {
            lock.lock()
            defer { lock.unlock() }
            return found
        }

        func feed(_ text: String) {
            lock.lock()
            defer { lock.unlock() }
            guard found == nil else { return }
            buffer += text
            found = Self.endpoint(in: buffer)
        }

        static func endpoint(in text: String) -> URL? {
            guard let range = text.range(of: "WebDriver BiDi listening on ") else { return nil }
            let rest = text[range.upperBound...]
            let candidate = rest.prefix { !$0.isWhitespace }
            guard let url = URL(string: String(candidate)), url.scheme == "ws",
                url.host == "127.0.0.1" || url.host == "localhost", url.port != nil
            else { return nil }
            return url
        }
    }
}
