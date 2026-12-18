import Foundation

enum PageLabel {
    static func host(of page: PageInfo) -> String? {
        AddressGuard.host(inURL: page.url)
    }

    static func object(_ page: PageInfo) -> TouchedObject {
        let host = host(of: page)
        let title = page.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return TouchedObject(name: title.isEmpty ? (host ?? "page") : title, identifier: host)
    }

    static func text(_ page: PageInfo) -> String {
        let title = page.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let shownTitle = title.isEmpty ? "untitled page" : Format.clip(title, to: ToolCatalog.nameWidth)
        guard let host = host(of: page) else { return shownTitle }
        return "\(shownTitle) (\(Format.clip(host, to: ToolCatalog.nameWidth)))"
    }
}

struct ToolReply {
    var blocks: [ToolOutput.Block]
    var objects: [TouchedObject]
    var count: Int?

    init(_ text: String, objects: [TouchedObject], count: Int? = nil) {
        self.blocks = [.text(text)]
        self.objects = objects
        self.count = count
    }

    init(blocks: [ToolOutput.Block], objects: [TouchedObject]) {
        self.blocks = blocks
        self.objects = objects
        self.count = nil
    }
}

public struct InspectTools: ToolHandler {
    private let inspector: any BrowserInspector
    private let addressGuard: AddressGuard
    private let timeout: Duration
    private let format = Format()

    public init(
        inspector: any BrowserInspector, addressGuard: AddressGuard = AddressGuard(),
        timeout: Duration = ToolCatalog.deadline
    ) {
        self.inspector = inspector
        self.addressGuard = addressGuard
        self.timeout = timeout
    }

    public func handle(_ parameters: ToolCall) async -> ToolOutput {
        let started = ContinuousClock.now
        let outcome = await Deadline.run(within: timeout) {
            do {
                return Result<ToolReply, any Error>.success(try await run(parameters))
            } catch {
                return .failure(error)
            }
        }
        switch outcome {
        case .success(let reply)?:
            return ToolOutput(content: reply.blocks, objects: reply.objects, count: reply.count)
        case .failure(let error)?:
            return await failure(error, tool: parameters.name, since: started)
        case nil:
            return await failure(
                InspectError.timedOut(seconds: Int(timeout.components.seconds), tool: parameters.name),
                tool: parameters.name, since: started)
        }
    }

    private func failure(_ error: any Error, tool: String, since started: ContinuousClock.Instant)
        async -> ToolOutput
    {
        Diagnostics.toolFailed(tool, error: error, since: started)
        let known = error as? InspectError
        let message = known?.message ?? InspectError.browserLost.message
        var objects: [TouchedObject] = []
        if let host = known?.host {
            objects = [TouchedObject(name: host, identifier: host)]
        } else if let page = await inspector.loadedPage() {
            objects = [PageLabel.object(page)]
        }
        return ToolOutput(failure: Diagnostics.kind(of: error), text: message, objects: objects)
    }

    private static func entry<Row>(_ number: Int, of rows: [Row], things: String) throws -> Row {
        guard number <= rows.count else {
            throw InspectError.badArgument(
                name: "index", reason: "there \(rows.count == 1 ? "is" : "are") \(rows.count) \(things) to number, and \(number) is past the end")
        }
        return rows[number - 1]
    }

    private func onPage(_ text: (String) -> String) async throws -> ToolReply {
        guard let page = await inspector.loadedPage() else { throw InspectError.noPageLoaded }
        return ToolReply(text(PageLabel.text(page)), objects: [PageLabel.object(page)])
    }

