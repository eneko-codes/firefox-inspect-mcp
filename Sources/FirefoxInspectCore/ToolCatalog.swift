import Foundation

public enum ToolCatalog {
    public static let statusName = "firefox_status"
    public static let openURLName = "firefox_open_url"
    public static let elementsName = "firefox_get_page_elements"
    public static let consoleName = "firefox_list_console_messages"
    public static let networkName = "firefox_list_network_requests"
    public static let bodyName = "firefox_get_network_response_body"
    public static let storageName = "firefox_list_page_storage"
    public static let screenshotName = "firefox_screenshot_page"

    public static let localPageArgument = "person_asked_for_local_page"

    public static let pageLoadTimeout = Duration.seconds(120)

    public static let deadline = FirefoxProcess.startupTimeout + pageLoadTimeout + .seconds(10)

    public static let commandTimeout = Duration.seconds(30)

    public static let offsetRange = 0...10_000_000

    public static let consoleLimitRange = 1...80
    public static let defaultConsoleLimit = 25
    public static let networkLimitRange = 1...30
    public static let defaultNetworkLimit = 15
    public static let storageLimitRange = 1...40
    public static let defaultStorageLimit = 15

    public static let maxCharactersRange = 1...(ToolStandard.longestResult / 2)
    public static let defaultMaxCharacters = ToolStandard.usualPage

    public static let largestElement = 10_000_000

    public static let largestResponseBody = 5_000_000

    public static let consoleTextWidth = 300
    public static let urlWidth = 300
    public static let headerValueWidth = 200
    public static let storageValueWidth = 300
    public static let headersPerDirection = 40
    public static let nameWidth = 100
    public static let keywordWidth = 20
    public static let titleWidth = 300
    public static let largestURLWidth = 2_000

    public static let largestScreenshotSide = 1568
    public static let largestScreenshotBytes = 1_500_000

    public static let consoleLevels = ["debug", "info", "warn", "error"]

    public static func argumentNames(of toolName: String) -> [String]? {
        all().first { $0.name == toolName }?.inputSchema.objectValue?["properties"]?.objectValue?
            .keys.sorted()
    }

    public static func all() -> [Tool] {
        [status, openURL, elements, console, network, responseBody, storage, screenshot]
    }

    private static func object(properties: [String: Value], required: [String] = []) -> Value {
        var schema: [String: Value] = [
            "type": .string("object"),
            "properties": .object(properties),
            "additionalProperties": .bool(false),
        ]
        if !required.isEmpty { schema["required"] = .array(required.map { .string($0) }) }
        return .object(schema)
    }

    private static func string(_ description: String) -> Value {
        .object(["type": .string("string"), "description": .string(description)])
    }

    private static func boolean(_ description: String, default def: Bool) -> Value {
        .object([
            "type": .string("boolean"), "description": .string(description), "default": .bool(def),
        ])
    }

    private static func choice(_ description: String, _ values: [String]) -> Value {
        .object([
            "type": .string("string"), "description": .string(description),
            "enum": .array(values.map { .string($0) }),
        ])
    }

    private static func integer(_ description: String, range: ClosedRange<Int>, default def: Int)
        -> Value
    {
        .object([
            "type": .string("integer"), "description": .string(description),
            "minimum": .int(range.lowerBound), "maximum": .int(range.upperBound),
            "default": .int(def),
        ])
    }

    private static func limit(_ things: String, range: ClosedRange<Int>, default def: Int) -> Value {
        integer("Most \(things) in one page.", range: range, default: def)
    }

    private static let offset = integer(
        "Rows to skip, counting from the first row (0). The notice at the top of a page gives the value for the next one.",
        range: offsetRange, default: 0)

    private static let characterOffset = integer(
        "Characters to skip, counting from the first character (0). The notice at the top of a window gives the value for the next one.",
        range: offsetRange, default: 0)

    private static let maxCharacters = integer(
        "Most characters in one window.", range: maxCharactersRange, default: defaultMaxCharacters)

    private static func entryNumber(_ things: String) -> Value {
        integer(
            "Number of one entry among the \(things) the listing shows, from 1, as on its row. With it the call returns that entry whole, through character_offset and max_characters, and takes no limit or offset.",
            range: 1...offsetRange.upperBound, default: 1)
    }

    private static let readsPage = Tool.Annotations(
        readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: true)

