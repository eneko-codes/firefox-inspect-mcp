import Foundation

public enum InspectMCPServer {
    public static let name = "firefox-inspect-mcp"
    public static let version = "2.0.0"

    public static func run(inspector: any BrowserInspector, addressGuard: AddressGuard = AddressGuard()) async {
        Diagnostics.started(version: version)
        await serveStandardStreams(
            handler: handler(
                tools: InspectTools(inspector: inspector, addressGuard: addressGuard),
                log: CallLog(server: name).append))
    }

    public static func handler(tools: InspectTools, log: @escaping @Sendable (String) -> Void) -> MCPHandler {
        MCPHandler(
            name: name, version: version,
            catalog: ToolCatalog.all(), tools: tools, log: log)
    }
}
