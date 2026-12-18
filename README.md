<p align="center">
  <img src="Resources/icon.png" width="128" height="128" alt="firefox-inspect-mcp icon: a neutral drawing">
</p>

# firefox-inspect-mcp

A local [MCP](https://modelcontextprotocol.io) server, written in Swift, that lets Claude look at a web page the way the browser's inspector does: the DOM, the console, the network requests, storage and a screenshot. It ships as a Claude extension, and each of its 8 tools is a permission switch in Claude.

It starts its own Firefox: headless, with an empty temporary profile that is deleted when the server stops. It talks to that browser over [WebDriver BiDi](https://w3c.github.io/webdriver-bidi/), the standard debugging protocol, on a random loopback port. It cannot see the tabs, logins, cookies or history of the Firefox you use.

Not affiliated with or endorsed by Mozilla.

## Tools

Listings are paged with `limit` and `offset`, long texts are windowed with `character_offset` and `max_characters`, and the first lines of a result say what it left out.

| Tool | Effect | What it does |
|---|---|---|
| `firefox_status` | read | Checks whether Firefox is installed where this server expects it and whether the browser it controls is running. Starts nothing. |
| `firefox_open_url` | update | Loads one http or https page and waits until it has finished loading, starting the browser first if needed. Replaces the loaded page and discards the console and network history of the previous one. Refuses addresses of this Mac and of private networks, unless `person_asked_for_local_page` is true. |
| `firefox_get_page_elements` | read | Reads the HTML of the first element matching a CSS selector, as the browser holds it after scripts have run, and how many elements matched. |
| `firefox_list_console_messages` | read | Reads what the page wrote to the console and its uncaught JavaScript errors, oldest first; with `index`, one message whole. |
| `firefox_list_network_requests` | read | Lists the requests the page made, with method, status, type, size, duration and URL, and headers on request; with `index`, one request whole. |
| `firefox_get_network_response_body` | read | Reads the body of one request; a binary body comes as base64. |
| `firefox_list_page_storage` | read | Reads cookies (HttpOnly included), localStorage and sessionStorage of the throwaway browser; with `index`, one entry whole. |
| `firefox_screenshot_page` | read | Returns one image of the loaded page's viewport, scaled down to the image limits. |

## What it can reach

This server runs outside the macOS App Sandbox. The reason was measured: Firefox cannot start its own content sandbox inside the App Sandbox (the nested sandbox is refused), and the only way to make it start is an undocumented Mach-lookup exception together with switching off Firefox's content sandbox, so that hostile web content would render under a weaker profile than Firefox gives it. The browser's own sandbox is what protects you, so the server stays outside. No macOS permission is asked for: it starts Firefox, writes a temporary profile under `$TMPDIR` and talks to Firefox over the loopback interface.

- Page scripts run in that Firefox, which has no tool to run caller-supplied JavaScript: the inspection scripts are fixed and take their input as arguments, never as code.
- `firefox_open_url` refuses addresses of this Mac and of private networks: loopback, private, link-local, cloud-metadata, `.local`, `.localhost` and `.internal` names and bare host names, in every spelling the browser accepts (decimal, hexadecimal and octal numbers, short forms, IPv6 and IPv4-mapped IPv6, percent-encoding, full-width digits), after the name has been resolved. Every request the page makes afterwards, redirects included, is held back through WebDriver BiDi `network.addIntercept` until its address has passed the same check, and is cancelled when it does not; the network list says so. A Firefox that cannot hold requests back is not used.
- `person_asked_for_local_page=true` switches that check off for one page, and the tool's description tells the model to set it only when the person asked for a local page. A person who does not want that can switch `firefox_open_url` to ask each time in Claude.
- A page is named by its title and host. Addresses are logged as host only, never with a path, a query or credentials.

## Log

Every call is logged to `~/Library/Logs/codes.eneko.mcp/firefox-inspect-mcp-<date>.jsonl`, one JSON object a line, readable by your account only and kept for 90 days. A line holds the time, the server and its version, the tool, its effect, the kind of object, the title (cut to 60 characters) and host of the page, how many objects, the outcome, the kind of error and the duration. It never holds page contents, a selector, a search text, a header, a cookie or the value of any argument. The standard error output holds only fixed events, the kind of error and durations.

## Install

### Requirements

- macOS 15 or later on Apple silicon
- Swift 6.0 or later (Xcode 26 ships it)
- Firefox at `/Applications/Firefox.app`, or the path to its executable in the extension's one setting. Developed against 158.

### Build and install

Releases on GitHub carry the source only, so you build the package yourself. With Xcode or its command line tools installed, run `./scripts/pack.sh` from the repository folder. It builds the release binary for Apple silicon, takes the extension's icon from the Firefox installed on your Mac (it is never committed; where Firefox is missing, as on CI, a neutral drawing stands in), signs the binary, checks the tools and writes `dist/firefox-inspect-mcp.mcpb`. Open that file with Claude Desktop: double-click it, or choose Settings › Extensions › Advanced settings › Install Extension.

Run the script outside any shell sandbox, or macOS hands the icon step a generic icon and the script stops. To sign with a certificate of your own, set `MCPB_SIGN_IDENTITY` to its name or its hash.

### Development

```bash
swift build --build-tests
swift test
```

The tests run against a scripted BiDi transport and an in-memory inspector, with invented data, `example.com` hosts and a fake name resolver. They never start Firefox and never resolve a real name.

## Known limits

- **Not run against a real Firefox.** Starting the browser, the BiDi commands and the request interception are exercised against a scripted transport written from the WebDriver BiDi specification (`network.addIntercept`, `network.continueRequest`, `network.failRequest`), not against Firefox. Whether Firefox 158 holds back every request, redirects and subresources included, is for the first trial with the installed extension.
- **DNS rebinding.** The name is resolved by this server for the check and again by Firefox to connect, so a name that answers differently the second time is not caught. A proxy set in macOS also resolves names itself.
- **WebSockets and other channels.** Requests that WebDriver BiDi does not report (it reports the page's HTTP and HTTPS fetches) are not held back by this server.
- **Not available:** Sources and the debugger (breakpoints, source maps), timelines, memory, graphics and layers. WebDriver BiDi does not expose them.
- **Response bodies:** not for redirects, cached responses, cancelled requests or anything over 5 MB; binary bodies come back as base64.
- **History belongs to the loaded page.** Opening a page clears the console and network history; the console keeps the newest 500 messages and the network the newest 1000 requests.

## Licence

MIT.
