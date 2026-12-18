import Foundation
import Testing

@testable import FirefoxInspectCore

actor ScriptedTransport: BiDiTransport {
    nonisolated let events: AsyncStream<BiDiEvent>
    private let sink: AsyncStream<BiDiEvent>.Continuation
    private(set) var methods: [String] = []
    private(set) var timeouts: [String: Duration] = [:]
    private(set) var parameters: [String: Value] = [:]
    private(set) var sent: [(method: String, params: Value)] = []
    var before: [String: @Sendable () async -> Void] = [:]
    var failures: [String: any Error] = [:]
    var delays: [String: Duration] = [:]
    var replies: [String: Value] = [
        "session.new": .object(["capabilities": .object(["browserVersion": .string("999.0")])]),
        "browsingContext.getTree": .object([
            "contexts": .array([.object(["context": .string("tab-1")])])
        ]),
        "script.callFunction": ScriptedTransport.pageReturned(
            #"{"url":"https://example.com/","title":"Fixture page"}"#),
    ]

    init() {
        (events, sink) = AsyncStream.makeStream(of: BiDiEvent.self)
    }

    static func pageReturned(_ json: String) -> Value {
        .object([
            "type": .string("success"),
            "result": .object(["type": .string("string"), "value": .string(json)]),
        ])
    }

    func send(_ method: String, _ params: Value, timeout: Duration) async throws -> Value {
        methods.append(method)
        timeouts[method] = timeout
        parameters[method] = params
        sent.append((method, params))
        if let hook = before[method] { await hook() }
        if let delay = delays[method] { try? await Task.sleep(for: delay) }
        if let failure = failures[method] { throw failure }
        return replies[method] ?? .object([:])
    }

    func reply(to method: String, with value: Value) { replies[method] = value }
    func fail(_ method: String, with error: any Error) { failures[method] = error }
    func delay(_ method: String, by duration: Duration) { delays[method] = duration }
    func emit(_ event: BiDiEvent) { sink.yield(event) }
    func close() { sink.finish() }
    func run(before method: String, _ hook: @escaping @Sendable () async -> Void) { before[method] = hook }
    func commands(_ method: String) -> [Value] { sent.filter { $0.method == method }.map(\.params) }
}

final class ShutdownCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    func increment() { lock.lock(); value += 1; lock.unlock() }
}

@Suite("Firefox inspector")
struct FirefoxInspectorTests {
    private func makeInspector(_ transport: any BiDiTransport, _ counter: ShutdownCounter)
        -> FirefoxInspector
    {
        FirefoxInspector(executable: "/fake/firefox") { _ in
            BrowserConnection(transport: transport, shutDown: { counter.increment() })
        }
    }

    @Test("The first call starts the session, subscribes to events and finds the tab")
    func startup() async throws {
        let transport = ScriptedTransport()
        let inspector = makeInspector(transport, ShutdownCounter())

        let page = try await inspector.open(url: "https://example.com/", allowLocalAddresses: false)

        #expect(page == PageInfo(url: "https://example.com/", title: "Fixture page"))
        let methods = await transport.methods
        #expect(methods.prefix(5) == ["session.new", "session.subscribe", "network.addDataCollector", "network.addIntercept", "browsingContext.getTree"])
        #expect(methods.contains("browsingContext.navigate"))
        #expect(await inspector.status().version == "999.0")
    }

    private func opened(_ transport: ScriptedTransport, _ counter: ShutdownCounter = ShutdownCounter())
        async throws -> FirefoxInspector
    {
        let inspector = makeInspector(transport, counter)
        _ = try await inspector.open(url: "https://example.com/", allowLocalAddresses: false)
        return inspector
    }

    private func consoleEntry(_ text: String) -> BiDiEvent {
        BiDiEvent(method: "log.entryAdded", params: .object([
            "type": .string("console"), "level": .string("info"), "text": .string(text),
            "timestamp": .int(1), "source": .object(["context": .string("tab-1")]),
        ]))
    }

    @Test("Two page loads arriving together start one browser, not two")
    func singleStart() async throws {
        let transport = ScriptedTransport()
        let inspector = makeInspector(transport, ShutdownCounter())

        async let first = inspector.open(url: "https://example.com/a", allowLocalAddresses: false)
        async let second = inspector.open(url: "https://example.com/b", allowLocalAddresses: false)
        _ = try await (first, second)

        #expect(await transport.methods.filter { $0 == "session.new" }.count == 1)
    }

