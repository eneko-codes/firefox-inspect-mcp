import Foundation

struct BrowserConnection: Sendable {
    var transport: any BiDiTransport
    var shutDown: @Sendable () -> Void
}

public actor FirefoxInspector: BrowserInspector {
    private let executable: String
    private let connect: @Sendable (String) async throws -> BrowserConnection

    private var connection: BrowserConnection?
    private var startup: Task<BrowserConnection, Error>?
    private var context: String?
    private var version: String?
    private var collectsBodies = false
    private var buffer = EventBuffer()
    private var loaded: PageInfo?
    private var allowsLocalAddresses = false
    private var refusedNavigation: AddressRefusal?
    private var verdicts: [String: AddressRefusal?] = [:]
    private let addressGuard: AddressGuard

    public init(executable: String, addressGuard: AddressGuard = AddressGuard()) {
        self.executable = executable
        self.connect = Self.launchFirefox
        self.addressGuard = addressGuard
    }

    init(
        executable: String, addressGuard: AddressGuard = AddressGuard(),
        connect: @escaping @Sendable (String) async throws -> BrowserConnection
    ) {
        self.executable = executable
        self.connect = connect
        self.addressGuard = addressGuard
    }

    private static let launchFirefox: @Sendable (String) async throws -> BrowserConnection = {
        executable in
        let (process, endpoint) = try await FirefoxProcess.launch(executable: executable)
        let transport = WebSocketTransport(url: endpoint.appendingPathComponent("session"))
        await transport.start()
        return BrowserConnection(transport: transport, shutDown: { process.stop() })
    }

    public func status() -> BrowserStatus {
        BrowserStatus(
            executablePath: executable,
            executableExists: FileManager.default.isExecutableFile(atPath: executable),
            isRunning: connection != nil, version: version)
    }

    public func shutdown() async {
        if let startup {
            startup.cancel()
            _ = try? await startup.value
            self.startup = nil
        }
        version = nil
        collectsBodies = false
        context = nil
        loaded = nil
        guard let connection else { return }
        self.connection = nil
        _ = try? await connection.transport.send("session.end", .object([:]))
        await connection.transport.close()
        connection.shutDown()
    }

    private func loaded() async throws -> BrowserConnection {
        if let connection { return connection }
        if let startup { return try await startup.value }
        throw InspectError.noPageLoaded
    }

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

            do {
                _ = try await started.transport.send(
                    "network.addIntercept", .object(["phases": .array([.string("beforeRequestSent")])]))
            } catch {
                throw InspectError.interceptionUnavailable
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
            for await event in events { await self?.record(event, on: started.transport) }
            await self?.connectionEnded()
        }
        return started
    }

    private func record(_ event: BiDiEvent, on transport: any BiDiTransport) {
        buffer.apply(event, context: context)
        guard event.method == "network.beforeRequestSent",
            let parameters = event.params.objectValue, parameters["isBlocked"]?.boolValue == true,
            let request = parameters["request"]?.objectValue,
            let identifier = request["request"]?.stringValue
        else { return }
        let url = request["url"]?.stringValue ?? ""
        let isNavigation =
            parameters["context"]?.stringValue == context && !(parameters["navigation"]?.isNull ?? true)
        Task { await self.decide(identifier, url: url, isNavigation: isNavigation, on: transport) }
    }

    private func decide(
        _ identifier: String, url: String, isNavigation: Bool, on transport: any BiDiTransport
    ) async {
        let refusal = allowsLocalAddresses ? nil : await refusalForRequest(to: url)
        guard let refusal else {
            _ = try? await transport.send("network.continueRequest", .object(["request": .string(identifier)]))
            return
        }
        buffer.markBlocked(identifier, reason: "\(refusal.host) is \(refusal.reason)")
        if isNavigation { refusedNavigation = refusal }
        _ = try? await transport.send("network.failRequest", .object(["request": .string(identifier)]))
    }

    private func refusalForRequest(to url: String) async -> AddressRefusal? {
        let scheme = url.prefix { $0 != ":" }.lowercased()
        switch scheme {
        case "http", "https", "ws", "wss":
            guard let host = AddressGuard.host(inURL: url) else {
                return await addressGuard.refusal(forURL: url)
            }
            if let known = verdicts[host] { return known }
            let verdict = await addressGuard.refusal(forURL: url)
            verdicts[host] = verdict
            return verdict
        case "file", "ftp":
            return AddressRefusal(host: "\(scheme):", reason: "a scheme this server does not allow")
        default:
            return nil
        }
    }

    private func connectionEnded() {
        guard let lost = connection else { return }
        connection = nil
        context = nil
        version = nil
        collectsBodies = false
        loaded = nil
        lost.shutDown()
    }

    private static func translate(_ error: Error, otherwise: InspectError = .browserLost) -> Error {
        switch error {
        case let error as InspectError: return error
        case let error as BiDiError: return InspectError.commandFailed(code: error.code)
        case TransportError.timedOut:
            return InspectError.commandTimedOut(seconds: Int(ToolCatalog.commandTimeout.components.seconds))
        default: return otherwise
        }
    }

    public func loadedPage() -> PageInfo? { loaded }

    public func open(url: String, allowLocalAddresses: Bool) async throws -> PageInfo {
        let connection = try await ready()
        let context = try currentContext()
        buffer.clear()
        allowsLocalAddresses = allowLocalAddresses
        refusedNavigation = nil
        verdicts = [:]
        loaded = PageInfo(url: url, title: "")
        do {
            _ = try await connection.transport.send(
                "browsingContext.navigate",
                .object([
                    "context": .string(context), "url": .string(url), "wait": .string("complete"),
                ]), timeout: ToolCatalog.pageLoadTimeout)
        } catch let error as BiDiError {
            try throwIfRefused()
            throw InspectError.navigationFailed(code: error.firefoxErrorToken ?? error.code)
        } catch TransportError.timedOut {
            throw InspectError.pageLoadTimedOut(seconds: Int(ToolCatalog.pageLoadTimeout.components.seconds))
        } catch {
            throw Self.translate(error)
        }
        try throwIfRefused()
        let page = try await pageInfo()
        loaded = page
        return page
    }

    private func throwIfRefused() throws {
        if let refusal = refusedNavigation {
            throw InspectError.redirectRefused(host: refusal.host, reason: refusal.reason)
        }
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

    public func consoleMessages() async throws -> ConsoleHistory {
        _ = try await loaded()
        return ConsoleHistory(entries: buffer.console, dropped: buffer.droppedConsole)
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
        let request = buffer.network.first { $0.id == requestID }
        return ResponseBody(
            text: text, isBase64: bytes["type"]?.stringValue == "base64",
            method: request?.method ?? "GET", url: request?.url ?? "", requestID: requestID)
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
