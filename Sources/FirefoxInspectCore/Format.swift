import Foundation

struct Format {
    static func clip(_ text: String, to width: Int) -> String {
        guard text.count > width else { return text }
        return String(text.prefix(width)) + "…"
    }

    func status(_ status: BrowserStatus) -> String {
        """
        Firefox: \(status.executableExists ? "found" : "NOT FOUND") at \(ToolStandard.echo(status.executablePath))
        Browser: \(status.isRunning ? "running" : "not started (starts on the first firefox_open_url)")\
        \(status.version.map { "\nVersion: \(ToolStandard.echo($0))" } ?? "")
        """
    }

    func opened(_ page: PageInfo) -> String {
        let clippedTitle = page.title.count > ToolCatalog.titleWidth
        let title = clippedTitle ? String(page.title.prefix(ToolCatalog.titleWidth)) + "…" : page.title
        let notice = clippedTitle
            ? [Notice.clipped(field: "Title", width: ToolCatalog.titleWidth, tool: ToolCatalog.elementsName)]
            : []
        let urlNotice = page.url.count > ToolCatalog.largestURLWidth
            ? [Notice.clipped(field: "URL", width: ToolCatalog.largestURLWidth, tool: "\(ToolCatalog.networkName) (argument index)")]
            : []
        return ToolStandard.withNotices(
            notice + urlNotice + [ToolCatalog.untrustedContentNotice],
            "Loaded \(Self.clip(page.url, to: ToolCatalog.largestURLWidth))\nTitle: \(title)")
    }

    func elements(
        _ result: ElementsResult, selector: String, page: String, characterOffset: Int,
        maxCharacters: Int, notices: [String]
    ) -> String {
        guard result.matchCount > 0 else {
            return ToolStandard.withNotices(
                notices, "No element of \(page) matches '\(ToolStandard.echo(selector))'.")
        }
        let matches =
            result.matchCount == 1
            ? "1 match for '\(ToolStandard.echo(selector))' in \(page); it is below:"
            : "\(result.matchCount) matches for '\(ToolStandard.echo(selector))' in \(page); the first is below (narrow the selector to reach another):"
        return ToolStandard.fitting(maxCharacters) { size in
            let window = ToolStandard.window(
                of: result.html, characterOffset: characterOffset, maxCharacters: size)
            return ToolStandard.withNotices(
                notices + [window.notice].compactMap { $0 }, matches + "\n\n" + window.text)
        }
    }

    func body(
        _ body: ResponseBody, page: String, characterOffset: Int, maxCharacters: Int,
        notices: [String]
    ) -> String {
        let encoding = body.isBase64 ? ["Binary body, base64-encoded."] : []
        let heading =
            "Body of \(Self.clip(body.method, to: ToolCatalog.keywordWidth)) \(Self.clip(body.url, to: ToolCatalog.urlWidth)) (request \(Self.clip(body.requestID, to: ToolCatalog.nameWidth))) on \(page):"
        return ToolStandard.fitting(maxCharacters) { size in
            let window = ToolStandard.window(
                of: body.text, characterOffset: characterOffset, maxCharacters: size)
            return ToolStandard.withNotices(
                notices + encoding + [window.notice].compactMap { $0 }, heading + "\n\n" + window.text)
        }
    }

    private func paged<Row>(
        _ rows: [Row], limit: Int, offset: Int, things: String, notices: [String], reader: String,
        clipped: (Row) -> [(field: String, width: Int)], extraNotices: ([Row]) -> [String] = { _ in [] },
        render: ([Row], Int) -> String
    ) -> String {
        ToolStandard.fitting(limit) { size in
            let page = Array(rows.dropFirst(offset).prefix(size))
            var all = notices
            var seen: [String] = []
            for entry in page.flatMap(clipped) where !seen.contains(entry.field) {
                seen.append(entry.field)
                all.append(Notice.clipped(field: entry.field, width: entry.width, tool: reader))
            }
            all += extraNotices(page)
            if let position = Notice.page(offset: offset, count: page.count, total: rows.count, things: things) {
                all.append(position)
            }
            return ToolStandard.withNotices(all, render(page, offset))
        }
    }