    @Test("Every tool but status and open refuses while no page is loaded, and starts nothing")
    func nothingStartsWithoutOpen() async {
        let started = ShutdownCounter()
        let inspector = FirefoxInspector(executable: "/fake/firefox") { _ in
            started.increment()
            return BrowserConnection(transport: ScriptedTransport(), shutDown: {})
        }
        await #expect(throws: InspectError.noPageLoaded) { try await inspector.elements(selector: "html") }
        await #expect(throws: InspectError.noPageLoaded) { try await inspector.consoleMessages() }
        await #expect(throws: InspectError.noPageLoaded) { try await inspector.networkRequests() }
        await #expect(throws: InspectError.noPageLoaded) { try await inspector.responseBody(requestID: "r1") }
        await #expect(throws: InspectError.noPageLoaded) { try await inspector.storage() }
        await #expect(throws: InspectError.noPageLoaded) { try await inspector.screenshot() }
        _ = await inspector.status()
        #expect(started.count == 0)
    }

    @Test("Opening a page forgets the previous page's console and network history")
    func openClearsHistory() async throws {
        let transport = ScriptedTransport()
        let inspector = try await opened(transport)

        await transport.emit(consoleEntry("old"))
        try await requestSeen("r1", on: transport, by: inspector)
        try await settle { try await !inspector.consoleMessages().entries.isEmpty }
        #expect(try await inspector.consoleMessages().entries.map(\.text) == ["old"])

        _ = try await inspector.open(url: "https://example.com/next", allowLocalAddresses: false)
        #expect(try await inspector.consoleMessages().entries.isEmpty)
        #expect(try await inspector.networkRequests().entries.isEmpty)
    }

    @Test("shutdown ends the session and stops the browser exactly once")
    func shutdownOnce() async throws {
        let transport = ScriptedTransport()
        let counter = ShutdownCounter()
        let inspector = try await opened(transport, counter)

        await inspector.shutdown()
        await inspector.shutdown()

        #expect(counter.count == 1)
        #expect(await transport.methods.contains("session.end"))
        let status = await inspector.status()
        #expect(status.isRunning == false && status.version == nil)
    }

    @Test("A shutdown that arrives while the browser is starting stops that browser")
    func shutdownDuringStartup() async throws {
        let transport = ScriptedTransport()
        await transport.delay("session.subscribe", by: .seconds(30))
        let counter = ShutdownCounter()
        let inspector = makeInspector(transport, counter)

        let load = Task { try await inspector.open(url: "https://example.com/", allowLocalAddresses: false) }
        try await settle { await transport.methods.contains("session.subscribe") }
        await inspector.shutdown()

        await #expect(throws: (any Error).self) { try await load.value }
        #expect(counter.count == 1)
        #expect(await inspector.status().isRunning == false)
    }

    @Test("A browser that went away is reported as not running, with no version")
    func lostBrowser() async throws {
        let transport = ScriptedTransport()
        let inspector = try await opened(transport)
        #expect(await inspector.status().version == "999.0")

        await transport.close()
        try await settle { await !inspector.status().isRunning }
        #expect(await inspector.status().version == nil)
        await #expect(throws: InspectError.noPageLoaded) { try await inspector.networkRequests() }
    }

