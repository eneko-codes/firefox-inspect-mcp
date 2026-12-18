import Foundation

public struct PageInfo: Sendable, Equatable {
    public var url: String
    public var title: String

    public init(url: String, title: String) {
        self.url = url
        self.title = title
    }
}

public struct ConsoleEntry: Sendable, Equatable {
    public var level: String
    public var source: String
    public var text: String
    public var timestamp: Date

    public init(level: String, source: String, text: String, timestamp: Date) {
        self.level = level
        self.source = source
        self.text = text
        self.timestamp = timestamp
    }
}

public struct HTTPHeader: Sendable, Equatable {
    public var name: String
    public var value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

public struct NetworkEntry: Sendable, Equatable {
    public var id: String
    public var method: String
    public var url: String
    public var status: Int?
    public var mimeType: String?
    public var bytes: Int?
    public var durationMilliseconds: Int?
    public var failure: String?
    public var requestHeaders: [HTTPHeader]
    public var responseHeaders: [HTTPHeader]

    public init(
        id: String, method: String, url: String, status: Int? = nil, mimeType: String? = nil,
        bytes: Int? = nil, durationMilliseconds: Int? = nil, failure: String? = nil,
        requestHeaders: [HTTPHeader] = [], responseHeaders: [HTTPHeader] = []
    ) {
        self.id = id
        self.method = method
        self.url = url
        self.status = status
        self.mimeType = mimeType
        self.bytes = bytes
        self.durationMilliseconds = durationMilliseconds
        self.failure = failure
        self.requestHeaders = requestHeaders
        self.responseHeaders = responseHeaders
    }
}

public struct ElementsResult: Sendable, Equatable {
    public var matchCount: Int
    public var html: String

    public init(matchCount: Int, html: String) {
        self.matchCount = matchCount
        self.html = html
    }
}

public struct ConsoleHistory: Sendable, Equatable {
    public var entries: [ConsoleEntry]
    public var dropped: Int

    public init(entries: [ConsoleEntry], dropped: Int = 0) {
        self.entries = entries
        self.dropped = dropped
    }
}

public struct NetworkHistory: Sendable, Equatable {
    public var entries: [NetworkEntry]
    public var dropped: Int

    public init(entries: [NetworkEntry], dropped: Int = 0) {
        self.entries = entries
        self.dropped = dropped
    }
}

public struct CookieInfo: Sendable, Equatable {
    public var name: String
    public var domain: String
    public var path: String
    public var value: String
    public var isHTTPOnly: Bool
    public var isSecure: Bool

    public init(
        name: String, domain: String, path: String, value: String, isHTTPOnly: Bool, isSecure: Bool
    ) {
        self.name = name
        self.domain = domain
        self.path = path
        self.value = value
        self.isHTTPOnly = isHTTPOnly
        self.isSecure = isSecure
    }
}

public struct StorageSnapshot: Sendable, Equatable {
    public var cookies: [CookieInfo]
    public var local: [String: String]
    public var session: [String: String]
    public var unreadable: [String]

    public init(
        cookies: [CookieInfo], local: [String: String], session: [String: String],
        unreadable: [String] = []
    ) {
        self.cookies = cookies
        self.local = local
        self.session = session
        self.unreadable = unreadable
    }
}

public struct ResponseBody: Sendable, Equatable {
    public var text: String
    public var isBase64: Bool
    public var method: String
    public var url: String
    public var requestID: String

    public init(
        text: String, isBase64: Bool, method: String = "GET", url: String = "", requestID: String = ""
    ) {
        self.text = text
        self.isBase64 = isBase64
        self.method = method
        self.url = url
        self.requestID = requestID
    }
}

public struct BrowserStatus: Sendable, Equatable {
    public var executablePath: String
    public var executableExists: Bool
    public var isRunning: Bool
    public var version: String?

    public init(
        executablePath: String, executableExists: Bool, isRunning: Bool, version: String?
    ) {
        self.executablePath = executablePath
        self.executableExists = executableExists
        self.isRunning = isRunning
        self.version = version
    }
}

public protocol BrowserInspector: Sendable {
    func status() async -> BrowserStatus
    func open(url: String, allowLocalAddresses: Bool) async throws -> PageInfo
    func loadedPage() async -> PageInfo?
    func elements(selector: String) async throws -> ElementsResult
    func consoleMessages() async throws -> ConsoleHistory
    func networkRequests() async throws -> NetworkHistory
    func responseBody(requestID: String) async throws -> ResponseBody
    func storage() async throws -> StorageSnapshot
    func screenshot() async throws -> String
}
