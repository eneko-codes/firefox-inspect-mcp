<p align="center">
  <img src="extension/icon.png" width="128" height="128" alt="firefox-inspect-mcp icon">
</p>

# firefox-inspect-mcp

A local [MCP](https://modelcontextprotocol.io) server, written in Swift, that lets Claude look
at a web page the way the browser's inspector does: the DOM, the console, the network
requests, storage and a screenshot. It ships as a Claude extension.

It starts **its own Firefox**: headless, with an empty temporary profile that is deleted when
the server stops. It talks to that browser over
[WebDriver BiDi](https://w3c.github.io/webdriver-bidi/), the standard debugging protocol, on
a random loopback port.

Not affiliated with or endorsed by Mozilla.

## Tools

| Tool | What it does |
|---|---|
| `firefox_status` | Checks whether Firefox is installed where this server expects it and whether the browser it controls is running. It starts nothing. |
| `firefox_open_url` | Loads one http or https page in the Firefox this server controls, starting it first if needed, and waits until the page has finished loading. That Firefox is separate and temporary, with an empty profile: no logins, cookies, history or extensions, and no view of the tabs the person is using. Loading a page clears the console and network history. |
| `firefox_get_page_elements` | Reads the HTML of the first element that matches a CSS selector in the loaded page, as the browser holds it after scripts have run, which is not the source the server sent. The selector is "html", the whole document, unless given. |
| `firefox_list_console_messages` | Reads what the loaded page wrote to the console (console.log, warn, error) and its uncaught JavaScript errors since the last page was opened. At most 500 messages are kept, the oldest being dropped when more arrive, and the browser keeps none from before the page started loading. clear=true forgets the whole history after this page of results. |
| `firefox_list_network_requests` | Lists the requests the loaded page made since the last page was opened. At most 1000 requests are kept, the oldest being dropped when more arrive. |
| `firefox_get_network_response_body` | Reads the body of one request by its id. |
| `firefox_list_page_storage` | Reads the cookies (HttpOnly ones included), the localStorage and the sessionStorage of the loaded page's browser, whose profile holds only what the pages loaded in it have set. |
| `firefox_screenshot_page` | Captures the viewport of the loaded page; the part of the page outside the viewport is not captured. |

## Install

### Requirements

- macOS 15 or later, Apple silicon
- Swift 6.0 or later (Xcode 26 ships it)
- Firefox, at `/Applications/Firefox.app` (or pass `--firefox-path`). Developed against 158.

### Build and install

Releases on GitHub carry the source only, with no package, so you build the package yourself. With Xcode or its command line tools installed, run `./scripts/pack.sh` from the repository folder. It builds the release binary for Apple silicon, signs it and writes `dist/firefox-inspect-mcp.mcpb`. Then open `dist/firefox-inspect-mcp.mcpb` with Claude Desktop: double-click it, or choose Settings › Extensions › Advanced settings › Install Extension.

### Signing

The Swift build leaves a signature made by the linker. The packaging script replaces it with one under a fixed identifier, `codes.eneko.firefox-inspect-mcp`.

Unless told otherwise, it signs ad hoc: a signature with no certificate behind it. That is enough here, because nothing this server does asks macOS for a privacy permission: it starts Firefox, writes a temporary profile and talks to Firefox over the loopback interface.

To sign with a certificate of your own instead, set `MCPB_SIGN_IDENTITY` to its name or its hash before running the script.

### Set up

#### Point it at Firefox, if it is not in the usual place

The extension has one setting: the full path to the Firefox executable. Leave it empty to
use `/Applications/Firefox.app`.

## Known limits

- **Not available:** Sources/debugger (breakpoints, source maps), timelines, memory, graphics
  and layers. WebDriver BiDi does not expose them, and this server does not pretend
  otherwise.
- **Response bodies:** not for redirects, cached responses, or anything over 5 MB; binary
  bodies come back as base64.
- **History belongs to the loaded page.** Opening a new page clears the console and network history.

## Development

```bash
swift build
swift test
```

The suite runs against fakes (a scripted BiDi transport and an in-memory inspector) with
invented data and `example.com` hosts. It never starts Firefox.

`MCPServer.swift`, `Value.swift`, `ToolStandard.swift` and the tests `MCPProtocolTests.swift`
and `ToolStandardTests.swift` are copied unchanged into every one of the owner's MCP servers
(the test files differ only in their `@testable import`). `ToolStandard.swift` holds the
limits, the fixed wording of every notice and the guard every result passes through.
`Deadline`, which abandons a call at its time limit, is part of `ToolStandard.swift`. A change to one is made to every copy in the same piece of work; never
let a copy drift.

## Licence

MIT.
