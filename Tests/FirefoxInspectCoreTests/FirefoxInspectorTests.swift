import Foundation
import Testing

@testable import FirefoxInspectCore

/// Answers BiDi commands from a script and records what was asked. No socket, no browser.
actor ScriptedTransport: BiDiTransport {
    nonisolated let events: AsyncStream<BiDiEvent>
    private let sink: AsyncStream<BiDiEvent>.Continuation
    private(set) var methods: [String] = []
    private(set) var timeouts: [String: Duration] = [:]
    private(set) var parameters: [String: Value] = [:]
    var failures: [String: any Error] = [:]
    /// Commands that take this long to answer, unless the calling task is cancelled.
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

    /// The reply to `script.callFunction` when the page function returned `json`.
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
        if let delay = delays[method] { try? await Task.sleep(for: delay) }
        if let failure = failures[method] { throw failure }
        return replies[method] ?? .object([:])
    }

    func reply(to method: String, with value: Value) { replies[method] = value }
    func fail(_ method: String, with error: any Error) { failures[method] = error }
    func delay(_ method: String, by duration: Duration) { delays[method] = duration }
    func emit(_ event: BiDiEvent) { sink.yield(event) }
    func close() { sink.finish() }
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

        let page = try await inspector.open(url: "https://example.com/")

        #expect(page == PageInfo(url: "https://example.com/", title: "Fixture page"))
        let methods = await transport.methods
        #expect(methods.prefix(4) == ["session.new", "session.subscribe", "network.addDataCollector", "browsingContext.getTree"])
        #expect(methods.contains("browsingContext.navigate"))
        #expect(await inspector.status().version == "999.0")
    }

    /// An inspector whose browser has been started by loading a page, as only
    /// `firefox_open_url` does.
    private func opened(_ transport: ScriptedTransport, _ counter: ShutdownCounter = ShutdownCounter())
        async throws -> FirefoxInspector
    {
        let inspector = makeInspector(transport, counter)
        _ = try await inspector.open(url: "https://example.com/")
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

        async let first = inspector.open(url: "https://example.com/a")
        async let second = inspector.open(url: "https://example.com/b")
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
        await #expect(throws: InspectError.noPageLoaded) { try await inspector.consoleMessages(clear: false) }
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
        try await settle { try await !inspector.consoleMessages(clear: false).entries.isEmpty }
        #expect(try await inspector.consoleMessages(clear: false).entries.map(\.text) == ["old"])

        _ = try await inspector.open(url: "https://example.com/next")
        #expect(try await inspector.consoleMessages(clear: false).entries.isEmpty)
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

        let load = Task { try await inspector.open(url: "https://example.com/") }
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

    /// Waits until the inspector has recorded what was emitted, rather than for a fixed time.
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
            try await makeInspector(transport, ShutdownCounter()).open(url: "https://example.com/")
        }
        #expect(InspectError.pageLoadTimedOut(seconds: seconds).message.hasPrefix(
            "The page did not finish loading within \(seconds) seconds."))
    }

    @Test("A command that times out is reported with the command timeout")
    func commandTimeoutReported() async throws {
        let transport = ScriptedTransport()
        let inspector = try await opened(transport)
        // Not a BiDiError: the transport's own timeout, as WebSocketTransport throws it.
        await transport.fail("browsingContext.captureScreenshot", with: TransportError.timedOut)
        let seconds = Int(ToolCatalog.commandTimeout.components.seconds)
        await #expect(throws: InspectError.commandTimedOut(seconds: seconds)) { try await inspector.screenshot() }
    }

    @Test("A browser that cannot be launched is reported as such, not as a lost browser")
    func launchFailure() async {
        let inspector = FirefoxInspector(executable: "/fake/firefox") { _ in
            throw CocoaError(.fileWriteNoPermission)
        }
        await #expect(throws: InspectError.firefoxLaunchFailed) { try await inspector.open(url: "https://example.com/") }
    }

    @Test("clear=true empties the console history after it was read")
    func consoleClear() async throws {
        let transport = ScriptedTransport()
        let inspector = try await opened(transport)
        await transport.emit(consoleEntry("kept"))
        try await settle { try await !inspector.consoleMessages(clear: false).entries.isEmpty }

        #expect(try await inspector.consoleMessages(clear: true).entries.map(\.text) == ["kept"])
        #expect(try await inspector.consoleMessages(clear: false).entries.isEmpty)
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
        #expect(try await inspector.responseBody(requestID: "r1") == ResponseBody(text: "{\"a\":1}", isBase64: false))

        await transport.reply(to: "network.getData", with: .object([
            "bytes": .object(["type": .string("base64"), "value": .string("QUJD")])
        ]))
        #expect(try await inspector.responseBody(requestID: "r1") == ResponseBody(text: "QUJD", isBase64: true))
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
}
