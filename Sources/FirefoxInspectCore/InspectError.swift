import Foundation

public enum InspectError: Error, Equatable {
    case firefoxNotFound(path: String)
    case firefoxExited
    case firefoxLaunchFailed
    case firefoxDidNotStart
    case browserLost
    case missingArgument(String)
    case badArgument(name: String, reason: String)
    case unsupportedScheme(url: String, scheme: String)
    case navigationFailed(code: String)
    case pageScriptFailed(String)
    case requestNotFound(id: String)
    case bodyUnavailable(id: String)
    case bodiesNotCollected
    case commandFailed(code: String)
    case commandTimedOut(seconds: Int)
    case pageLoadTimedOut(seconds: Int)
    case noPageLoaded
    case timedOut(seconds: Int, tool: String)
    case elementTooLarge(size: Int)
    case screenshotUnreadable
    case screenshotTooLarge
    case addressRefused(host: String, reason: String)
    case redirectRefused(host: String, reason: String)
    case interceptionUnavailable

    public var host: String? {
        switch self {
        case .addressRefused(let host, _), .redirectRefused(let host, _): return host
        default: return nil
        }
    }

    public var message: String {
        switch self {
        case .firefoxNotFound(let path):
            return """
                Firefox was not found at:

                  \(ToolStandard.echo(path))

                Install Firefox, or start this server with --firefox-path pointing at the \
                executable inside the app bundle (Firefox.app/Contents/MacOS/firefox).
                """

        case .firefoxExited:
            return """
                Firefox exited while starting.

                It was launched headless, with a temporary profile and remote debugging on. \
                Starting the same executable by hand in a terminal shows why.
                """

        case .firefoxLaunchFailed:
            return """
                Firefox could not be started: its temporary profile could not be written, or \
                the executable could not be run.

                Nothing was left running; the next call tries again.
                """

        case .firefoxDidNotStart:
            return """
                Firefox did not announce its debugging endpoint within \
                \(FirefoxProcess.startupTimeout.components.seconds) seconds.

                Nothing was left running; the next call starts a fresh browser.
                """

        case .browserLost:
            return """
                The browser this server started has gone away.

                Nothing was left running; the next call starts a fresh one. Console and \
                network history from the previous browser is gone.
                """

        case .missingArgument(let name):
            return "Missing required argument '\(name)'."

        case .badArgument(let name, let reason):
            return "Argument '\(ToolStandard.echo(name))' is not valid: \(reason)"

        case .unsupportedScheme(let url, let scheme):
            return """
                This server only opens http and https URLs, and '\(ToolStandard.echo(url))' is '\(ToolStandard.echo(scheme))'.

                'file:' reaches the disk, 'data:' and 'javascript:' carry their payload \
                inline. None of them are opened here.
                """

        case .navigationFailed(let code):
            return """
                Firefox could not load the page (\(ToolStandard.echo(code))).

                The usual causes are an unknown host, a refused connection or a certificate \
                error. firefox_list_network_requests lists what was attempted.
                """

        case .pageScriptFailed(let detail):
            return "The page refused the inspection script: \(ToolStandard.echo(detail))"

        case .requestNotFound(let id):
            return """
                No request with id '\(ToolStandard.echo(id))' has been seen since the last firefox_open_url.

                Ids come from firefox_list_network_requests and reset whenever a new page is opened.
                """

        case .bodyUnavailable(let id):
            return """
                Firefox no longer holds the body of request '\(ToolStandard.echo(id))'.

                Bodies are only kept for requests made after the browser started, and not \
                for redirects, cached responses or responses over \
                \(ToolCatalog.largestResponseBody / 1_000_000) MB. Firefox also drops older \
                bodies when newer ones need the room.
                """

        case .bodiesNotCollected:
            return """
                Firefox refused to keep response bodies when this browser started, so none \
                can be read.

                firefox_list_network_requests still lists every request.
                """

        case .commandFailed(let code):
            return "Firefox rejected the command (\(ToolStandard.echo(code)))."

        case .commandTimedOut(let seconds):
            return """
                Firefox did not answer a command within \(seconds) seconds.

                A busy page can cause this, and so can a very large element: a narrower \
                selector reads less of the page. Otherwise call firefox_open_url again to start \
                from a fresh load.
                """

        case .pageLoadTimedOut(let seconds):
            return """
                The page did not finish loading within \(seconds) seconds.

                Firefox may still be loading it. Call firefox_open_url again to start from a fresh load.
                """

        case .noPageLoaded:
            return """
                No page has finished loading: the browser this server controls is not running, or the last page load did not finish.

                Call firefox_open_url; it starts the browser if needed and loads the page.
                """

        case .timedOut(let seconds, let tool):
            let advice =
                tool == ToolCatalog.openURLName
                ? "The page may still be loading, or may have loaded since. Call firefox_open_url again to start from a fresh load."
                : "A narrower selector reads less of the page; otherwise call firefox_open_url again to start from a fresh load."
            return """
                The call did not finish within \(seconds) seconds and was abandoned. The \
                browser may still be working on it.

                \(advice)
                """

        case .elementTooLarge(let size):
            return """
                The first matching element holds \(size) characters, more than the \
                \(ToolCatalog.largestElement) this server reads.

                Pass a selector that matches a smaller element.
                """

        case .addressRefused(let host, let reason):
            return """
                Not opened: '\(ToolStandard.echo(host))' is \(reason).

                This server does not open addresses of this Mac or of a private network. If the person asked for a page on this Mac or on their own network, call again with \(ToolCatalog.localPageArgument)=true.
                """

        case .redirectRefused(let host, let reason):
            return """
                Not opened: the page led to '\(ToolStandard.echo(host))', which is \(reason).

                The request was cancelled before it was sent. If the person asked for a page on this Mac or on their own network, call again with \(ToolCatalog.localPageArgument)=true.
                """

        case .interceptionUnavailable:
            return """
                This Firefox does not support holding back requests (WebDriver BiDi network.addIntercept), which this server needs to keep pages away from private addresses.

                Nothing was loaded. Update Firefox.
                """

        case .screenshotUnreadable:
            return "Firefox returned a screenshot this server could not read. Try firefox_screenshot_page again."

        case .screenshotTooLarge:
            return """
                The screenshot could not be made small enough: it must be at most \
                \(ToolCatalog.largestScreenshotSide) pixels on its long side and \
                \(ToolCatalog.largestScreenshotBytes) bytes.

                Call firefox_open_url for a page with a plainer viewport and try again.
                """

        }
    }
}
