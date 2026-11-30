import NIOHTTP1

/// The small HTML pages the proxy answers with itself: when a domain has no
/// route, its project is off, its tunnel isn't up, or nothing answers on its
/// port. Pages for temporary problems reload every two seconds until the site
/// works.
struct StatusPage {
    var status: HTTPResponseStatus
    var title: String
    var message: String
    var details: [(String, String)] = []
    var links: [String] = []
    var reloads = false

    static func noRoute(host: String, path: String, known: [String]) -> StatusPage {
        StatusPage(status: .notFound, title: "Nothing is served here",
                   message: "Burrow has no site for \(host)\(path).",
                   links: known.filter { !$0.hasPrefix("*.") }.map { "https://\($0)/" })
    }

    static func projectOff(_ route: RouteTable.Route) -> StatusPage {
        StatusPage(status: .serviceUnavailable, title: "\(route.projectName) is off",
                   message: "Turn the project on from the Burrow menu. This page reloads by itself.",
                   details: details(route), reloads: true)
    }

    static func starting(_ route: RouteTable.Route) -> StatusPage {
        StatusPage(status: .serviceUnavailable, title: "Connecting…",
                   message: "\(route.name) is starting. This page reloads by itself.",
                   details: details(route), reloads: true)
    }

    static func failed(_ route: RouteTable.Route, reason: String) -> StatusPage {
        StatusPage(status: .serviceUnavailable, title: "\(route.name) isn't running",
                   message: reason + ". This page reloads by itself.",
                   details: details(route), reloads: true)
    }

    static func unreachable(_ route: RouteTable.Route, reason: String) -> StatusPage {
        let target = HostPort(host: route.upstream.host, port: route.upstream.port).description
        return StatusPage(status: .badGateway, title: "Nothing answered on \(target)",
                          message: "Is the server running? (\(reason)) This page reloads by itself.",
                          details: details(route), reloads: true)
    }

    static func badRequest(_ message: String) -> StatusPage {
        StatusPage(status: .badRequest, title: "Bad request", message: message)
    }

    private static func details(_ route: RouteTable.Route) -> [(String, String)] {
        [("Site", route.https.displayName), ("Project", route.projectName), ("Serves", route.name),
         ("Port", HostPort(host: route.upstream.host, port: route.upstream.port).description)]
    }

    var headers: HTTPHeaders {
        var headers = HTTPHeaders([
            ("content-type", "text/html; charset=utf-8"),
            ("cache-control", "no-store"),
            ("x-burrow", "status"),
        ])
        if reloads { headers.add(name: "refresh", value: "2") }
        return headers
    }

    var html: String {
        let rows = details.map { "<tr><th>\(escape($0.0))</th><td>\(escape($0.1))</td></tr>" }.joined()
        let list = links.isEmpty ? "" : "<p>Sites Burrow serves:</p><ul>"
            + links.map { "<li><a href=\"\(escape($0))\">\(escape($0))</a></li>" }.joined() + "</ul>"
        return """
            <!doctype html>
            <html lang="en"><head><meta charset="utf-8">
            <meta name="viewport" content="width=device-width, initial-scale=1">
            <title>\(escape(title)) · Burrow</title>
            <style>
            :root { color-scheme: light dark; }
            body { font: 15px/1.5 -apple-system, BlinkMacSystemFont, sans-serif; max-width: 34rem; margin: 12vh auto; padding: 0 1rem; }
            h1 { font-size: 1.4rem; margin-bottom: .3rem; }
            p { color: #666; } @media (prefers-color-scheme: dark) { p { color: #aaa; } }
            table { border-collapse: collapse; margin-top: 1rem; } th { text-align: left; padding-right: 1rem; font-weight: 500; color: #888; }
            footer { margin-top: 2rem; font-size: .8rem; color: #888; }
            </style></head><body>
            <h1>\(escape(title))</h1>
            <p>\(escape(message))</p>
            \(rows.isEmpty ? "" : "<table>\(rows)</table>")
            \(list)
            <footer>Burrow · \(status.code)</footer>
            </body></html>
            """
    }

    private func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
}