    private func whole(
        _ text: String, heading: String, characterOffset: Int, maxCharacters: Int, notices: [String]
    ) -> String {
        ToolStandard.fitting(maxCharacters) { size in
            let window = ToolStandard.window(of: text, characterOffset: characterOffset, maxCharacters: size)
            return ToolStandard.withNotices(
                notices + [window.notice].compactMap { $0 }, heading + "\n\n" + window.text)
        }
    }

    private static func time(_ date: Date) -> String {
        date.formatted(.dateTime.hour().minute().second())
    }

    func console(
        _ rows: [ConsoleEntry], total: Int, dropped: Int, page: String, limit: Int, offset: Int,
        notices: [String]
    ) -> String {
        let droppedNotice =
            dropped > 0
            ? [
                "The oldest \(dropped) console messages were dropped because the history of "
                    + "\(EventBuffer.consoleCapacity) was full; the rows below start after them."
            ] : []
        return paged(
            rows, limit: limit, offset: offset, things: "console messages", notices: notices + droppedNotice,
            reader: "\(ToolCatalog.consoleName) (argument index)",
            clipped: { entry in
                (entry.text.count > ToolCatalog.consoleTextWidth ? [("Text", ToolCatalog.consoleTextWidth)] : [])
                    + (entry.level.count > ToolCatalog.keywordWidth ? [("Level", ToolCatalog.keywordWidth)] : [])
            }
        ) { shown, first in
            guard !shown.isEmpty else {
                return total == 0
                    ? "No console messages from \(page). Output written before the page started loading is not kept." : ""
            }
            let lines = shown.enumerated().map { position, entry in
                let origin = entry.source == "javascript" ? " (uncaught)" : ""
                return "\(first + position + 1). [\(Self.clip(entry.level, to: ToolCatalog.keywordWidth))]\(origin) \(Self.time(entry.timestamp)) \(Self.clip(entry.text, to: ToolCatalog.consoleTextWidth))"
            }
            return "Console messages of \(page), oldest first:\n" + lines.joined(separator: "\n")
        }
    }

    func consoleEntry(
        _ entry: ConsoleEntry, number: Int, total: Int, page: String, characterOffset: Int, maxCharacters: Int,
        notices: [String]
    ) -> String {
        let origin = entry.source == "javascript" ? ", uncaught JavaScript error" : ""
        return whole(
            entry.text,
            heading: "Console message \(number) of \(total) of \(page): level \(entry.level)\(origin), written at \(Self.time(entry.timestamp)):",
            characterOffset: characterOffset, maxCharacters: maxCharacters, notices: notices)
    }

    private func requestLine(_ entry: NetworkEntry) -> String {
        if let failure = entry.failure { return "FAILED (\(failure))" }
        if let status = entry.status { return "\(status)" }
        return "pending"
    }