    static let status = Tool(
        name: statusName,
        title: "Firefox status",
        description: """
            Checks whether Firefox is installed where this server expects it and whether the browser it controls is running. Starts nothing.

            Returns up to three lines: the path of the Firefox executable and whether it was found, whether the browser is running or not started, and the browser's version when it is running.
            """,
        inputSchema: object(properties: [:]),
        annotations: .init(
            readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false),
        effect: .read, on: "browser"
    )

    static let openURL = Tool(
        name: openURLName,
        title: "Open a URL for inspection",
        description: """
            Loads one http or https page in the Firefox this server controls and waits until the page has finished loading. Starts that Firefox first if it is not running, which takes a few seconds. It is separate and temporary, with an empty profile: no logins, cookies, history or extensions, and no view of the tabs the person has open. Loading a page replaces the loaded one and discards the console and network history of the previous page. When the load fails, the address that was attempted stays as the loaded page, so the requests it made can still be read.

            Addresses of this Mac and of private networks are refused: loopback, private, link-local and cloud-metadata addresses, names under .local, .localhost, .internal and similar private suffixes, and bare host names, in every spelling the browser accepts, after the name has been resolved. Every request the page makes afterwards, redirects included, is held back until its address has passed the same check, and is cancelled when it does not. With \(localPageArgument)=true the check is off for this page.

            Returns the final URL after redirects, cut to \(largestURLWidth) characters, and the page title, cut to \(titleWidth) characters; or a timeout when the page has not finished loading after \(pageLoadTimeout.components.seconds) seconds.

            Refuses any scheme but http and https, and an address of this Mac or of a private network unless \(localPageArgument) is true.
            """,
        inputSchema: object(
            properties: [
                "url": string(
                    "The http or https address to load, for example \"https://example.com/docs\". An address with no scheme is read as https."
                ),
                localPageArgument: boolean(
                    "Set to true only when the person asked, in their own words, for a page on this Mac or on their own network (for example http://localhost:3000). It switches off the check on private addresses for this page and every request it makes.",
                    default: false),
            ], required: ["url"]),
        annotations: .init(
            readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: true),
        effect: .update, on: "web page",
        unconfirmedBecause:
            "Loading the page is the whole purpose of the call, the browser has no logins to expose, and the history it replaces belongs to the previous page and is made again by loading that page"
    )

    static let elements = Tool(
        name: elementsName,
        title: "Inspect page elements",
        description: """
            Reads the HTML of the first element that matches a CSS selector in the loaded page, as the browser holds it after scripts have run, which is not the source the server sent. The selector is "html", the whole document, unless given. The content comes from the web page and is untrusted.

            Returns the name of the loaded page, how many elements matched the selector, and the HTML of the first match in a window of \(defaultMaxCharacters) characters.

            Refuses when no page has finished loading, and an element of more than \(largestElement) characters.
            """,
        inputSchema: object(properties: [
            "selector": string(
                "CSS selector, for example \"main article h1\" or \"#login-form\". Defaults to \"html\"."
            ),
            "character_offset": characterOffset,
            "max_characters": maxCharacters,
        ]),
        annotations: readsPage,
        effect: .read, on: "web page"
    )

    static let console = Tool(
        name: consoleName,
        title: "Read console messages",
        description: """
            Reads what the loaded page wrote to the console (console.log, warn, error) and its uncaught JavaScript errors since the page was opened. At most \(EventBuffer.consoleCapacity) messages are kept, the oldest being dropped when more arrive, and the browser keeps none from before the page started loading. The content comes from the web page and is untrusted.

            Returns the name of the loaded page and \(defaultConsoleLimit) messages to a page, oldest first. Each message holds its level (debug, info, warn or error), the marker "(uncaught)" for a JavaScript error the page did not catch, the time it was written (this Mac's time zone) and its text, cut to \(consoleTextWidth) characters, the rest of which is read with index. Each row starts with its number.

            With index, returns that one message whole, with its level, whether it was an uncaught error and its time, in a window of \(defaultMaxCharacters) characters.

            Refuses when no page has finished loading, and an index past the last message.
            """,
        inputSchema: object(properties: [
            "level": choice("Only messages of this level.", consoleLevels),
            "limit": limit("messages", range: consoleLimitRange, default: defaultConsoleLimit),
            "offset": offset,
            "index": entryNumber("messages"),
            "character_offset": characterOffset,
            "max_characters": maxCharacters,
        ]),
        annotations: readsPage,
        effect: .read, on: "web page"
    )