    private func settle(_ condition: @Sendable () async throws -> Bool) async throws {
        for _ in 0..<200 {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("the awaited state was never reached")
    }

    private func requestSeen(_ id: String, on transport: ScriptedTransport, by inspector: FirefoxInspector)
        async throws
    {
        await transport.emit(BiDiEvent(method: "network.beforeRequestSent", params: .object([
            "context": .string("tab-1"),
            "request": .object(["request": .string(id), "url": .string("https://example.com/data.json"), "method": .string("GET")]),
        ])))
        try await settle { try await inspector.networkRequests().entries.contains { $0.id == id } }
    }

    @Test("A page load may take the page-load timeout; every other command is bounded by the command timeout")
    func pageLoadTimeout() async throws {
        let transport = ScriptedTransport()
        _ = try await opened(transport)

        let timeouts = await transport.timeouts
        #expect(timeouts["browsingContext.navigate"] == ToolCatalog.pageLoadTimeout)
        #expect(timeouts["script.callFunction"] == ToolCatalog.commandTimeout)
    }

    @Test("A page that does not finish loading is reported with the page-load timeout")
    func pageLoadTimedOut() async throws {
        let transport = ScriptedTransport()
        await transport.fail("browsingContext.navigate", with: TransportError.timedOut)
        let seconds = Int(ToolCatalog.pageLoadTimeout.components.seconds)
        await #expect(throws: InspectError.pageLoadTimedOut(seconds: seconds)) {
            try await makeInspector(transport, ShutdownCounter()).open(url: "https://example.com/", allowLocalAddresses: false)
        }
        #expect(InspectError.pageLoadTimedOut(seconds: seconds).message.hasPrefix(
            "The page did not finish loading within \(seconds) seconds."))
    }

    @Test("A command that times out is reported with the command timeout")
    func commandTimeoutReported() async throws {
        let transport = ScriptedTransport()
        let inspector = try await opened(transport)
        await transport.fail("browsingContext.captureScreenshot", with: TransportError.timedOut)
        let seconds = Int(ToolCatalog.commandTimeout.components.seconds)
        await #expect(throws: InspectError.commandTimedOut(seconds: seconds)) { try await inspector.screenshot() }
    }

    @Test("A browser that cannot be launched is reported as such, not as a lost browser")
    func launchFailure() async {
        let inspector = FirefoxInspector(executable: "/fake/firefox") { _ in
            throw CocoaError(.fileWriteNoPermission)
        }
        await #expect(throws: InspectError.firefoxLaunchFailed) { try await inspector.open(url: "https://example.com/", allowLocalAddresses: false) }
    }

    @Test("Firefox is asked to keep response bodies up to the stated size")
    func collectorSize() async throws {
        let transport = ScriptedTransport()
        _ = try await opened(transport)
        let parameters = await transport.parameters["network.addDataCollector"]
        #expect(parameters?.objectValue?["maxEncodedDataSize"]?.intValue == ToolCatalog.largestResponseBody)
    }

    @Test("A response body is returned as text, or as base64 when Firefox sends bytes")
    func responseBody() async throws {
        let transport = ScriptedTransport()
        let inspector = try await opened(transport)
        try await requestSeen("r1", on: transport, by: inspector)

        await transport.reply(to: "network.getData", with: .object([
            "bytes": .object(["type": .string("string"), "value": .string("{\"a\":1}")])
        ]))
        let first = try await inspector.responseBody(requestID: "r1")
        #expect(first.text == "{\"a\":1}" && !first.isBase64)
        #expect(first.method == "GET" && first.url == "https://example.com/data.json" && first.requestID == "r1")

        await transport.reply(to: "network.getData", with: .object([
            "bytes": .object(["type": .string("base64"), "value": .string("QUJD")])
        ]))
        let second = try await inspector.responseBody(requestID: "r1")
        #expect(second.text == "QUJD" && second.isBase64)
    }

    @Test("A request id that was never seen is refused without asking Firefox")
    func unknownRequest() async throws {
        let transport = ScriptedTransport()
        let inspector = try await opened(transport)
        await #expect(throws: InspectError.requestNotFound(id: "r9")) {
            try await inspector.responseBody(requestID: "r9")
        }
        #expect(await !transport.methods.contains("network.getData"))
    }

    @Test("A body Firefox never kept or has dropped (a redirect, a cached response, one over the size) is refused", arguments: ["no such network data", "unavailable network data"])
    func bodyUnavailable(_ code: String) async throws {
        let transport = ScriptedTransport()
        let inspector = try await opened(transport)
        try await requestSeen("r1", on: transport, by: inspector)
        await transport.fail("network.getData", with: BiDiError(code: code))
        await #expect(throws: InspectError.bodyUnavailable(id: "r1")) {
            try await inspector.responseBody(requestID: "r1")
        }
        #expect(
            InspectError.bodyUnavailable(id: "r1").message.contains(
                "not for redirects, cached responses or responses over \(ToolCatalog.largestResponseBody / 1_000_000) MB"))
    }

    @Test("When Firefox refused to keep bodies, reading one says so instead of blaming the request")
    func collectorRefused() async throws {
        let transport = ScriptedTransport()
        await transport.fail("network.addDataCollector", with: BiDiError(code: "unknown command"))
        let inspector = try await opened(transport)
        try await requestSeen("r1", on: transport, by: inspector)
        await #expect(throws: InspectError.bodiesNotCollected) { try await inspector.responseBody(requestID: "r1") }
    }

    @Test("An element is read with the largest size as the page function's ceiling, and one over it is refused")
    func elementCeiling() async throws {
        let transport = ScriptedTransport()
        let inspector = try await opened(transport)
        await transport.reply(to: "script.callFunction", with: ScriptedTransport.pageReturned(#"{"count":2,"html":"<p>a</p>"}"#))
        #expect(try await inspector.elements(selector: "p") == ElementsResult(matchCount: 2, html: "<p>a</p>"))
        let arguments = await transport.parameters["script.callFunction"]?.objectValue?["arguments"]?.arrayValue
        #expect(arguments?.last?.objectValue?["value"]?.intValue == ToolCatalog.largestElement)

        let size = ToolCatalog.largestElement + 1
        await transport.reply(to: "script.callFunction", with: ScriptedTransport.pageReturned(#"{"count":1,"tooLarge":\#(size)}"#))
        await #expect(throws: InspectError.elementTooLarge(size: size)) { try await inspector.elements(selector: "html") }
    }

    @Test("A selector the page cannot parse is refused as an argument")
    func invalidSelector() async throws {
        let transport = ScriptedTransport()
        let inspector = try await opened(transport)
        await transport.reply(to: "script.callFunction", with: ScriptedTransport.pageReturned(#"{"invalid":true}"#))
        await #expect(throws: InspectError.badArgument(name: "selector", reason: "it is not a valid CSS selector")) {
            try await inspector.elements(selector: "p[")
        }
    }

    @Test("Storage holds HttpOnly cookies from the browser, and a store the page refused is named, not shown as empty")
    func storage() async throws {
        let transport = ScriptedTransport()
        let inspector = try await opened(transport)
        await transport.reply(to: "storage.getCookies", with: .object(["cookies": .array([
            .object([
                "name": .string("sid"), "domain": .string("example.com"), "path": .string("/"),
                "value": .object(["type": .string("string"), "value": .string("fixture")]),
                "httpOnly": .bool(true), "secure": .bool(false),
            ])
        ])]))
        await transport.reply(to: "script.callFunction", with: ScriptedTransport.pageReturned(#"{"local":{"k":"v"},"session":null}"#))

        let snapshot = try await inspector.storage()
        #expect(snapshot.cookies == [CookieInfo(name: "sid", domain: "example.com", path: "/", value: "fixture", isHTTPOnly: true, isSecure: false)])
        #expect(snapshot.local == ["k": "v"])
        #expect(snapshot.unreadable == ["sessionStorage"])
    }

    private func blockedRequest(_ id: String, url: String, navigation: Bool = false) -> BiDiEvent {
        BiDiEvent(method: "network.beforeRequestSent", params: .object([
            "context": .string("tab-1"), "isBlocked": .bool(true),
            "navigation": navigation ? .string("nav-1") : .null, "redirectCount": .int(0),
            "request": .object(["request": .string(id), "url": .string(url), "method": .string("GET")]),
        ]))
    }

    private func firefoxGuard(_ answers: [String: [[UInt8]]] = ["example.com": [[93, 184, 216, 34]]]) -> AddressGuard {
        AddressGuard(resolve: { answers[$0] ?? [] })
    }

    private func guardedInspector(_ transport: ScriptedTransport) -> FirefoxInspector {
        FirefoxInspector(executable: "/fake/firefox", addressGuard: firefoxGuard()) { _ in
            BrowserConnection(transport: transport, shutDown: {})
        }
    }

    @Test("Every request is held back from the start: one intercept on the phase before a request is sent, for every address")
    func interceptRequested() async throws {
        let transport = ScriptedTransport()
        _ = try await opened(transport)
        let commands = await transport.commands("network.addIntercept")
        #expect(commands.count == 1)
        #expect(commands.first?.objectValue?["phases"]?.arrayValue == [.string("beforeRequestSent")])
        #expect(commands.first?.objectValue?["urlPatterns"] == nil)
    }

    @Test("A Firefox that cannot hold requests back is not used: nothing loads and the browser is stopped")
    func interceptionUnavailable() async {
        let transport = ScriptedTransport()
        await transport.fail("network.addIntercept", with: BiDiError(code: "unknown command"))
        let counter = ShutdownCounter()
        let inspector = makeInspector(transport, counter)
        await #expect(throws: InspectError.interceptionUnavailable) {
            try await inspector.open(url: "https://example.com/", allowLocalAddresses: false)
        }
        #expect(counter.count == 1)
        #expect(await !transport.methods.contains("browsingContext.navigate"))
    }

    @Test("A request to a private address is cancelled, a public one continues, and the cancelled one says why in the history")
    func subresourcesAreChecked() async throws {
        let transport = ScriptedTransport()
        let inspector = guardedInspector(transport)
        _ = try await inspector.open(url: "https://example.com/", allowLocalAddresses: false)

        await transport.emit(BiDiEvent(method: "network.beforeRequestSent", params: .object([
            "context": .string("tab-1"),
            "request": .object(["request": .string("a"), "url": .string("http://192.168.0.7/admin"), "method": .string("GET")]),
        ])))
        await transport.emit(blockedRequest("a", url: "http://192.168.0.7/admin"))
        await transport.emit(blockedRequest("b", url: "https://example.com/style.css"))
        try await settle {
            let failed = await transport.commands("network.failRequest").count
            let continued = await transport.commands("network.continueRequest").count
            return failed == 1 && continued == 1
        }

        #expect(await transport.commands("network.failRequest") == [.object(["request": .string("a")])])
        #expect(await transport.commands("network.continueRequest") == [.object(["request": .string("b")])])
        let entry = try await inspector.networkRequests().entries.first { $0.id == "a" }
        #expect(entry?.failure?.hasPrefix("cancelled by this server: 192.168.0.7 is a private network address") == true)
    }

    @Test("A name that resolves to a private address is cancelled, and one that resolves to a public one is not", arguments: [
        ("http://rebind.example.com/", true), ("http://mapped.example.com/", true), ("http://example.com/", false),
        ("file:///etc/hosts", true), ("ftp://example.com/", true), ("data:text/plain,hi", false),
        ("blob:https://example.com/1", false), ("ws://localhost:9222/", true), ("wss://example.com/socket", false),
    ])
    func resolvedNamesAreChecked(url: String, cancelled: Bool) async throws {
        let transport = ScriptedTransport()
        let answers: [String: [[UInt8]]] = [
            "example.com": [[93, 184, 216, 34]], "rebind.example.com": [[93, 184, 216, 34], [127, 0, 0, 1]],
            "mapped.example.com": [[0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 255, 255, 10, 0, 0, 5]],
        ]
        let inspector = FirefoxInspector(executable: "/fake/firefox", addressGuard: firefoxGuard(answers)) { _ in
            BrowserConnection(transport: transport, shutDown: {})
        }
        _ = try await inspector.open(url: "https://example.com/", allowLocalAddresses: false)
        await transport.emit(blockedRequest("x", url: url))
        let method = cancelled ? "network.failRequest" : "network.continueRequest"
        try await settle { await transport.commands(method).count == 1 }
        let other = cancelled ? "network.continueRequest" : "network.failRequest"
        #expect(await transport.commands(other).isEmpty)
    }

    @Test("When the person asked for a local page nothing is cancelled, and the next page is checked again")
    func localPagesAreAllowedOnRequest() async throws {
        let transport = ScriptedTransport()
        let inspector = guardedInspector(transport)
        _ = try await inspector.open(url: "http://localhost:3000/", allowLocalAddresses: true)
        await transport.emit(blockedRequest("a", url: "http://127.0.0.1:3000/app.js"))
        try await settle { await transport.commands("network.continueRequest").count == 1 }
        #expect(await transport.commands("network.failRequest").isEmpty)

        _ = try await inspector.open(url: "https://example.com/", allowLocalAddresses: false)
        await transport.emit(blockedRequest("b", url: "http://127.0.0.1:3000/app.js"))
        try await settle { await transport.commands("network.failRequest").count == 1 }
    }

    @Test("A page load that leads to a private address fails as a refusal naming the host, not as a network error")
    func redirectIsRefused() async throws {
        let transport = ScriptedTransport()
        let inspector = guardedInspector(transport)
        await transport.fail("browsingContext.navigate", with: BiDiError(code: "unknown error", message: "NS_ERROR_ABORT"))
        await transport.run(before: "browsingContext.navigate") { [self] in
            await transport.emit(blockedRequest("n", url: "http://169.254.169.254/latest/meta-data/", navigation: true))
            try? await settle { await transport.commands("network.failRequest").count == 1 }
        }
        await #expect(throws: InspectError.redirectRefused(host: "169.254.169.254", reason: "a link-local or cloud-metadata address (169.254.0.0/16)")) {
            try await inspector.open(url: "https://example.com/", allowLocalAddresses: false)
        }
        #expect(await inspector.loadedPage() == PageInfo(url: "https://example.com/", title: ""))
    }

    @Test("The page that was loaded is named after a load, and forgotten when the browser goes")
    func loadedPageIsKept() async throws {
        let transport = ScriptedTransport()
        let inspector = try await opened(transport)
        #expect(await inspector.loadedPage() == PageInfo(url: "https://example.com/", title: "Fixture page"))
        await inspector.shutdown()
        #expect(await inspector.loadedPage() == nil)
    }
}