    func network(
        _ rows: [NetworkEntry], total: Int, dropped: Int, page label: String, limit: Int,
        offset: Int, includeHeaders: Bool, notices: [String]
    ) -> String {
        let droppedNotice =
            dropped > 0
            ? [
                "The oldest \(dropped) requests were dropped because the history of "
                    + "\(EventBuffer.networkCapacity) was full; the rows below start after them."
            ] : []
        return paged(
            rows, limit: limit, offset: offset, things: "requests", notices: notices + droppedNotice,
            reader: "\(ToolCatalog.networkName) (argument index)",
            clipped: { entry in
                var fields: [(field: String, width: Int)] = []
                if entry.url.count > ToolCatalog.urlWidth { fields.append(("URL", ToolCatalog.urlWidth)) }
                if entry.id.count > ToolCatalog.nameWidth { fields.append(("Id", ToolCatalog.nameWidth)) }
                if (entry.mimeType?.count ?? 0) > ToolCatalog.nameWidth { fields.append(("Content type", ToolCatalog.nameWidth)) }
                if (entry.failure?.count ?? 0) > ToolCatalog.nameWidth { fields.append(("Failure text", ToolCatalog.nameWidth)) }
                if entry.method.count > ToolCatalog.keywordWidth { fields.append(("Method", ToolCatalog.keywordWidth)) }
                if includeHeaders {
                    let headers = entry.requestHeaders + entry.responseHeaders
                    if headers.contains(where: { $0.name.count > ToolCatalog.nameWidth }) { fields.append(("Header name", ToolCatalog.nameWidth)) }
                    if headers.contains(where: { $0.value.count > ToolCatalog.headerValueWidth }) { fields.append(("Header value", ToolCatalog.headerValueWidth)) }
                }
                return fields
            },
            extraNotices: { shown in
                guard includeHeaders,
                    shown.contains(where: {
                        $0.requestHeaders.count > ToolCatalog.headersPerDirection
                            || $0.responseHeaders.count > ToolCatalog.headersPerDirection
                    })
                else { return [] }
                return [
                    "Headers are cut to \(ToolCatalog.headersPerDirection) in each direction in each row. Read one request in full with \(ToolCatalog.networkName) (argument index)."
                ]
            }
        ) { shown, first in
            guard !shown.isEmpty else { return total == 0 ? "No requests from \(label)." : "" }
            let lines = shown.enumerated().map { position, entry -> String in
                var line = "\(first + position + 1). \(Self.clip(entry.id, to: ToolCatalog.nameWidth))  \(Self.clip(entry.method, to: ToolCatalog.keywordWidth))  "
                if let failure = entry.failure {
                    line += "FAILED (\(Self.clip(failure, to: ToolCatalog.nameWidth)))"
                } else if let status = entry.status {
                    line += "\(status)"
                } else {
                    line += "pending"
                }
                if let type = entry.mimeType, !type.isEmpty { line += "  \(Self.clip(type, to: ToolCatalog.nameWidth))" }
                if let bytes = entry.bytes { line += "  \(bytes) B" }
                if let ms = entry.durationMilliseconds { line += "  \(ms) ms" }
                line += "  \(entry.url.isEmpty ? "(no URL reported)" : Self.clip(entry.url, to: ToolCatalog.urlWidth))"
                if includeHeaders {
                    line += headerBlock("request", entry.requestHeaders)
                    line += headerBlock("response", entry.responseHeaders)
                }
                return line
            }
            return "Requests of \(label), in the order they started:\n" + lines.joined(separator: "\n")
        }
    }

    func networkEntry(
        _ entry: NetworkEntry, number: Int, total: Int, page: String, characterOffset: Int, maxCharacters: Int,
        notices: [String]
    ) -> String {
        var lines = [
            "Id: \(entry.id)", "Method: \(entry.method)", "Status: \(requestLine(entry))",
            "Content type: \(entry.mimeType ?? "not reported")",
            "Size: \(entry.bytes.map { "\($0) B" } ?? "not reported")",
            "Duration: \(entry.durationMilliseconds.map { "\($0) ms" } ?? "not reported")",
            "URL: \(entry.url.isEmpty ? "(no URL reported)" : entry.url)",
        ]
        for (label, headers) in [("Request", entry.requestHeaders), ("Response", entry.responseHeaders)] {
            lines.append("\(label) headers (\(headers.count)):")
            lines += headers.map { "  \($0.name): \($0.value)" }
        }
        return whole(
            lines.joined(separator: "\n"), heading: "Request \(number) of \(total) of \(page):",
            characterOffset: characterOffset, maxCharacters: maxCharacters, notices: notices)
    }

    private func headerBlock(_ label: String, _ headers: [HTTPHeader]) -> String {
        guard !headers.isEmpty else { return "" }
        let shown = headers.prefix(ToolCatalog.headersPerDirection)
        let lines = shown.map {
            "      \(Self.clip($0.name, to: ToolCatalog.nameWidth)): \(Self.clip($0.value, to: ToolCatalog.headerValueWidth))"
        }
        return "\n    \(label) headers:\n" + lines.joined(separator: "\n")
    }

    enum StorageRow {
        case cookie(CookieInfo)
        case local(key: String, value: String)
        case session(key: String, value: String)
    }

    static func storageRows(_ snapshot: StorageSnapshot) -> [StorageRow] {
        let cookies = snapshot.cookies.sorted {
            ($0.domain, $0.path, $0.name, $0.value) < ($1.domain, $1.path, $1.name, $1.value)
        }
        return cookies.map(StorageRow.cookie)
            + snapshot.local.sorted { $0.key < $1.key }.map { StorageRow.local(key: $0.key, value: $0.value) }
            + snapshot.session.sorted { $0.key < $1.key }.map { StorageRow.session(key: $0.key, value: $0.value) }
    }

