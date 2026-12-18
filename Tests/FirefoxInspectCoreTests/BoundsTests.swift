import Foundation
import ImageIO
import Testing

@testable import FirefoxInspectCore

@Suite("Bounds")
struct BoundsTests {
    private func call(
        _ name: String, _ arguments: [String: Value] = [:], on inspector: FakeInspector
    ) async -> ToolOutput {
        await InspectTools(inspector: inspector, addressGuard: InspectToolsTests.addressGuard).handle(
            .init(name: name, arguments: arguments))
    }

    private static func padded(_ index: Int) -> String { String(format: "%04d", index) }

    private static func filled(_ lead: String, to width: Int) -> String {
        lead + String(repeating: "x", count: max(width - lead.count, 0))
    }

    private struct Listing: Sendable, CustomTestStringConvertible {
        var tool: String
        var things: String
        var limits: ClosedRange<Int>
        var defaultLimit: Int
        var arguments: [String: Value] = [:]
        var inspector: @Sendable (Int) -> FakeInspector
        var row: @Sendable (Int) -> String

        var testDescription: String { tool }

        func rows(in text: String, of count: Int) -> [Int] {
            (0..<count).filter { text.contains(row($0)) }
        }
    }

    private static let console = Listing(
        tool: ToolCatalog.consoleName, things: "console messages",
        limits: ToolCatalog.consoleLimitRange, defaultLimit: ToolCatalog.defaultConsoleLimit,
        inspector: { count in
            let inspector = FakeInspector()
            inspector.console = (0..<count).map {
                ConsoleEntry(
                    level: "warn", source: "javascript",
                    text: filled("row-\(padded($0))-", to: ToolCatalog.consoleTextWidth),
                    timestamp: Date(timeIntervalSince1970: 0))
            }
            return inspector
        },
        row: { "row-\(padded($0))-" })

    private static let network = Listing(
        tool: ToolCatalog.networkName, things: "requests", limits: ToolCatalog.networkLimitRange,
        defaultLimit: ToolCatalog.defaultNetworkLimit,
        inspector: { count in
            let inspector = FakeInspector()
            inspector.network = (0..<count).map {
                NetworkEntry(
                    id: filled("id-\(padded($0))-", to: ToolCatalog.nameWidth), method: "OPTIONS",
                    url: filled("https://example.com/row-\(padded($0))-", to: ToolCatalog.urlWidth),
                    status: 200, mimeType: filled("application/", to: ToolCatalog.nameWidth),
                    bytes: 123_456_789, durationMilliseconds: 123_456)
            }
            return inspector
        },
        row: { "row-\(padded($0))-" })

    private static let storage = Listing(
        tool: ToolCatalog.storageName, things: "storage entries",
        limits: ToolCatalog.storageLimitRange, defaultLimit: ToolCatalog.defaultStorageLimit,
        inspector: { count in
            let inspector = FakeInspector()
            let cookies = count / 2
            inspector.snapshot = StorageSnapshot(
                cookies: (0..<cookies).map {
                    CookieInfo(
                        name: filled("row-\(padded($0))-", to: ToolCatalog.nameWidth),
                        domain: filled("a.example.com", to: ToolCatalog.nameWidth),
                        path: filled("/", to: ToolCatalog.nameWidth),
                        value: filled("v", to: ToolCatalog.storageValueWidth), isHTTPOnly: true,
                        isSecure: true)
                },
                local: Dictionary(
                    uniqueKeysWithValues: (cookies..<count).map {
                        (
                            filled("row-\(padded($0))-", to: ToolCatalog.nameWidth),
                            filled("v", to: ToolCatalog.storageValueWidth)
                        )
                    }),
                session: [:])
            return inspector
        },
        row: { "row-\(padded($0))-" })

    private static let listings = [console, network, storage]

