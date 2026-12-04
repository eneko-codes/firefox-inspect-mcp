import Foundation

/// A connected browser: the BiDi wire plus how to shut the process behind it down.
struct BrowserConnection: Sendable {
    var transport: any BiDiTransport
    var shutDown: @Sendable () -> Void
}

/// Drives one Firefox over WebDriver BiDi. Starts it on first use, from a throwaway
/// profile, and owns its whole lifetime.
public actor FirefoxInspector: BrowserInspector {
    private let executable: String
    private let connect: @Sendable (String) async throws -> BrowserConnection

    private var connection: BrowserConnection?
    private var startup: Task<BrowserConnection, Error>?
    private var context: String?
    private var version: String?
    /// Whether Firefox accepted the request to keep response bodies. Without it no body
    /// can be read, and `responseBody` says so instead of blaming the request.
    private var collectsBodies = false
    private var buffer = EventBuffer()

    public init(executable: String) {
        self.executable = executable
        self.connect = Self.launchFirefox
    }

    /// For the tests: supplies the connection instead of starting Firefox.
    init(
        executable: String,
        connect: @escaping @Sendable (String) async throws -> BrowserConnection
    ) {
        self.executable = executable
        self.connect = connect
    }

    private static let launchFirefox: @Sendable (String) async throws -> BrowserConnection = {
        executable in
        let (process, endpoint) = try await FirefoxProcess.launch(executable: executable)
        let transport = WebSocketTransport(url: endpoint.appendingPathComponent("session"))
        await transport.start()
        return BrowserConnection(transport: transport, shutDown: { process.stop() })
    }

    // MARK: Lifecycle

    public func status() -> BrowserStatus {
        BrowserStatus(
            executablePath: executable,
            executableExists: FileManager.default.isExecutableFile(atPath: executable),
            isRunning: connection != nil, version: version)
    }

    /// Ends the session and removes the profile. Safe to call more than once.
    public func shutdown() async {
        if let startup {
            startup.cancel()
            // A start that sees the cancellation stops its own browser and throws; one that
            // finished first has stored its connection, which is stopped below. Either way
            // its outcome is no longer anyone's concern.
            _ = try? await startup.value
            self.startup = nil
        }
        version = nil
        collectsBodies = false
        context = nil
        guard let connection else { return }
        self.connection = nil
        // Best effort: the process is stopped below whether or not Firefox answers.
        _ = try? await connection.transport.send("session.end", .object([:]))
        await connection.transport.close()
        connection.shutDown()
    }

    /// The browser for a tool that inspects the loaded page. Only `open` starts one, so
    /// with none running there is no page to inspect.
    private func loaded() async throws -> BrowserConnection {
        if let connection { return connection }
        if let startup { return try await startup.value }
        throw InspectError.noPageLoaded
    }

    /// One start at a time: two tool calls arriving together must not launch two browsers.
    private func ready() async throws -> BrowserConnection {
        if let connection { return connection }
        if let startup { return try await startup.value }

        let task = Task { try await self.begin() }
        startup = task
        defer { startup = nil }
        return try await task.value
    }

    private func begin() async throws -> BrowserConnection {
        let launchStart = ContinuousClock.now
        let started: BrowserConnection
        do {
            started = try await connect(executable)
        } catch {
            throw Self.translate(error, otherwise: .firefoxLaunchFailed)
        }
        do {
            let created = try await started.transport.send(
                "session.new", .object(["capabilities": .object([:])]))
            version = created.objectValue?["capabilities"]?.objectValue?["browserVersion"]?.stringValue

            _ = try await started.transport.send(
                "session.subscribe",
                .object([
                    "events": .array([
                        .string("log.entryAdded"), .string("network.beforeRequestSent"),
                        .string("network.responseCompleted"), .string("network.fetchError"),
                    ])
                ]))

            // Without a collector Firefox discards response bodies. A failure here only
            // costs firefox_get_network_response_body, so it does not stop the browser
            // from starting; that tool reports it.
            do {
                _ = try await started.transport.send(
                    "network.addDataCollector",
                    .object([
                        "dataTypes": .array([.string("response")]),
                        "maxEncodedDataSize": .int(ToolCatalog.largestResponseBody),
                    ]))
                collectsBodies = true
            } catch {
                collectsBodies = false
            }

            let tree = try await started.transport.send("browsingContext.getTree", .object([:]))
            guard
                let first = tree.objectValue?["contexts"]?.arrayValue?.first?.objectValue?["context"]?
                    .stringValue
            else { throw InspectError.browserLost }
            context = first
        } catch {
            await started.transport.close()
            started.shutDown()
            throw Self.translate(error)
        }

        // A shutdown that arrived during the start must not leave this browser running
        // with nothing left to stop it.
        if Task.isCancelled {
            await started.transport.close()
            started.shutDown()
            throw CancellationError()
        }

        Diagnostics.browserStarted(since: launchStart)
        connection = started
        buffer = EventBuffer()
        let events = started.transport.events
        Task { [weak self] in
            for await event in events { await self?.record(event) }
            await self?.connectionEnded()
        }
        return started
    }

    private func record(_ event: BiDiEvent) {
        buffer.apply(event, context: context)
    }

    /// The event stream finishes when the socket drops, i.e. Firefox died or was closed.
    private func connectionEnded() {
        guard let lost = connection else { return }
        connection = nil
        context = nil
        version = nil
        collectsBodies = false
        lost.shutDown()
    }

    /// `otherwise` is what an error from outside the browser's protocol means at that
    /// point: a lost browser once it runs, a failed launch while it starts.
    private static func translate(_ error: Error, otherwise: InspectError = .browserLost) -> Error {
        switch error {
        case let error as InspectError: return error
        case let error as BiDiError: return InspectError.commandFailed(code: error.code)
        case TransportError.timedOut:
            return InspectError.commandTimedOut(seconds: Int(ToolCatalog.commandTimeout.components.seconds))
        default: return otherwise
        }
    }

    // MARK: BrowserInspector

    public func open(url: String) async throws -> PageInfo {
        let connection = try await ready()
        let context = try currentContext()
        buffer.clear()
        do {
            _ = try await connection.transport.send(
                "browsingContext.navigate",
                .object([
                    "context": .string(context), "url": .string(url), "wait": .string("complete"),
                ]), timeout: ToolCatalog.pageLoadTimeout)
        } catch let error as BiDiError {
            throw InspectError.navigationFailed(code: error.firefoxErrorToken ?? error.code)
        } catch TransportError.timedOut {
            throw InspectError.pageLoadTimedOut(seconds: Int(ToolCatalog.pageLoadTimeout.components.seconds))
        } catch {
            throw Self.translate(error)
        }
        return try await pageInfo()
    }

    public func elements(selector: String) async throws -> ElementsResult {
        let reply = try await script(
            """
            (selector, ceiling) => {
              let nodes;
              try { nodes = document.querySelectorAll(selector); }
              catch (error) { return JSON.stringify({invalid: true}); }
              const html = nodes.length ? nodes[0].outerHTML : "";
              if (html.length > ceiling) {
                return JSON.stringify({count: nodes.length, tooLarge: html.length});
              }
              return JSON.stringify({count: nodes.length, html: html});
            }
            """, arguments: [.string(selector), .int(ToolCatalog.largestElement)])

        guard reply.objectValue?["invalid"]?.boolValue != true else {
            throw InspectError.badArgument(name: "selector", reason: "it is not a valid CSS selector")
        }
        if let size = reply.objectValue?["tooLarge"]?.intValue {
            throw InspectError.elementTooLarge(size: size)
        }
        return ElementsResult(
            matchCount: reply.objectValue?["count"]?.intValue ?? 0,
            html: reply.objectValue?["html"]?.stringValue ?? "")
    }

    public func consoleMessages(clear: Bool) async throws -> ConsoleHistory {
        _ = try await loaded()
        let history = ConsoleHistory(entries: buffer.console, dropped: buffer.droppedConsole)
        if clear { buffer.clearConsole() }
        return history
    }

    public func networkRequests() async throws -> NetworkHistory {
        _ = try await loaded()
        return NetworkHistory(entries: buffer.network, dropped: buffer.droppedNetwork)
    }

    public func responseBody(requestID: String) async throws -> ResponseBody {
        let connection = try await loaded()
        guard buffer.network.contains(where: { $0.id == requestID }) else {
            throw InspectError.requestNotFound(id: requestID)
        }
        guard collectsBodies else { throw InspectError.bodiesNotCollected }
        let reply: Value
        do {
            reply = try await connection.transport.send(
                "network.getData",
                .object(["request": .string(requestID), "dataType": .string("response")]))
        } catch let error as BiDiError {
            // The first: never collected (a redirect, a cached response, a body over the
            // size). The second: collected, then evicted to make room for newer ones.
            if ["no such network data", "unavailable network data"].contains(error.code) {
                throw InspectError.bodyUnavailable(id: requestID)
            }
            throw InspectError.commandFailed(code: error.code)
        } catch {
            throw Self.translate(error)
        }

        guard let bytes = reply.objectValue?["bytes"]?.objectValue,
            let text = bytes["value"]?.stringValue
        else { throw InspectError.commandFailed(code: "no response body data") }
        return ResponseBody(text: text, isBase64: bytes["type"]?.stringValue == "base64")
    }

    public func storage() async throws -> StorageSnapshot {
        let connection = try await loaded()
        let local = try await script(
            """
            () => {
              const dump = (name) => {
                const out = {};
                try {
                  const store = window[name];
                  for (let i = 0; i < store.length; i++) { out[store.key(i)] = store.getItem(store.key(i)); }
                  return out;
                } catch (error) { return null; }
              };
              return JSON.stringify({local: dump("localStorage"), session: dump("sessionStorage")});
            }
            """)

        // Through BiDi rather than document.cookie, so HttpOnly cookies are included.
        let cookies: Value
        do {
            cookies = try await connection.transport.send("storage.getCookies", .object([:]))
        } catch {
            throw Self.translate(error)
        }

        return StorageSnapshot(
            cookies: (cookies.objectValue?["cookies"]?.arrayValue ?? []).compactMap { item in
                guard let cookie = item.objectValue, let name = cookie["name"]?.stringValue else {
                    return nil
                }
                return CookieInfo(
                    name: name, domain: cookie["domain"]?.stringValue ?? "",
                    path: cookie["path"]?.stringValue ?? "/",
                    value: cookie["value"]?.objectValue?["value"]?.stringValue ?? "",
                    isHTTPOnly: cookie["httpOnly"]?.boolValue ?? false,
                    isSecure: cookie["secure"]?.boolValue ?? false)
            },
            local: Self.strings(local.objectValue?["local"]),
            session: Self.strings(local.objectValue?["session"]),
            unreadable: [("localStorage", "local"), ("sessionStorage", "session")]
                .filter { local.objectValue?[$0.1]?.isNull ?? true }.map(\.0))
    }

    public func screenshot() async throws -> String {
        let connection = try await loaded()
        let context = try currentContext()
        do {
            let reply = try await connection.transport.send(
                "browsingContext.captureScreenshot",
                .object(["context": .string(context)]))
            guard let data = reply.objectValue?["data"]?.stringValue else {
                throw InspectError.commandFailed(code: "no screenshot data")
            }
            return data
        } catch {
            throw Self.translate(error)
        }
    }

    // MARK: Helpers

    private func currentContext() throws -> String {
        guard let context else { throw InspectError.browserLost }
        return context
    }

    private func pageInfo() async throws -> PageInfo {
        let reply = try await script("() => JSON.stringify({url: location.href, title: document.title})")
        return PageInfo(
            url: reply.objectValue?["url"]?.stringValue ?? "",
            title: reply.objectValue?["title"]?.stringValue ?? "")
    }

    /// Calls a function in the page and parses the JSON string it returns. Functions go
    /// through `arguments` rather than string interpolation, so a selector can never
    /// become code.
    private func script(_ declaration: String, arguments: [Value] = []) async throws -> Value {
        let connection = try await loaded()
        let context = try currentContext()

        let reply: Value
        do {
            reply = try await connection.transport.send(
                "script.callFunction",
                .object([
                    "functionDeclaration": .string(declaration),
                    "awaitPromise": .bool(false),
                    "target": .object(["context": .string(context)]),
                    "arguments": .array(arguments.map(Self.remoteValue)),
                    "resultOwnership": .string("none"),
                ]))
        } catch {
            throw Self.translate(error)
        }

        let object = reply.objectValue
        if object?["type"]?.stringValue == "exception" {
            let detail = object?["exceptionDetails"]?.objectValue?["text"]?.stringValue ?? "exception"
            throw InspectError.pageScriptFailed(detail)
        }
        guard let json = object?["result"]?.objectValue?["value"]?.stringValue,
            let parsed = try? JSONDecoder().decode(Value.self, from: Data(json.utf8))
        else { throw InspectError.pageScriptFailed("the page returned no data") }
        return parsed
    }

    private static func remoteValue(_ value: Value) -> Value {
        switch value {
        case .string: return .object(["type": .string("string"), "value": value])
        case .int: return .object(["type": .string("number"), "value": value])
        default: return .object(["type": .string("undefined")])
        }
    }

    private static func strings(_ value: Value?) -> [String: String] {
        (value?.objectValue ?? [:]).compactMapValues { $0.stringValue }
    }
}
