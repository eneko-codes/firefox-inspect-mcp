import Foundation

public struct AddressRefusal: Sendable, Equatable {
    public var host: String
    public var reason: String

    public init(host: String, reason: String) {
        self.host = host
        self.reason = reason
    }
}

public struct AddressGuard: Sendable {
    public typealias Resolver = @Sendable (String) async -> [[UInt8]]

    private let resolve: Resolver

    public init(resolve: @escaping Resolver = AddressGuard.systemResolver) {
        self.resolve = resolve
    }

    public func refusal(forURL url: String) async -> AddressRefusal? {
        guard var host = Self.host(inURL: url) else {
            return AddressRefusal(host: ToolStandard.echo(url), reason: "an address with no host")
        }
        if host.count > 1, host.hasSuffix(".") { host.removeLast() }
        let shown = ToolStandard.echo(host)
        switch Self.literal(host) {
        case .address(let bytes):
            return Self.reason(forAddress: bytes).map { AddressRefusal(host: shown, reason: $0) }
        case .invalid:
            return AddressRefusal(host: shown, reason: "not a valid address")
        case .none:
            break
        }
        if let reason = Self.reason(forName: host) {
            return AddressRefusal(host: shown, reason: reason)
        }
        let addresses = await resolve(host)
        guard !addresses.isEmpty else {
            return AddressRefusal(host: shown, reason: "a name that did not resolve, so it could not be checked")
        }
        for address in addresses {
            if let reason = Self.reason(forAddress: address) {
                return AddressRefusal(host: shown, reason: "a name that resolves to \(reason)")
            }
        }
        return nil
    }

