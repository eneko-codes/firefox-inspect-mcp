# CLAUDE.md

This server drives a separate headless Firefox over WebDriver BiDi and exposes its DOM, console, network, storage and screenshot.

## Data

Every test uses invented pages on `example.com` or `.invalid` hosts, a scripted BiDi transport, an in-memory `FakeInspector` and a fake name resolver. Never start Firefox, not even headless, and never resolve a real name from a test.

## Not sandboxed

The measured reason is in `README.md`: Firefox cannot apply its own content sandbox inside the App Sandbox. So `scripts/pack.sh` runs no `check-sandbox.sh`, there is no `Resources/entitlements.plist`, and it fails if the binary turns out sandboxed. What limits the process is the code: a temporary profile deleted on stop, a BiDi endpoint on loopback only, no tool that runs caller-supplied JavaScript, and `AddressGuard`.

## The address guard

- `AddressGuard.refusal(forURL:)` is the only place that decides whether an address is private. `InspectTools` calls it before the browser is touched, and `FirefoxInspector` calls it for every request Firefox holds back with `network.addIntercept`.
- It parses the host the way the WHATWG URL standard does (userinfo, backslashes, tabs, percent-encoding, full-width digits, ideographic dots, decimal, hexadecimal and octal IPv4 parts) and classifies IPv6 forms that embed an IPv4 address. Add a spelling to the table in `InspectToolsTests` before changing the parser.
- A Firefox that refuses `network.addIntercept` is not used: `begin()` fails with `interceptionUnavailable` and stops the browser.
- `person_asked_for_local_page` is the only way past the guard and applies to one page.

## Objects

A page is named by its title and its host, and the host is the only part of an address that is logged. `PageLabel` builds both, so a tool cannot name a page another way.
