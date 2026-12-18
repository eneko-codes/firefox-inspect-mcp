import Foundation

public struct Configuration: Sendable, Equatable {
    public var firefoxPath: String = "/Applications/Firefox.app/Contents/MacOS/firefox"

    public init() {}

    static func isPlaceholder(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("${") && trimmed.hasSuffix("}")
    }

    public static func parse(_ arguments: [String]) -> Configuration {
        var configuration = Configuration()
        var index = 0
        while index < arguments.count {
            if arguments[index] == "--firefox-path", index + 1 < arguments.count {
                let value = arguments[index + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty, !isPlaceholder(value) { configuration.firefoxPath = value }
                index += 2
            } else {
                index += 1
            }
        }
        return configuration
    }
}