    public static func host(inURL url: String) -> String? {
        var text = url.filter { $0 != "\t" && $0 != "\n" && $0 != "\r" }
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: Unicode.Scalar(0)...Unicode.Scalar(0x20)))
        guard let colon = text.firstIndex(of: ":") else { return nil }
        var rest = text[text.index(after: colon)...]
        rest = rest.drop { $0 == "/" || $0 == "\\" }
        let authority = rest.prefix { !"/\\?#".contains($0) }
        let hostAndPort = authority.split(separator: "@", omittingEmptySubsequences: false).last ?? ""
        let raw: Substring
        if hostAndPort.hasPrefix("[") {
            let inside = hostAndPort.dropFirst()
            raw = inside.prefix { $0 != "]" }
        } else {
            raw = hostAndPort.prefix { $0 != ":" }
        }
        let decoded = String(raw).removingPercentEncoding ?? String(raw)
        let folded = decoded.precomposedStringWithCompatibilityMapping
            .replacingOccurrences(of: "\u{3002}", with: ".")
            .replacingOccurrences(of: "\u{FF61}", with: ".")
            .unicodeScalars.filter { ![0xAD, 0x200B, 0x2060, 0xFEFF].contains($0.value) }
        let host = String(String.UnicodeScalarView(folded)).lowercased()
        return host.isEmpty ? nil : host
    }

    enum Literal: Equatable {
        case none
        case invalid
        case address([UInt8])
    }

    static func literal(_ host: String) -> Literal {
        if host.contains(":") {
            var bytes = [UInt8](repeating: 0, count: 16)
            return inet_pton(AF_INET6, host, &bytes) == 1 ? .address(bytes) : .invalid
        }
        var parts = host.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        if parts.count > 1, parts.last == "" { parts.removeLast() }
        guard let last = parts.last, isNumber(last) else { return .none }
        guard parts.count <= 4 else { return .invalid }
        var numbers: [UInt64] = []
        for part in parts {
            guard let number = parseNumber(part) else { return .invalid }
            numbers.append(number)
        }
        for number in numbers.dropLast() where number > 255 { return .invalid }
        let remaining = 5 - numbers.count
        guard let final = numbers.last, final < (UInt64(1) << UInt64(8 * remaining)) else { return .invalid }
        var value = final
        for (index, number) in numbers.dropLast().enumerated() {
            value += number << UInt64(8 * (3 - index))
        }
        return .address([UInt8(value >> 24 & 255), UInt8(value >> 16 & 255), UInt8(value >> 8 & 255), UInt8(value & 255)])
    }

    private static func isNumber(_ part: String) -> Bool {
        guard !part.isEmpty else { return false }
        if part.allSatisfy({ $0.isASCII && $0.isNumber }) { return true }
        let lower = part.lowercased()
        return lower.hasPrefix("0x") && lower.dropFirst(2).allSatisfy(\.isHexDigit)
    }

    private static func parseNumber(_ part: String) -> UInt64? {
        guard !part.isEmpty else { return nil }
        let lower = part.lowercased()
        if lower.hasPrefix("0x") {
            let digits = lower.dropFirst(2)
            return digits.isEmpty ? 0 : UInt64(digits, radix: 16)
        }
        if lower.count > 1, lower.hasPrefix("0") { return UInt64(lower.dropFirst(), radix: 8) }
        return UInt64(lower, radix: 10)
    }

    private static let privateSuffixes = [
        "localhost", "local", "internal", "localdomain", "lan", "home.arpa", "intranet", "corp", "home",
    ]

    static func reason(forName host: String) -> String? {
        var name = host
        if name.hasSuffix(".") { name.removeLast() }
        guard !name.isEmpty else { return "an empty name" }
        guard name.contains(".") else { return "a bare host name, which only a private network resolves" }
        for suffix in privateSuffixes where name == suffix || name.hasSuffix("." + suffix) {
            return "a name under .\(suffix), which belongs to this Mac or to a private network"
        }
        return nil
    }

    static func reason(forAddress bytes: [UInt8]) -> String? {
        bytes.count == 4 ? reason(forIPv4: bytes) : reason(forIPv6: bytes)
    }

    private static func reason(forIPv4 b: [UInt8]) -> String? {
        switch (b[0], b[1], b[2]) {
        case (0, _, _): return "this host (0.0.0.0/8)"
        case (10, _, _): return "a private network address (10.0.0.0/8)"
        case (100, 64...127, _): return "a shared carrier-grade NAT address (100.64.0.0/10)"
        case (127, _, _): return "a loopback address of this Mac (127.0.0.0/8)"
        case (169, 254, _): return "a link-local or cloud-metadata address (169.254.0.0/16)"
        case (172, 16...31, _): return "a private network address (172.16.0.0/12)"
        case (192, 0, 0): return "a reserved address (192.0.0.0/24)"
        case (192, 168, _): return "a private network address (192.168.0.0/16)"
        case (198, 18...19, _): return "a benchmarking address (198.18.0.0/15)"
        case (224...255, _, _): return "a multicast or reserved address (224.0.0.0/3)"
        default: return nil
        }
    }

    private static func reason(forIPv6 b: [UInt8]) -> String? {
        if b.allSatisfy({ $0 == 0 }) { return "the unspecified address (::)" }
        if b[0..<15].allSatisfy({ $0 == 0 }), b[15] == 1 { return "a loopback address of this Mac (::1)" }
        let leadingZeros = b[0..<10].allSatisfy { $0 == 0 }
        if leadingZeros, b[10] == 0xff, b[11] == 0xff { return reason(forIPv4: Array(b[12..<16])) }
        if leadingZeros, b[10] == 0, b[11] == 0 { return reason(forIPv4: Array(b[12..<16])) }
        if b[0] == 0, b[1] == 0x64, b[2] == 0xff, b[3] == 0x9b, b[4..<12].allSatisfy({ $0 == 0 }) {
            return reason(forIPv4: Array(b[12..<16]))
        }
        if b[0] == 0x20, b[1] == 0x02 { return reason(forIPv4: Array(b[2..<6])) }
        if b[0] == 0x20, b[1] == 0x01, b[2] == 0, b[3] == 0 { return "a Teredo tunnel address (2001::/32)" }
        if b[0] & 0xfe == 0xfc { return "a private network address (fc00::/7)" }
        if b[0] == 0xfe, b[1] & 0xc0 == 0x80 { return "a link-local address (fe80::/10)" }
        if b[0] == 0xfe, b[1] & 0xc0 == 0xc0 { return "a site-local address (fec0::/10)" }
        if b[0] == 0xff { return "a multicast address (ff00::/8)" }
        return nil
    }

    public static let systemResolver: Resolver = { host in
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: addresses(of: host))
            }
        }
    }

    private static func addresses(of host: String) -> [[UInt8]] {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &list) == 0, let first = list else { return [] }
        defer { freeaddrinfo(list) }
        var found: [[UInt8]] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let entry = cursor {
            if let address = entry.pointee.ai_addr {
                if entry.pointee.ai_family == AF_INET {
                    address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                        found.append(withUnsafeBytes(of: $0.pointee.sin_addr) { Array($0) })
                    }
                } else if entry.pointee.ai_family == AF_INET6 {
                    address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                        found.append(withUnsafeBytes(of: $0.pointee.sin6_addr) { Array($0) })
                    }
                }
            }
            cursor = entry.pointee.ai_next
        }
        return found
    }
}
