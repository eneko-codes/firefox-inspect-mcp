import Foundation
import Testing

@testable import FirefoxInspectCore

@Suite("Tools")
struct InspectToolsTests {

    private func call(
        _ name: String, _ arguments: [String: Value] = [:], on inspector: FakeInspector = FakeInspector()
    ) async -> (text: String, isError: Bool, content: [ToolOutput.Block]) {
        let result = await InspectTools(inspector: inspector).handle(
            .init(name: name, arguments: arguments))
        return (result.text, result.isError, result.content)
    }

    @Test("Every advertised tool is routed, and nothing else is")
    func catalogueMatchesRouting() async {
        let required: [String: [String: Value]] = [
            ToolCatalog.openURLName: ["url": "https://example.com/"],
            ToolCatalog.bodyName: ["request_id": "r1"],
        ]
        for tool in ToolCatalog.all() {
            let reply = await call(tool.name, required[tool.name] ?? [:])
            #expect(!reply.isError, "\(tool.name): \(reply.text)")
        }
        let unknown = await call("run_javascript")
        #expect(unknown.isError)
        #expect(unknown.text.contains("'run_javascript' is not a tool of this server"))
    }

    @Test("firefox_status reports where Firefox is expected, whether it is found and whether the browser runs")
    func status() async {
        let inspector = FakeInspector()
        let idle = await call(ToolCatalog.statusName, on: inspector)
        #expect(idle.text == "Firefox: found at /fake/firefox\nBrowser: not started (starts on the first firefox_open_url)")

        inspector.browserStatus = BrowserStatus(
            executablePath: "/fake/missing", executableExists: false, isRunning: true, version: "999.0")
        let running = await call(ToolCatalog.statusName, on: inspector)
        #expect(running.text == "Firefox: NOT FOUND at /fake/missing\nBrowser: running\nVersion: 999.0")
        #expect(inspector.openedURLs.isEmpty)
    }

    @Test("firefox_open_url returns the final URL and the title")
    func openedPage() async {
        let reply = await call(ToolCatalog.openURLName, ["url": "https://example.com/a"])
        #expect(!reply.isError)
        #expect(reply.text == "Loaded https://example.com/a\nTitle: Fixture page")
    }

    @Test("firefox_open_url refuses schemes that are not web pages, without touching the browser")
    func refusesUnsafeSchemes() async {
        let inspector = FakeInspector()
        for (url, scheme) in [("javascript:alert(1)", "javascript"), ("file:///etc/passwd", "file"), ("data:text/html,hi", "data")] {
            let reply = await call("firefox_open_url", ["url": .string(url)], on: inspector)
            #expect(reply.isError)
            #expect(reply.text.hasPrefix("This server only opens http and https URLs, and '\(url)' is '\(scheme)'."))
        }
        #expect(inspector.openedURLs.isEmpty)
    }

    @Test("A bare host becomes https")
    func bareHostIsHTTPS() async {
        let inspector = FakeInspector()
        let reply = await call("firefox_open_url", ["url": .string("example.com/path")], on: inspector)
        #expect(!reply.isError)
        #expect(inspector.openedURLs == ["https://example.com/path"])
    }

    @Test("firefox_get_page_elements defaults to the whole document")
    func elementsDefaultSelector() async {
        let inspector = FakeInspector()
        _ = await call("firefox_get_page_elements", on: inspector)
        #expect(inspector.selectors == ["html"])
    }

    @Test("firefox_list_console_messages filters by level and lists the oldest entries first")
    func consoleFilter() async {
        let inspector = FakeInspector()
        let moment = Date(timeIntervalSince1970: 0)
        inspector.console = (1...5).map {
            ConsoleEntry(level: $0 % 2 == 0 ? "error" : "info", source: "console", text: "m\($0)", timestamp: moment)
        }
        let reply = await call("firefox_list_console_messages", ["level": .string("error"), "limit": .int(1), "clear": .bool(true)], on: inspector)
        #expect(reply.text.contains("m2"))
        #expect(!reply.text.contains("m4"))
        #expect(reply.text.hasPrefix("Showing 1–1 of 2 console messages. The history was cleared, so the rest cannot be read again."))
        #expect(inspector.clearedConsole)
    }

    @Test("firefox_list_network_requests filters by URL and hides headers unless asked")
    func networkFilter() async {
        let inspector = FakeInspector()
        inspector.network = [
            NetworkEntry(id: "1", method: "GET", url: "https://example.com/app.js", status: 200,
                requestHeaders: [HTTPHeader(name: "Accept", value: "*/*")]),
            NetworkEntry(id: "2", method: "GET", url: "https://example.com/style.css", status: 404),
        ]
        let plain = await call("firefox_list_network_requests", ["url_contains": .string("app.js")], on: inspector)
        #expect(plain.text.contains("app.js"))
        #expect(!plain.text.contains("style.css"))
        #expect(!plain.text.contains("Accept"))

        let detailed = await call("firefox_list_network_requests", ["include_headers": .bool(true)], on: inspector)
        #expect(detailed.text.contains("Accept: */*"))
    }

    @Test("A failed request is reported as failed, not as pending")
    func failedRequest() async {
        let inspector = FakeInspector()
        inspector.network = [NetworkEntry(id: "1", method: "GET", url: "https://nothing.invalid/", failure: "NS_ERROR_UNKNOWN_HOST")]
        let reply = await call("firefox_list_network_requests", on: inspector)
        #expect(reply.text.contains("FAILED (NS_ERROR_UNKNOWN_HOST)"))
    }

    @Test("A screenshot comes back as an image, not as text")
    func screenshotIsImage() async {
        let inspector = FakeInspector()
        let reply = await call("firefox_screenshot_page", on: inspector)
        guard case .image(let data, let mimeType) = reply.content.first else {
            Issue.record("expected image content")
            return
        }
        #expect(data == inspector.screenshotData)
        #expect(mimeType == "image/png")
    }

    @Test("A storage area the page refused to let be read is named before the data, not shown as empty")
    func unreadableStorage() async {
        let inspector = FakeInspector()
        inspector.snapshot = StorageSnapshot(cookies: [], local: [:], session: [:], unreadable: ["localStorage"])
        let reply = await call(ToolCatalog.storageName, on: inspector)
        #expect(
            reply.text == "The page did not let localStorage be read, so its entries are not listed.\n\n"
                + "No cookies, localStorage or sessionStorage entries.")
    }

    @Test("A browser error reaches the caller as a tool error")
    func browserErrorSurfaces() async {
        let inspector = FakeInspector()
        inspector.failure = .firefoxNotFound(path: "/fake/firefox")
        let reply = await call("firefox_open_url", ["url": .string("https://example.com/")], on: inspector)
        #expect(reply.isError)
        #expect(reply.text.contains("/fake/firefox"))
    }
}
