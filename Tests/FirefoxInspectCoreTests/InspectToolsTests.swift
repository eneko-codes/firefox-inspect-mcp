import Foundation
import Testing

@testable import FirefoxInspectCore

@Suite("Tools")
struct InspectToolsTests {

    static let resolverAnswers: [String: [[UInt8]]] = [
        "example.com": [[93, 184, 216, 34]],
        "rebind.example.com": [[93, 184, 216, 34], [127, 0, 0, 1]],
        "mapped.example.com": [[0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 255, 255, 10, 0, 0, 5]],
    ]

    static let addressGuard = AddressGuard(resolve: { resolverAnswers[$0] ?? [] })

    private func call(
        _ name: String, _ arguments: [String: Value] = [:], on inspector: FakeInspector = FakeInspector()
    ) async -> ToolOutput {
        await InspectTools(inspector: inspector, addressGuard: Self.addressGuard).handle(
            .init(name: name, arguments: arguments))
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

    @Test("firefox_status reports where Firefox is expected, whether it is found and whether the browser runs, and names no object")
    func status() async {
        let inspector = FakeInspector()
        let idle = await call(ToolCatalog.statusName, on: inspector)
        #expect(idle.text == "Firefox: found at /fake/firefox\nBrowser: not started (starts on the first firefox_open_url)")
        #expect(idle.objects.isEmpty)

        inspector.browserStatus = BrowserStatus(
            executablePath: "/fake/missing", executableExists: false, isRunning: true, version: "999.0")
        let running = await call(ToolCatalog.statusName, on: inspector)
        #expect(running.text == "Firefox: NOT FOUND at /fake/missing\nBrowser: running\nVersion: 999.0")
        #expect(inspector.openedURLs.isEmpty)
    }

    @Test("firefox_open_url returns the final URL and the title, and names the page by its title and host")
    func openedPage() async {
        let reply = await call(ToolCatalog.openURLName, ["url": "https://example.com/a"])
        #expect(!reply.isError)
        #expect(reply.text == "\(ToolCatalog.untrustedContentNotice)\n\nLoaded https://example.com/a\nTitle: Fixture page")
        #expect(reply.objects == [TouchedObject(name: "Fixture page", identifier: "example.com")])
    }

    @Test("Every tool that reads the loaded page names it by title and host, never by its address")
    func readersNameThePage() async {
        let inspector = FakeInspector()
        inspector.loaded = PageInfo(url: "https://user:secret@example.com/private/path?token=abc", title: "Invoices")
        inspector.network = [NetworkEntry(id: "r1", method: "GET", url: "https://example.com/app.js", status: 200)]
        let required: [String: [String: Value]] = [ToolCatalog.bodyName: ["request_id": "r1"]]
        for tool in ToolCatalog.all() where tool.name != ToolCatalog.statusName && tool.name != ToolCatalog.openURLName {
            let reply = await call(tool.name, required[tool.name] ?? [:], on: inspector)
            let expected =
                tool.name == ToolCatalog.bodyName
                ? TouchedObject(name: "GET response from example.com", identifier: "r1")
                : TouchedObject(name: "Invoices", identifier: "example.com")
            #expect(reply.objects == [expected], "\(tool.name)")
            #expect(reply.text.contains("Invoices (example.com)"), "\(tool.name): \(reply.text)")
        }
    }

    @Test("A tool that reads the page fails with no object when no page is loaded")
    func noPageLoaded() async {
        let inspector = FakeInspector()
        inspector.loaded = nil
        inspector.failure = .noPageLoaded
        let reply = await call(ToolCatalog.elementsName, on: inspector)
        #expect(reply.isError)
        #expect(reply.failure == "InspectError.noPageLoaded")
        #expect(reply.objects.isEmpty)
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

    static let privateAddresses = [
        "http://localhost/", "http://localhost./", "http://app.localhost/", "http://127.0.0.1/", "http://127.1/",
        "http://2130706433/", "http://0x7f000001/", "http://0177.0.0.1/", "http://0x7f.1/", "http://[::1]/",
        "http://[::ffff:127.0.0.1]/", "http://[::ffff:7f00:1]/", "http://[0:0:0:0:0:0:0:1]/", "http://10.1.2.3/",
        "http://172.16.0.1/", "http://192.168.1.1/", "http://169.254.169.254/latest/meta-data/",
        "http://100.100.100.200/", "http://0.0.0.0/", "http://[fd00:ec2::254]/", "http://[fe80::1]/",
        "http://printer.local/", "http://metadata.google.internal/", "http://router/", "http://intranet/",
        "http://example.com@127.0.0.1/", "http:127.0.0.1", "http:\\\\127.0.0.1/",
        "http://%31%32%37.0.0.1/", "http://１２７.０.０.１/", "http://127。0。0。1/", "http://[::ffff:a00:1]/",
        "http://[64:ff9b::7f00:1]/", "http://[2002:7f00:1::]/", "http://rebind.example.com/",
        "http://mapped.example.com/", "http://unknown.example.com/", "http://127.0.0.1:8080/x", "http://0/",
        "http://\t127.0.0.1/",
    ]

    @Test("Addresses of this Mac and of private networks are refused in every spelling, before the browser is touched", arguments: privateAddresses)
    func refusesPrivateAddresses(address: String) async {
        let inspector = FakeInspector()
        let reply = await call(ToolCatalog.openURLName, ["url": .string(address)], on: inspector)
        #expect(reply.isError, "\(address) was opened")
        #expect(reply.text.hasPrefix("Not opened:"), "\(address): \(reply.text)")
        #expect(reply.text.contains("\(ToolCatalog.localPageArgument)=true"))
        #expect(inspector.openedURLs.isEmpty)
        #expect(reply.failure == "InspectError.addressRefused")
    }

    @Test("Public addresses in unusual spellings are still opened", arguments: [
        "https://example.com/", "https://EXAMPLE.com./", "http://93.184.216.34/", "http://[2606:4700::1111]/",
        "http://8.8.8.8/", "http://172.32.0.1/", "http://100.63.0.1/", "http://example.com\\@127.0.0.1/",
    ])
    func opensPublicAddresses(address: String) async {
        let inspector = FakeInspector()
        let reply = await call(ToolCatalog.openURLName, ["url": .string(address)], on: inspector)
        #expect(!reply.isError, "\(address): \(reply.text)")
    }

    @Test("A refusal names the host by itself, never the path, the query or the credentials")
    func refusalNamesOnlyTheHost() async {
        let reply = await call(
            ToolCatalog.openURLName, ["url": "http://user:secret@192.168.1.5/admin?token=abc"])
        #expect(reply.objects == [TouchedObject(name: "192.168.1.5", identifier: "192.168.1.5")])
        #expect(!reply.text.contains("secret"))
        #expect(!reply.text.contains("token"))
    }

    @Test("person_asked_for_local_page opens a local page and tells the inspector so; false or absent does not")
    func localPageOnRequest() async {
        let inspector = FakeInspector()
        let allowed = await call(
            ToolCatalog.openURLName, ["url": "http://localhost:3000/", ToolCatalog.localPageArgument: true], on: inspector)
        #expect(!allowed.isError)
        #expect(inspector.openedAllowingLocal == [true])
        let refused = await call(
            ToolCatalog.openURLName, ["url": "http://localhost:3000/", ToolCatalog.localPageArgument: false], on: inspector)
        #expect(refused.isError)
        #expect(inspector.openedAllowingLocal == [true])
        let ordinary = await call(ToolCatalog.openURLName, ["url": "https://example.com/"], on: inspector)
        #expect(!ordinary.isError)
        #expect(inspector.openedAllowingLocal == [true, false])
    }

    @Test("Loading a page says that everything read from it is untrusted data")
    func openedPageIsMarkedUntrusted() async {
        let reply = await call(ToolCatalog.openURLName, ["url": "https://example.com/a"])
        #expect(reply.text.hasPrefix(ToolCatalog.untrustedContentNotice))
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
        let reply = await call("firefox_list_console_messages", ["level": .string("error"), "limit": .int(1)], on: inspector)
        #expect(reply.text.contains("m2"))
        #expect(!reply.text.contains("m4"))
        #expect(reply.text.hasPrefix("Only messages of level error.\nShowing 1–1 of 2 console messages. Pass offset=1 for the next page."))
    }

    @Test("firefox_list_console_messages no longer takes clear")
    func consoleTakesNoClear() async {
        let reply = await call("firefox_list_console_messages", ["clear": true])
        #expect(reply.isError)
        #expect(reply.text.contains("it is not an argument of this tool"))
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

    @Test("A screenshot comes back as an image after a line that names the page")
    func screenshotIsImage() async {
        let inspector = FakeInspector()
        let reply = await call("firefox_screenshot_page", on: inspector)
        #expect(reply.content.count == 2)
        guard case .text(let line) = reply.content[0], case .image(let data, let mimeType) = reply.content[1] else {
            Issue.record("expected a line and an image")
            return
        }
        #expect(line == "Screenshot of Fixture page (example.com).")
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
                + "No cookies, localStorage or sessionStorage entries for Fixture page (example.com).")
    }

    @Test("A browser error reaches the caller as a tool error with its kind")
    func browserErrorSurfaces() async {
        let inspector = FakeInspector()
        inspector.failure = .firefoxNotFound(path: "/fake/firefox")
        let reply = await call("firefox_open_url", ["url": .string("https://example.com/")], on: inspector)
        #expect(reply.isError)
        #expect(reply.text.contains("/fake/firefox"))
        #expect(reply.failure == "InspectError.firefoxNotFound")
    }

    @Test("The tools declare their effect, and the history they discard is declared as destructive")
    func declarations() {
        let tools = Dictionary(uniqueKeysWithValues: ToolCatalog.all().map { ($0.name, $0) })
        for (name, tool) in tools where name != ToolCatalog.openURLName {
            #expect(tool.effect == .read, "\(name)")
            #expect(tool.annotations.readOnlyHint == true, "\(name)")
        }
        let open = tools[ToolCatalog.openURLName]
        #expect(open?.effect == .update)
        #expect(open?.annotations.destructiveHint == true)
        #expect(open?.annotations.openWorldHint == true)
        #expect(open?.unconfirmedBecause != nil)
    }
}

@Suite("One entry whole")
struct EntryWholeTests {
    private func call(_ name: String, _ arguments: [String: Value], on inspector: FakeInspector) async -> ToolOutput {
        await InspectTools(inspector: inspector, addressGuard: InspectToolsTests.addressGuard).handle(
            .init(name: name, arguments: arguments))
    }

    private static let long = String(repeating: "w", count: 25_000)

    private func inspector() -> FakeInspector {
        let inspector = FakeInspector()
        inspector.console = [
            ConsoleEntry(level: "info", source: "console", text: "short", timestamp: Date(timeIntervalSince1970: 0)),
            ConsoleEntry(level: "error", source: "javascript", text: Self.long, timestamp: Date(timeIntervalSince1970: 0)),
        ]
        inspector.network = [
            NetworkEntry(id: "r1", method: "GET", url: "https://example.com/" + Self.long, status: 200,
                requestHeaders: (0..<60).map { HTTPHeader(name: "h\($0)", value: "v") })
        ]
        inspector.snapshot = StorageSnapshot(cookies: [], local: ["k": Self.long], session: [:])
        return inspector
    }

    @Test("A clipped row is read whole with index, in windows that chain")
    func wholeEntries() async {
        let cases: [(String, Int)] = [
            (ToolCatalog.consoleName, 2), (ToolCatalog.networkName, 1), (ToolCatalog.storageName, 1),
        ]
        for (tool, number) in cases {
            let first = await call(tool, ["index": .int(number)], on: inspector())
            #expect(!first.isError, "\(tool): \(first.text)")
            #expect(first.text.hasPrefix("Characters 1–\(ToolCatalog.defaultMaxCharacters) of "), "\(tool)")
            #expect(first.text.contains("wwww"))
            var offset = 0
            var seen = 0
            while true {
                let part = await call(tool, ["index": .int(number), "character_offset": .int(offset), "max_characters": .int(7_000)], on: inspector())
                seen += part.text.filter { $0 == "w" }.count
                offset += 7_000
                if part.text.contains("That is all.") { break }
                if offset > 100_000 { Issue.record("never ended"); break }
            }
            #expect(seen >= 25_000, "\(tool) returned \(seen) of its characters")
        }
    }

    @Test("A request read whole holds every header")
    func everyHeader() async {
        let result = await call(ToolCatalog.networkName, ["index": 1, "character_offset": 20_000, "max_characters": 20_000], on: inspector())
        #expect(result.text.contains("h59: v"))
    }

    @Test("An index past the end, below 1 or with limit or offset is refused")
    func badIndex() async {
        for arguments in [["index": Value.int(3)], ["index": 0], ["index": 1, "limit": 5], ["index": 1, "offset": 1]] {
            let result = await call(ToolCatalog.consoleName, arguments, on: inspector())
            #expect(result.isError, "\(arguments)")
        }
    }

    @Test("Rows are numbered, so the number to pass is on the row")
    func rowsAreNumbered() async {
        let result = await call(ToolCatalog.consoleName, [:], on: inspector())
        #expect(result.text.contains("\n2. [error] (uncaught)"))
    }
}