    func storageEntry(
        _ row: StorageRow, number: Int, total: Int, page: String, characterOffset: Int, maxCharacters: Int,
        notices: [String]
    ) -> String {
        let text: String
        switch row {
        case .cookie(let cookie):
            let flags = [cookie.isHTTPOnly ? "HttpOnly" : nil, cookie.isSecure ? "Secure" : nil].compactMap { $0 }
            text = "Cookie: \(cookie.name)\nDomain: \(cookie.domain)\nPath: \(cookie.path)\nFlags: \(flags.isEmpty ? "none" : flags.joined(separator: ", "))\nValue: \(cookie.value)"
        case .local(let key, let value):
            text = "localStorage key: \(key)\nValue: \(value)"
        case .session(let key, let value):
            text = "sessionStorage key: \(key)\nValue: \(value)"
        }
        return whole(
            text, heading: "Storage entry \(number) of \(total) of \(page):", characterOffset: characterOffset,
            maxCharacters: maxCharacters, notices: notices)
    }

    func storage(_ snapshot: StorageSnapshot, page label: String, limit: Int, offset: Int, notices: [String]) -> String {
        let rows = Self.storageRows(snapshot)
        let sections = [
            "Cookies": snapshot.cookies.count, "localStorage": snapshot.local.count,
            "sessionStorage": snapshot.session.count,
        ]
        let unreadable = snapshot.unreadable.map { "The page did not let \($0) be read, so its entries are not listed." }
        return paged(
            rows, limit: limit, offset: offset, things: "storage entries", notices: notices + unreadable,
            reader: "\(ToolCatalog.storageName) (argument index)",
            clipped: { row in
                switch row {
                case .cookie(let cookie):
                    return (cookie.name.count > ToolCatalog.nameWidth ? [("Name", ToolCatalog.nameWidth)] : [])
                        + (cookie.value.count > ToolCatalog.storageValueWidth ? [("Value", ToolCatalog.storageValueWidth)] : [])
                        + (cookie.domain.count > ToolCatalog.nameWidth ? [("Domain", ToolCatalog.nameWidth)] : [])
                        + (cookie.path.count > ToolCatalog.nameWidth ? [("Path", ToolCatalog.nameWidth)] : [])
                case .local(let key, let value), .session(let key, let value):
                    return (key.count > ToolCatalog.nameWidth ? [("Name", ToolCatalog.nameWidth)] : [])
                        + (value.count > ToolCatalog.storageValueWidth ? [("Value", ToolCatalog.storageValueWidth)] : [])
                }
            }
        ) { page, first in
            guard !rows.isEmpty else { return "No cookies, localStorage or sessionStorage entries for \(label)." }
            var lines: [String] = ["Storage of \(label):"]
            var current = ""
            for (position, row) in page.enumerated() {
                let (section, line): (String, String)
                let number = first + position + 1
                switch row {
                case .cookie(let cookie):
                    let flags = (cookie.isHTTPOnly ? ", HttpOnly" : "") + (cookie.isSecure ? ", Secure" : "")
                    section = "Cookies"
                    line =
                        "  \(number). \(Self.clip(cookie.name, to: ToolCatalog.nameWidth))=\(Self.clip(cookie.value, to: ToolCatalog.storageValueWidth))"
                        + "  [\(Self.clip(cookie.domain, to: ToolCatalog.nameWidth))\(Self.clip(cookie.path, to: ToolCatalog.nameWidth))\(flags)]"
                case .local(let key, let value):
                    section = "localStorage"
                    line = "  \(number). \(Self.clip(key, to: ToolCatalog.nameWidth))=\(Self.clip(value, to: ToolCatalog.storageValueWidth))"
                case .session(let key, let value):
                    section = "sessionStorage"
                    line = "  \(number). \(Self.clip(key, to: ToolCatalog.nameWidth))=\(Self.clip(value, to: ToolCatalog.storageValueWidth))"
                }
                if section != current {
                    current = section
                    lines.append("\(section) (\(sections[section] ?? 0)):")
                }
                lines.append(line)
            }
            return lines.joined(separator: "\n")
        }
    }
}