    @Test("A call with no optional argument returns one default page, announced before the data", arguments: listings)
    private func defaultPage(_ listing: Listing) async {
        let total = listing.defaultLimit + 5
        let result = await call(listing.tool, listing.arguments, on: listing.inspector(total))
        #expect(!result.isError)
        #expect(
            result.text.hasPrefix(
                "Showing 1–\(listing.defaultLimit) of \(total) \(listing.things). Pass offset=\(listing.defaultLimit) for the next page.\n\n"))
        #expect(listing.rows(in: result.text, of: total) == Array(0..<listing.defaultLimit))
        #expect(result.text.utf16.count <= ToolStandard.usualPage)
    }

    @Test("A result that holds every row from the start carries no notice", arguments: listings)
    private func wholeListingHasNoNotice(_ listing: Listing) async {
        let result = await call(listing.tool, listing.arguments, on: listing.inspector(listing.defaultLimit))
        #expect(listing.rows(in: result.text, of: listing.defaultLimit).count == listing.defaultLimit)
        #expect(!result.text.contains("Showing"))
        #expect(!result.text.contains("is outside"))
    }

    @Test("limit at its maximum is used as asked, and a full page of the widest rows fits a result", arguments: listings)
    private func limitAtItsMaximum(_ listing: Listing) async {
        let maximum = listing.limits.upperBound
        let total = maximum + 10
        let result = await call(listing.tool, ["limit": .int(maximum)], on: listing.inspector(total))
        #expect(!result.text.contains("is outside"))
        #expect(
            result.text.hasPrefix(
                "Showing 1–\(maximum) of \(total) \(listing.things). Pass offset=\(maximum) for the next page.\n\n"))
        #expect(listing.rows(in: result.text, of: total) == Array(0..<maximum))
        #expect(result.text.utf16.count <= ToolStandard.longestResult)
    }

    @Test("limit one past either end is moved to the nearest value, and the result says which", arguments: listings)
    private func limitPastItsRange(_ listing: Listing) async {
        let maximum = listing.limits.upperBound
        let total = maximum + 10

        let over = await call(listing.tool, ["limit": .int(maximum + 1)], on: listing.inspector(total))
        #expect(
            over.text.hasPrefix(
                "limit=\(maximum + 1) is outside 1–\(maximum); \(maximum) was used.\nShowing 1–\(maximum) of \(total) \(listing.things). Pass offset=\(maximum) for the next page.\n\n"))

        let under = await call(listing.tool, ["limit": .int(0)], on: listing.inspector(total))
        #expect(under.text.hasPrefix("limit=0 is outside 1–\(maximum); 1 was used.\nShowing 1–1 of \(total) "))
        #expect(listing.rows(in: under.text, of: total) == [0])
    }

    @Test("Each page starts where the last one ended, and the last says that is all", arguments: listings)
    private func pagesChain(_ listing: Listing) async {
        let inspector = listing.inspector(7)
        let first = await call(listing.tool, ["limit": .int(3)], on: inspector)
        #expect(first.text.hasPrefix("Showing 1–3 of 7 \(listing.things). Pass offset=3 for the next page.\n\n"))
        #expect(listing.rows(in: first.text, of: 7) == [0, 1, 2])

        let second = await call(listing.tool, ["limit": .int(3), "offset": .int(3)], on: inspector)
        #expect(second.text.hasPrefix("Showing 4–6 of 7 \(listing.things). Pass offset=6 for the next page.\n\n"))
        #expect(listing.rows(in: second.text, of: 7) == [3, 4, 5])

        let last = await call(listing.tool, ["limit": .int(3), "offset": .int(6)], on: inspector)
        #expect(last.text.hasPrefix("Showing 7–7 of 7 \(listing.things). That is all.\n\n"))
        #expect(listing.rows(in: last.text, of: 7) == [6])
    }

    @Test("An offset past the end returns no row and says so; a negative one is moved to zero", arguments: listings)
    private func offsetEdges(_ listing: Listing) async {
        let inspector = listing.inspector(7)
        let past = await call(listing.tool, ["offset": .int(7)], on: inspector)
        #expect(!past.isError)
        #expect(past.text.hasPrefix("Showing 0 of 7 \(listing.things): offset=7 is past the end. That is all."))
        #expect(listing.rows(in: past.text, of: 7).isEmpty)

        let negative = await call(listing.tool, ["offset": .int(-1)], on: inspector)
        let range = ToolCatalog.offsetRange
        #expect(negative.text.hasPrefix("offset=-1 is outside \(range.lowerBound)–\(range.upperBound); 0 was used.\n\n"))
        #expect(listing.rows(in: negative.text, of: 7) == Array(0..<7))
    }

    @Test("An empty history says so, with no page notice")
    func emptyHistories() async {
        for listing in [Self.console, Self.network] {
            let result = await call(listing.tool, [:], on: listing.inspector(0))
            #expect(!result.text.contains("Showing"), "\(listing.tool)")
        }
        #expect(await call("firefox_list_console_messages", on: FakeInspector()).text == "No console messages from Fixture page (example.com). Output written before the page started loading is not kept.")
        #expect(await call("firefox_list_network_requests", on: FakeInspector()).text == "No requests from Fixture page (example.com).")
        let empty = FakeInspector()
        empty.snapshot = StorageSnapshot(cookies: [], local: [:], session: [:])
        #expect(
            await call("firefox_list_page_storage", on: empty).text
                == "No cookies, localStorage or sessionStorage entries for Fixture page (example.com).")
    }

    @Test("The three kinds of storage are listed in one stated order, a page may end in another kind")
    func storageOrder() async {
        let inspector = FakeInspector()
        func cookie(_ name: String, _ domain: String) -> CookieInfo {
            CookieInfo(name: name, domain: domain, path: "/", value: "v", isHTTPOnly: false, isSecure: false)
        }
        inspector.snapshot = StorageSnapshot(
            cookies: [cookie("b", "b.example.com"), cookie("z", "a.example.com"), cookie("a", "a.example.com")],
            local: ["m": "1", "k": "2"], session: ["s": "3"])
        let result = await call("firefox_list_page_storage", ["limit": .int(4), "offset": .int(1)], on: inspector)
        #expect(result.text.hasPrefix("Showing 2–5 of 6 storage entries. Pass offset=5 for the next page.\n\n"))
        let body = result.text.components(separatedBy: "\n\n").last ?? ""
        #expect(
            body == "Storage of Fixture page (example.com):\nCookies (3):\n  2. z=v  [a.example.com/]\n  3. b=v  [b.example.com/]\nlocalStorage (2):\n  4. k=2\n  5. m=1")
    }

    @Test("A history that dropped its oldest entries says how many, before the data")
    func droppedEntries() async {
        let console = FakeInspector()
        console.console = Self.console.inspector(2).console
        console.droppedConsole = 7
        let consoleResult = await call("firefox_list_console_messages", on: console)
        #expect(
            consoleResult.text.hasPrefix(
                "The oldest 7 console messages were dropped because the history of \(EventBuffer.consoleCapacity) was full; the rows below start after them.\n\n"))

        let network = Self.network.inspector(2)
        network.droppedNetwork = 3
        let networkResult = await call("firefox_list_network_requests", on: network)
        #expect(
            networkResult.text.hasPrefix(
                "The oldest 3 requests were dropped because the history of \(EventBuffer.networkCapacity) was full; the rows below start after them.\n\n"))
        #expect(!(await call("firefox_list_console_messages", on: Self.console.inspector(2))).text.contains("dropped"))
    }

    @Test("A field is clipped only past its width, and a clipped one names the argument that reads it whole")
    func clipping() async {
        let inspector = FakeInspector()
        let width = ToolCatalog.consoleTextWidth
        func entry(_ text: String) -> ConsoleEntry {
            ConsoleEntry(level: "info", source: "console", text: text, timestamp: Date(timeIntervalSince1970: 0))
        }
        inspector.console = [entry(String(repeating: "a", count: width))]
        #expect(!(await call("firefox_list_console_messages", on: inspector)).text.contains("clipped"))

        inspector.console = [entry(String(repeating: "a", count: width + 1))]
        #expect(
            (await call("firefox_list_console_messages", on: inspector)).text.hasPrefix(
                "Text is clipped to \(width) characters in each row. Read one in full with firefox_list_console_messages (argument index)."))
    }

    private struct ClippedField: Sendable, CustomTestStringConvertible {
        var testDescription: String
        var width: Int
        var tool: String
        var arguments: [String: Value] = [:]
        var inspector: @Sendable (String) -> FakeInspector
    }

    private static let clippedFields: [ClippedField] = [
        ClippedField(testDescription: "request URL", width: ToolCatalog.urlWidth, tool: ToolCatalog.networkName) { text in
            let inspector = FakeInspector()
            inspector.network = [NetworkEntry(id: "1", method: "GET", url: text, status: 200)]
            return inspector
        },
        ClippedField(
            testDescription: "header value", width: ToolCatalog.headerValueWidth, tool: ToolCatalog.networkName,
            arguments: ["include_headers": true]
        ) { text in
            let inspector = FakeInspector()
            inspector.network = [
                NetworkEntry(id: "1", method: "GET", url: "https://example.com/", status: 200,
                    requestHeaders: [HTTPHeader(name: "X-Fixture", value: text)])
            ]
            return inspector
        },
        ClippedField(testDescription: "storage key", width: ToolCatalog.nameWidth, tool: ToolCatalog.storageName) { text in
            let inspector = FakeInspector()
            inspector.snapshot = StorageSnapshot(cookies: [], local: [text: "v"], session: [:])
            return inspector
        },
        ClippedField(testDescription: "storage value", width: ToolCatalog.storageValueWidth, tool: ToolCatalog.storageName) { text in
            let inspector = FakeInspector()
            inspector.snapshot = StorageSnapshot(cookies: [], local: [:], session: ["k": text])
            return inspector
        },
    ]

    @Test("Each field a description says is cut is cut at its stated width, and not before", arguments: clippedFields)
    private func fieldWidths(_ field: ClippedField) async {
        let exact = String(repeating: "y", count: field.width)
        let atWidth = await call(field.tool, field.arguments, on: field.inspector(exact))
        #expect(atWidth.text.contains(exact) && !atWidth.text.contains("clipped"))

        let over = await call(field.tool, field.arguments, on: field.inspector(exact + "z"))
        #expect(over.text.contains(exact + "…"))
        #expect(over.text.contains("is clipped to \(field.width) characters in each row. Read one in full with \(field.tool) (argument index)."))
        #expect(!over.text.contains("z"))
    }

    @Test("A request with more headers than may be listed lists the first ones and says so")
    func headersAreBounded() async {
        let headers = (0..<400).map { HTTPHeader(name: "h\($0)", value: "v") }
        let inspector = FakeInspector()
        inspector.network = [NetworkEntry(id: "1", method: "GET", url: "https://example.com/", status: 200, requestHeaders: headers)]
        let result = await call("firefox_list_network_requests", ["include_headers": true], on: inspector)
        let maximum = ToolCatalog.headersPerDirection
        #expect(result.text.contains("Headers are cut to \(maximum) in each direction in each row. Read one request in full with firefox_list_network_requests (argument index)."))
        #expect(result.text.contains("h\(maximum - 1): v") && !result.text.contains("h\(maximum): v"))
    }

    @Test("firefox_open_url clips a long title and says where to read it whole; a title at the width is not clipped")
    func openedTitle() async {
        let width = ToolCatalog.titleWidth
        let exact = Format().opened(PageInfo(url: "https://example.com/", title: String(repeating: "t", count: width)))
        #expect(!exact.contains("clipped"))
        let over = Format().opened(PageInfo(url: "https://example.com/", title: String(repeating: "t", count: width + 1)))
        #expect(over.hasPrefix("Title is clipped to \(width) characters in each row. Read one in full with firefox_get_page_elements.\n\n"))
        #expect(over.hasSuffix(String(repeating: "t", count: width) + "…"))

        let url = "https://example.com/" + String(repeating: "u", count: ToolCatalog.largestURLWidth)
        let long = Format().opened(PageInfo(url: url, title: "T"))
        #expect(long.hasPrefix("URL is clipped to \(ToolCatalog.largestURLWidth) characters in each row. Read one in full with firefox_list_network_requests (argument index)."))
        #expect(long.utf16.count < ToolStandard.usualPage)
    }

    @Test("An element over the size this server reads is refused with its size and what to do")
    func elementTooLarge() async {
        let inspector = FakeInspector()
        inspector.failure = .elementTooLarge(size: ToolCatalog.largestElement + 1)
        let result = await call("firefox_get_page_elements", on: inspector)
        #expect(result.isError)
        #expect(result.text.contains("holds \(ToolCatalog.largestElement + 1) characters, more than the \(ToolCatalog.largestElement)"))
        #expect(result.text.contains("Pass a selector that matches a smaller element."))
    }

    @Test("A page of rows too wide to fit holds fewer of them and says where to resume")
    func widePageShrinks() async throws {
        let headers = (0..<20).map {
            HTTPHeader(
                name: Self.filled("h\($0)-", to: ToolCatalog.nameWidth),
                value: String(repeating: "v", count: ToolCatalog.headerValueWidth))
        }
        let inspector = FakeInspector()
        inspector.network = (0..<60).map {
            NetworkEntry(
                id: "id-\(Self.padded($0))", method: "GET", url: "https://example.com/row-\(Self.padded($0))-",
                status: 200, requestHeaders: headers, responseHeaders: headers)
        }
        let maximum = ToolCatalog.networkLimitRange.upperBound
        var offset = 0
        var seen: [Int] = []
        while offset < 60 {
            let result = await call(
                "firefox_list_network_requests",
                ["include_headers": true, "limit": .int(maximum), "offset": .int(offset)], on: inspector)
            #expect(result.text.utf16.count <= ToolStandard.longestResult)
            let shown = (0..<60).filter { result.text.contains("row-\(Self.padded($0))-") }
            let last = try #require(shown.last)
            #expect(shown.first == offset)
            #expect(shown.count < maximum)
            let next = last + 1 < 60 ? "Pass offset=\(last + 1) for the next page." : "That is all."
            #expect(result.text.hasPrefix("Showing \(offset + 1)–\(last + 1) of 60 requests. \(next)\n\n"))
            seen += shown
            offset = last + 1
        }
        #expect(seen == Array(0..<60))
    }

    private static let html = String((0..<30_000).map { Character(UnicodeScalar(97 + UInt8($0 % 26))) })

    private func inspectorWithElement(_ text: String = html) -> FakeInspector {
        let inspector = FakeInspector()
        inspector.elementsResult = ElementsResult(matchCount: 1, html: text)
        inspector.bodyText = text
        return inspector
    }

    private func data(of text: String) -> String {
        String(text.split(separator: "\n\n", maxSplits: 2, omittingEmptySubsequences: false).last ?? "")
    }

    @Test("A long element comes as one default window, announced before the data")
    func defaultWindow() async {
        let size = ToolCatalog.defaultMaxCharacters
        let result = await call("firefox_get_page_elements", on: inspectorWithElement())
        #expect(result.text.hasPrefix("Characters 1–\(size) of 30000. Pass character_offset=\(size) for the rest.\n\n1 match for 'html' in Fixture page (example.com); it is below:\n\n"))
        #expect(data(of: result.text) == String(Self.html.prefix(size)))
    }

    @Test("Windows chain: each starts where the last ended, and together they are the whole text", arguments: [ToolCatalog.elementsName, ToolCatalog.bodyName])
    private func windowsChain(_ tool: String) async {
        let inspector = inspectorWithElement()
        var offset = 0
        var joined = ""
        while offset < Self.html.count {
            var arguments: [String: Value] = ["character_offset": .int(offset), "max_characters": .int(7_000)]
            if tool == ToolCatalog.bodyName { arguments["request_id"] = "r1" }
            let result = await call(tool, arguments, on: inspector)
            let window = data(of: result.text)
            let last = offset + window.count
            let next = last < Self.html.count ? "Pass character_offset=\(last) for the rest." : "That is all."
            #expect(result.text.hasPrefix("Characters \(offset + 1)–\(last) of 30000. \(next)\n\n"))
            #expect(window.count == min(7_000, Self.html.count - offset))
            joined += window
            offset = last
        }
        #expect(joined == Self.html)
    }

    @Test("A long body comes as one default window, announced before the data")
    func defaultBodyWindow() async {
        let size = ToolCatalog.defaultMaxCharacters
        let result = await call("firefox_get_network_response_body", ["request_id": "r1"], on: inspectorWithElement())
        #expect(result.text.hasPrefix("Characters 1–\(size) of 30000. Pass character_offset=\(size) for the rest.\n\n"))
        #expect(result.text.hasSuffix("\n\n" + String(Self.html.prefix(size))))
        let heading = "Body of GET https://example.com/app.js (request r1) on Fixture page (example.com):\n\n"
        #expect(result.text.count == "Characters 1–\(size) of 30000. Pass character_offset=\(size) for the rest.\n\n".count + heading.count + size)
    }

    @Test("The element result says how many elements matched: several, or none")
    func matchCounts() async {
        let several = FakeInspector()
        several.elementsResult = ElementsResult(matchCount: 3, html: "<li>a</li>")
        let three = await call("firefox_get_page_elements", ["selector": "li"], on: several)
        #expect(three.text == "3 matches for 'li' in Fixture page (example.com); the first is below (narrow the selector to reach another):\n\n<li>a</li>")

        let none = FakeInspector()
        none.elementsResult = ElementsResult(matchCount: 0, html: "")
        let zero = await call("firefox_get_page_elements", ["selector": "table"], on: none)
        #expect(!zero.isError)
        #expect(zero.text == "No element of Fixture page (example.com) matches 'table'.")
    }

    @Test("A text that fits one window carries no notice, and an offset past the end says so")
    func shortTextAndPastTheEnd() async {
        let inspector = inspectorWithElement("<p>short</p>")
        let whole = await call("firefox_get_page_elements", on: inspector)
        #expect(whole.text == "1 match for 'html' in Fixture page (example.com); it is below:\n\n<p>short</p>")

        let past = await call("firefox_get_page_elements", ["character_offset": .int(40)], on: inspector)
        #expect(past.text.hasPrefix("Characters 0 of 12: character_offset=40 is past the end. That is all."))
    }

    @Test("max_characters and character_offset one past their ranges are moved, and the result says which")
    func windowArgumentsOutsideTheirRanges() async {
        let inspector = inspectorWithElement()
        let range = ToolCatalog.maxCharactersRange
        let over = await call("firefox_get_page_elements", ["max_characters": .int(range.upperBound + 1)], on: inspector)
        #expect(over.text.hasPrefix("max_characters=\(range.upperBound + 1) is outside 1–\(range.upperBound); \(range.upperBound) was used.\nCharacters 1–\(range.upperBound) of 30000."))
        #expect(over.text.utf16.count <= ToolStandard.longestResult)

        let under = await call("firefox_get_network_response_body", ["request_id": "r1", "max_characters": .int(0)], on: inspector)
        #expect(under.text.hasPrefix("max_characters=0 is outside 1–\(range.upperBound); 1 was used.\nCharacters 1–1 of 30000."))

        let negative = await call("firefox_get_page_elements", ["character_offset": .int(-5)], on: inspector)
        #expect(negative.text.hasPrefix("character_offset=-5 is outside 0–\(ToolCatalog.offsetRange.upperBound); 0 was used.\n"))
    }

    @Test("A window of characters that take several UTF-16 units each holds fewer and says where to resume")
    func wideWindowShrinks() async {
        let family = "👨‍👩‍👧"
        let text = String(repeating: family, count: 20_000)
        #expect(text.utf16.count > ToolStandard.longestResult)
        let result = await call(
            "firefox_get_page_elements", ["max_characters": .int(20_000)], on: inspectorWithElement(text))
        #expect(result.text.utf16.count <= ToolStandard.longestResult)
        #expect(result.text.contains("Pass character_offset="))
        #expect(!result.text.contains("Cut at \(ToolStandard.longestResult)"))
    }

    @Test("A binary body says it is base64, before the data")
    func base64Body() async {
        let inspector = inspectorWithElement("QUJD")
        inspector.bodyIsBase64 = true
        let result = await call("firefox_get_network_response_body", ["request_id": "r1"], on: inspector)
        #expect(result.text == "Binary body, base64-encoded.\n\nBody of GET https://example.com/app.js (request r1) on Fixture page (example.com):\n\nQUJD")
    }

    private func image(_ output: ToolOutput) -> (data: String, mimeType: String)? {
        let images = output.content.compactMap { block -> (String, String)? in
            if case .image(let data, let mimeType) = block { return (data, mimeType) }
            return nil
        }
        return images.count == 1 ? images[0] : nil
    }

    private func pixels(_ base64: String) -> (width: Int, height: Int)? {
        guard let data = Data(base64Encoded: base64), data.count > 24 else { return nil }
        if data.starts(with: [0x89, 0x50]) {
            let word = { (at: Int) in data[at..<at + 4].reduce(0) { $0 << 8 | Int($1) } }
            return (word(16), word(20))
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }
        return (image.width, image.height)
    }

    @Test("A screenshot inside the limits is sent as it came, with no notice")
    func screenshotInsideTheLimits() async throws {
        let inspector = FakeInspector()
        inspector.screenshotData = FakeInspector.png(width: ToolCatalog.largestScreenshotSide, height: 100)
        let result = await call("firefox_screenshot_page", on: inspector)
        #expect(result.content.count == 2)
        #expect(result.text == "Screenshot of Fixture page (example.com).")
        #expect(try #require(image(result)).data == inspector.screenshotData)
    }

    @Test("A screenshot one pixel too wide or too tall is scaled to the limit, and a line says so")
    func screenshotScaled() async throws {
        let side = ToolCatalog.largestScreenshotSide
        for (width, height) in [(side + 1, 400), (400, side + 1)] {
            let inspector = FakeInspector()
            inspector.screenshotData = FakeInspector.png(width: width, height: height)
            let result = await call("firefox_screenshot_page", on: inspector)
            let sent = try #require(image(result))
            let size = try #require(pixels(sent.data))
            #expect(max(size.width, size.height) == side)
            #expect(sent.mimeType == "image/png")
            #expect(
                result.text == "Screenshot of Fixture page (example.com). The viewport was \(width)×\(height) pixels; the image is \(size.width)×\(size.height) PNG, "
                    + "scaled down to fit \(side) pixels and \(ToolCatalog.largestScreenshotBytes) bytes.")
        }
    }

    @Test("A screenshot over the byte limit is re-encoded to fit it")
    func screenshotTooHeavy() async throws {
        let inspector = FakeInspector()
        inspector.screenshotData = FakeInspector.png(width: 1_500, height: 1_000, noise: true)
        let original = try #require(Data(base64Encoded: inspector.screenshotData)).count
        #expect(original > ToolCatalog.largestScreenshotBytes)
        let result = await call("firefox_screenshot_page", on: inspector)
        let sent = try #require(image(result))
        #expect(try #require(Data(base64Encoded: sent.data)).count <= ToolCatalog.largestScreenshotBytes)
        let size = try #require(pixels(sent.data))
        #expect(max(size.width, size.height) <= ToolCatalog.largestScreenshotSide)
        #expect(sent.mimeType == "image/jpeg")
        let viewport = "Screenshot of Fixture page (example.com). The viewport was 1500×1000 pixels; "
        if size.width == 1_500 {
            #expect(
                result.text == viewport
                    + "the image is the same size, re-encoded as JPEG to fit \(ToolCatalog.largestScreenshotBytes) bytes.")
        } else {
            #expect(
                result.text == viewport + "the image is \(size.width)×\(size.height) JPEG, scaled down to fit "
                    + "\(ToolCatalog.largestScreenshotSide) pixels and \(ToolCatalog.largestScreenshotBytes) bytes.")
        }
    }

    @Test("Something that is not an image is refused, not passed on")
    func screenshotUnreadable() async {
        let inspector = FakeInspector()
        inspector.screenshotData = "AAAA"
        let result = await call("firefox_screenshot_page", on: inspector)
        #expect(result.isError)
        #expect(result.text == InspectError.screenshotUnreadable.message)
        #expect(image(result) == nil)
    }

    @Test("An argument the schema does not list is refused, with the names that are allowed")
    func unknownArguments() async {
        let renamed = await call("firefox_get_page_elements", ["limit": .int(5)], on: FakeInspector())
        #expect(renamed.isError)
        #expect(renamed.text.contains("Argument 'limit' is not valid"))
        #expect(renamed.text.contains("character_offset, max_characters, selector"))

        let none = await call("firefox_status", ["verbose": true], on: FakeInspector())
        #expect(none.isError)
        #expect(none.text.contains("this tool takes no arguments"))
    }

    @Test("A wrong type is refused with the form expected")
    func wrongTypes() async {
        let inspector = FakeInspector()
        for (tool, arguments, expected) in [
            ("firefox_list_console_messages", ["limit": Value.string("many")], "a whole number was expected"),
            ("firefox_open_url", ["url": "https://example.com/", "person_asked_for_local_page": "yes"], "true or false was expected"),
            ("firefox_list_console_messages", ["level": "fatal"], "expected one of: debug, info, warn, error"),
            ("firefox_get_page_elements", ["selector": 5], "text was expected"),
            ("firefox_list_network_requests", ["offset": 1.5], "a whole number was expected"),
            ("firefox_get_network_response_body", ["request_id": 7], "text was expected"),
        ] as [(String, [String: Value], String)] {
            let result = await call(tool, arguments, on: inspector)
            #expect(result.isError, "\(tool) \(arguments)")
            #expect(result.text.contains(expected), "\(tool) \(arguments)")
        }
    }

    @Test("An error repeats only the start of a caller's text, and stays within its limit")
    func errorsEchoLittle() async {
        let long = String(repeating: "q", count: 5_000)
        let unknown = await call("firefox_get_page_elements", [long: 1], on: FakeInspector())
        let tool = await call(long, on: FakeInspector())
        let scheme = await call("firefox_open_url", ["url": .string("ftp://" + long)], on: FakeInspector())
        for result in [unknown, tool, scheme] {
            #expect(result.isError)
            #expect(result.text.utf16.count < ToolStandard.longestError)
            #expect(!result.text.contains(String(repeating: "q", count: ToolStandard.echoWidth + 1)))
        }
    }

    @Test("A call that outlasts its deadline is answered with an error that says how to ask for less")
    func deadline() async {
        let inspector = FakeInspector()
        inspector.openDelay = .seconds(5)
        let result = await InspectTools(inspector: inspector, addressGuard: InspectToolsTests.addressGuard, timeout: .seconds(1)).handle(
            .init(name: "firefox_open_url", arguments: ["url": "https://example.com/"]))
        #expect(result.isError)
        #expect(result.text.contains("did not finish within 1 seconds"))
        #expect(result.text.contains("may still be loading"))
        #expect(ToolCatalog.deadline < ToolStandard.timeLimit)
    }

    @Test("The instructions and every description are within their limit, as sent")
    func descriptionsWithinTheirLimit() {
        #expect(
            ToolStandard.overlongTexts(instructions: InspectMCPServer.instructions, catalog: ToolCatalog.all()).isEmpty)
    }

    @Test("Every bound a text quotes is the constant the code enforces")
    func statedBoundsMatchTheCode() {
        let descriptions = Dictionary(uniqueKeysWithValues: ToolCatalog.all().map { ($0.name, $0.description ?? "") })
        let stated: [(String, String)] = [
            (ToolCatalog.openURLName, "cut to \(ToolCatalog.titleWidth) characters"),
            (ToolCatalog.openURLName, "cut to \(ToolCatalog.largestURLWidth) characters"),
            (ToolCatalog.openURLName, "after \(ToolCatalog.pageLoadTimeout.components.seconds) seconds"),
            (ToolCatalog.elementsName, "in a window of \(ToolCatalog.defaultMaxCharacters) characters"),
            (ToolCatalog.elementsName, "more than \(ToolCatalog.largestElement) characters"),
            (ToolCatalog.consoleName, "At most \(EventBuffer.consoleCapacity) messages are kept"),
            (ToolCatalog.consoleName, "\(ToolCatalog.defaultConsoleLimit) messages to a page"),
            (ToolCatalog.consoleName, "its text, cut to \(ToolCatalog.consoleTextWidth) characters"),
            (ToolCatalog.networkName, "At most \(EventBuffer.networkCapacity) requests are kept"),
            (ToolCatalog.networkName, "\(ToolCatalog.defaultNetworkLimit) requests to a page"),
            (ToolCatalog.networkName, "URL, cut to \(ToolCatalog.urlWidth) characters"),
            (ToolCatalog.networkName, "at most \(ToolCatalog.headersPerDirection) request headers and \(ToolCatalog.headersPerDirection) response headers"),
            (ToolCatalog.networkName, "each value to \(ToolCatalog.headerValueWidth)"),
            (ToolCatalog.bodyName, "in a window of \(ToolCatalog.defaultMaxCharacters) characters"),
            (ToolCatalog.bodyName, "bodies over \(ToolCatalog.largestResponseBody / 1_000_000) MB"),
            (ToolCatalog.storageName, "\(ToolCatalog.defaultStorageLimit) entries to a page"),
            (ToolCatalog.storageName, "Names are cut to \(ToolCatalog.nameWidth) characters and values to \(ToolCatalog.storageValueWidth),"),
            (ToolCatalog.screenshotName, "at most \(ToolCatalog.largestScreenshotSide) pixels on its long side and \(ToolCatalog.largestScreenshotBytes) bytes"),
        ]
        for (tool, phrase) in stated {
            #expect(descriptions[tool]?.contains(phrase) == true, "\(tool): \(phrase)")
        }

        #expect(InspectMCPServer.instructions.contains("not finished after \(ToolCatalog.deadline.components.seconds) seconds"))

        for (tool, range, fallback) in [
            (ToolCatalog.console, ToolCatalog.consoleLimitRange, ToolCatalog.defaultConsoleLimit),
            (ToolCatalog.network, ToolCatalog.networkLimitRange, ToolCatalog.defaultNetworkLimit),
            (ToolCatalog.storage, ToolCatalog.storageLimitRange, ToolCatalog.defaultStorageLimit),
        ] {
            let schema = tool.inputSchema.objectValue?["properties"]?.objectValue?["limit"]?.objectValue
            #expect(schema?["minimum"]?.intValue == range.lowerBound, "\(tool.name)")
            #expect(schema?["maximum"]?.intValue == range.upperBound, "\(tool.name)")
            #expect(schema?["default"]?.intValue == fallback, "\(tool.name)")
        }
        for tool in [ToolCatalog.elements, ToolCatalog.responseBody] {
            let schema = tool.inputSchema.objectValue?["properties"]?.objectValue?["max_characters"]?.objectValue
            #expect(schema?["maximum"]?.intValue == ToolCatalog.maxCharactersRange.upperBound, "\(tool.name)")
            #expect(schema?["default"]?.intValue == ToolCatalog.defaultMaxCharacters, "\(tool.name)")
        }
    }

    @Test("The manifest and the server carry the same version, and the manifest lists every tool")
    func manifestAgrees() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let manifest = try JSONDecoder().decode(
            Value.self, from: Data(contentsOf: root.appendingPathComponent("extension/manifest.json")))
        #expect(manifest.objectValue?["version"]?.stringValue == InspectMCPServer.version)
        let listed = manifest.objectValue?["tools"]?.arrayValue?.compactMap { $0.objectValue?["name"]?.stringValue }
        #expect(Set(listed ?? []) == Set(ToolCatalog.all().map(\.name)))
    }
}