    private func run(_ parameters: ToolCall) async throws -> ToolReply {
        let arguments = Arguments(parameters.arguments)
        guard let allowed = ToolCatalog.argumentNames(of: parameters.name) else {
            throw InspectError.badArgument(
                name: "name",
                reason: "'\(ToolStandard.echo(parameters.name))' is not a tool of this server")
        }
        try arguments.refuseUnknown(allowed: allowed)

        switch parameters.name {
        case ToolCatalog.statusName:
            return ToolReply(format.status(await inspector.status()), objects: [])

        case ToolCatalog.openURLName:
            let url = try arguments.webURL("url")
            let allowLocal = try arguments.bool(ToolCatalog.localPageArgument)
            if !allowLocal, let refusal = await addressGuard.refusal(forURL: url) {
                throw InspectError.addressRefused(host: refusal.host, reason: refusal.reason)
            }
            let page = try await inspector.open(url: url, allowLocalAddresses: allowLocal)
            return ToolReply(format.opened(page), objects: [PageLabel.object(page)])

        case ToolCatalog.elementsName:
            let selector = try arguments.optionalString("selector") ?? "html"
            let window = try arguments.window()
            let result = try await inspector.elements(selector: selector)
            return try await onPage { label in
                format.elements(
                    result, selector: selector, page: label, characterOffset: window.characterOffset,
                    maxCharacters: window.maxCharacters, notices: arguments.notices)
            }

        case ToolCatalog.consoleName:
            let level = try arguments.optionalChoice("level", among: ToolCatalog.consoleLevels)
            let page = try arguments.page(
                defaultLimit: ToolCatalog.defaultConsoleLimit, limits: ToolCatalog.consoleLimitRange)
            let history = try await inspector.consoleMessages()
            let matching = level.map { wanted in history.entries.filter { $0.level == wanted } } ?? history.entries
            if let number = try arguments.entryNumber(listing: "console messages") {
                let entry = try Self.entry(number, of: matching, things: "console messages")
                let window = try arguments.window()
                return try await onPage { label in
                    format.consoleEntry(
                        entry, number: number, total: matching.count, page: label, characterOffset: window.characterOffset,
                        maxCharacters: window.maxCharacters, notices: arguments.notices)
                }
            }
            return try await onPage { label in
                format.console(
                    matching, total: matching.count, dropped: history.dropped, page: label,
                    limit: page.limit, offset: page.offset,
                    notices: arguments.notices + (level.map { ["Only messages of level \($0)."] } ?? []))
            }

        case ToolCatalog.networkName:
            let filter = try arguments.optionalString("url_contains")
            let includeHeaders = try arguments.bool("include_headers")
            let page = try arguments.page(
                defaultLimit: ToolCatalog.defaultNetworkLimit, limits: ToolCatalog.networkLimitRange)
            let history = try await inspector.networkRequests()
            let matching = filter.map { text in history.entries.filter { $0.url.contains(text) } } ?? history.entries
            if let number = try arguments.entryNumber(listing: "requests") {
                let entry = try Self.entry(number, of: matching, things: "requests")
                let window = try arguments.window()
                return try await onPage { label in
                    format.networkEntry(
                        entry, number: number, total: matching.count, page: label, characterOffset: window.characterOffset,
                        maxCharacters: window.maxCharacters, notices: arguments.notices)
                }
            }
            return try await onPage { label in
                format.network(
                    matching, total: matching.count, dropped: history.dropped, page: label,
                    limit: page.limit, offset: page.offset, includeHeaders: includeHeaders,
                    notices: arguments.notices
                        + (filter.map { ["Only requests whose URL contains \"\(ToolStandard.echo($0))\"."] } ?? []))
            }

        case ToolCatalog.bodyName:
            let requestID = try arguments.requiredString("request_id")
            let window = try arguments.window()
            let body = try await inspector.responseBody(requestID: requestID)
            guard let loaded = await inspector.loadedPage() else { throw InspectError.noPageLoaded }
            let host = AddressGuard.host(inURL: body.url) ?? "unknown host"
            return ToolReply(
                format.body(
                    body, page: PageLabel.text(loaded), characterOffset: window.characterOffset,
                    maxCharacters: window.maxCharacters, notices: arguments.notices),
                objects: [TouchedObject(name: "\(body.method) response from \(host)", identifier: requestID)])

        case ToolCatalog.storageName:
            let page = try arguments.page(
                defaultLimit: ToolCatalog.defaultStorageLimit, limits: ToolCatalog.storageLimitRange)
            let snapshot = try await inspector.storage()
            if let number = try arguments.entryNumber(listing: "storage entries") {
                let rows = Format.storageRows(snapshot)
                let row = try Self.entry(number, of: rows, things: "storage entries")
                let window = try arguments.window()
                return try await onPage { label in
                    format.storageEntry(
                        row, number: number, total: rows.count, page: label, characterOffset: window.characterOffset,
                        maxCharacters: window.maxCharacters, notices: arguments.notices)
                }
            }
            return try await onPage { label in
                format.storage(
                    snapshot, page: label, limit: page.limit, offset: page.offset,
                    notices: arguments.notices)
            }

        case ToolCatalog.screenshotName:
            let fitted = try ScreenshotFitter.fit(base64: try await inspector.screenshot())
            guard let loaded = await inspector.loadedPage() else { throw InspectError.noPageLoaded }
            var blocks: [ToolOutput.Block] = []
            if let change = fitted.adjustment {
                let format = fitted.mimeType == "image/png" ? "PNG" : "JPEG"
                let resized = change.from.width != change.to.width || change.from.height != change.to.height
                let image =
                    resized
                    ? "the image is \(change.to.width)×\(change.to.height) \(format), scaled down to fit "
                        + "\(ToolCatalog.largestScreenshotSide) pixels and \(ToolCatalog.largestScreenshotBytes) bytes."
                    : "the image is the same size, re-encoded as \(format) to fit \(ToolCatalog.largestScreenshotBytes) bytes."
                blocks.append(
                    .text(
                        "Screenshot of \(PageLabel.text(loaded)). The viewport was \(change.from.width)×\(change.from.height) pixels; "
                            + image))
            } else {
                blocks.append(.text("Screenshot of \(PageLabel.text(loaded))."))
            }
            blocks.append(.image(data: fitted.base64, mimeType: fitted.mimeType))
            return ToolReply(blocks: blocks, objects: [PageLabel.object(loaded)])

        default:
            throw InspectError.badArgument(
                name: "name",
                reason: "'\(ToolStandard.echo(parameters.name))' is not a tool of this server")
        }
    }
}
