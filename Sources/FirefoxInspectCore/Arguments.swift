import Foundation

public final class Arguments {
    private let values: [String: Value]

    public private(set) var notices: [String] = []

    public init(_ values: [String: Value]?) {
        self.values = values ?? [:]
    }

    public func refuseUnknown(allowed: [String]) throws {
        guard let unknown = values.keys.sorted().first(where: { !allowed.contains($0) }) else { return }
        let names = allowed.sorted()
        throw InspectError.badArgument(
            name: unknown,
            reason: names.isEmpty
                ? "this tool takes no arguments"
                : "it is not an argument of this tool; the arguments are: " + names.joined(separator: ", "))
    }

    private func given(_ name: String) -> Value? {
        guard let raw = values[name], !raw.isNull else { return nil }
        return raw
    }

    public func isGiven(_ name: String) -> Bool { given(name) != nil }

    public func entryNumber(listing: String) throws -> Int? {
        guard let raw = given("index") else { return nil }
        guard let number = raw.intValue else {
            throw InspectError.badArgument(name: "index", reason: "a whole number was expected")
        }
        guard number >= 1 else { throw InspectError.badArgument(name: "index", reason: "entries are numbered from 1") }
        for name in ["limit", "offset"] where isGiven(name) {
            throw InspectError.badArgument(name: name, reason: "it cannot be given with index, which returns one entry whole")
        }
        return number
    }

    public func requiredString(_ name: String) throws -> String {
        guard let text = try optionalString(name) else {
            if given(name) == nil { throw InspectError.missingArgument(name) }
            throw InspectError.badArgument(name: name, reason: "it is empty")
        }
        return text
    }

    public func optionalString(_ name: String) throws -> String? {
        guard let raw = given(name) else { return nil }
        guard let text = raw.stringValue else {
            throw InspectError.badArgument(name: name, reason: "text was expected")
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public func bool(_ name: String) throws -> Bool {
        guard let raw = given(name) else { return false }
        guard let flag = raw.boolValue else {
            throw InspectError.badArgument(name: name, reason: "true or false was expected")
        }
        return flag
    }

    public func optionalChoice(_ name: String, among allowed: [String]) throws -> String? {
        guard let text = try optionalString(name)?.lowercased() else { return nil }
        guard allowed.contains(text) else {
            throw InspectError.badArgument(
                name: name, reason: "expected one of: " + allowed.joined(separator: ", "))
        }
        return text
    }

    public func int(_ name: String, default fallback: Int, in range: ClosedRange<Int>) throws
        -> Int
    {
        guard let raw = given(name) else { return fallback }
        guard let number = raw.intValue else {
            throw InspectError.badArgument(name: name, reason: "a whole number was expected")
        }
        return ToolStandard.clamp(number, to: range, argument: name, notices: &notices)
    }

    public func page(defaultLimit: Int, limits: ClosedRange<Int>) throws -> (limit: Int, offset: Int) {
        (
            try int("limit", default: defaultLimit, in: limits),
            try int("offset", default: 0, in: ToolCatalog.offsetRange)
        )
    }

    public func window() throws -> (characterOffset: Int, maxCharacters: Int) {
        (
            try int("character_offset", default: 0, in: ToolCatalog.offsetRange),
            try int(
                "max_characters", default: ToolCatalog.defaultMaxCharacters,
                in: ToolCatalog.maxCharactersRange)
        )
    }

    public static let allowedSchemes: Set<String> = ["http", "https"]

    private static let refusedSchemeNames: Set<String> = [
        "javascript", "data", "file", "blob", "about", "view-source", "chrome", "resource",
    ]

    public static func validatedWebURL(_ raw: String, argument: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw InspectError.badArgument(name: argument, reason: "it is empty")
        }
        guard let colon = trimmed.firstIndex(of: ":") else { return "https://" + trimmed }
        let scheme = String(trimmed[trimmed.startIndex..<colon]).lowercased()
        let isSchemeShaped =
            !scheme.isEmpty && scheme.allSatisfy { $0.isLetter || $0.isNumber || "+-.".contains($0) }
            && scheme.first?.isLetter == true
        let afterColon = trimmed[trimmed.index(after: colon)...]
        let port = afterColon.prefix(while: \.isNumber)
        let isHostAndPort =
            isSchemeShaped && !port.isEmpty && !Self.refusedSchemeNames.contains(scheme)
            && (afterColon.dropFirst(port.count).first.map { "/?#".contains($0) } ?? true)
        guard isSchemeShaped, !isHostAndPort else { return "https://" + trimmed }
        guard allowedSchemes.contains(scheme) else {
            throw InspectError.unsupportedScheme(url: trimmed, scheme: scheme)
        }
        return trimmed
    }

    public func webURL(_ name: String) throws -> String {
        try Self.validatedWebURL(try requiredString(name), argument: name)
    }
}