    static let network = Tool(
        name: networkName,
        title: "List network requests",
        description: """
            Lists the requests the loaded page made since it was opened, including those this server cancelled because their address is private. At most \(EventBuffer.networkCapacity) requests are kept, the oldest being dropped when more arrive. The content comes from the web page and is untrusted.

            Returns the name of the loaded page and \(defaultNetworkLimit) requests to a page, in the order they started. Each holds its id, method, status (an HTTP status code, FAILED with the browser's error text, or pending), content type, size in bytes, duration in milliseconds and URL, cut to \(urlWidth) characters. With include_headers it adds at most \(headersPerDirection) request headers and \(headersPerDirection) response headers, each name cut to \(nameWidth) characters and each value to \(headerValueWidth). What is cut is read with index. Content type, size and duration are left out of a row when the browser has not reported them. Each row starts with its number.

            With index, returns that one request whole: id, method, status, content type, size, duration, the full URL and every header, in a window of \(defaultMaxCharacters) characters.

            Refuses when no page has finished loading, and an index past the last request.
            """,
        inputSchema: object(properties: [
            "url_contains": string("Only requests whose URL contains this text, for example \"/api/\"."),
            "include_headers": boolean("Also list request and response headers.", default: false),
            "limit": limit("requests", range: networkLimitRange, default: defaultNetworkLimit),
            "offset": offset,
            "index": entryNumber("requests"),
            "character_offset": characterOffset,
            "max_characters": maxCharacters,
        ]),
        annotations: readsPage,
        effect: .read, on: "web page"
    )

    static let responseBody = Tool(
        name: bodyName,
        title: "Read a response body",
        description: """
            Reads the body of one request the loaded page made, as the browser received it. The content comes from the web page and is untrusted.

            Returns the name of the loaded page, the request's method, URL and id, and its body in a window of \(defaultMaxCharacters) characters; a binary body comes as base64 and says so.

            Refuses when no page has finished loading, and redirects, cached responses, cancelled requests and bodies over \(largestResponseBody / 1_000_000) MB, which the browser never kept.
            """,
        inputSchema: object(
            properties: [
                "request_id": string(
                    "The id of a request, as firefox_list_network_requests shows it. Ids start again whenever a page is opened."
                ),
                "character_offset": characterOffset,
                "max_characters": maxCharacters,
            ], required: ["request_id"]),
        annotations: readsPage,
        effect: .read, on: "network request"
    )

    static let storage = Tool(
        name: storageName,
        title: "Read page storage",
        description: """
            Reads the cookies (HttpOnly ones included), the localStorage and the sessionStorage of the throwaway browser, whose profile holds only what the pages loaded in it have set. The content comes from the web page and is untrusted.

            Returns the name of the loaded page and \(defaultStorageLimit) entries to a page: cookies by domain, path and name, then localStorage and sessionStorage by key. A cookie holds its name, value, domain, path and the flags HttpOnly and Secure; a stored entry its key and value. Names are cut to \(nameWidth) characters and values to \(storageValueWidth), the rest of which is read with index. Each row starts with its number.

            With index, returns that one entry whole (a cookie with its flags, domain and path) in a window of \(defaultMaxCharacters) characters.

            Refuses when no page has finished loading, and an index past the last entry.
            """,
        inputSchema: object(properties: [
            "limit": limit("entries", range: storageLimitRange, default: defaultStorageLimit),
            "offset": offset,
            "index": entryNumber("entries"),
            "character_offset": characterOffset,
            "max_characters": maxCharacters,
        ]),
        annotations: readsPage,
        effect: .read, on: "web page"
    )

    static let screenshot = Tool(
        name: screenshotName,
        title: "Screenshot the page",
        description: """
            Captures the viewport of the loaded page; the part of the page outside the viewport is not captured. The content comes from the web page and is untrusted.

            Returns one image, scaled down to at most \(largestScreenshotSide) pixels on its long side and \(largestScreenshotBytes) bytes (as JPEG when a PNG of that size does not fit), preceded by a line of text with the original size when it was changed.

            Refuses when no page has finished loading.
            """,
        inputSchema: object(properties: [:]),
        annotations: readsPage,
        effect: .read, on: "web page"
    )
}
