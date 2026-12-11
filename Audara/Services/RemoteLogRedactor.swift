import Foundation

/// Best-effort scrubbing applied to every diagnostic-log line before it leaves the device.
/// It removes credentials and URL queries; it does not remove podcast, episode or audiobook
/// titles or file names, which are what make the logs useful. It is not a substitute for
/// keeping credentials out of log lines in the first place.
enum RemoteLogRedactor {
    static let maximumLineLength = 4000

    private static let rules: [(NSRegularExpression, String)] = {
        let table: [(String, String)] = [
            // user:password@host
            (#"(?i)(https?://)[^/\s:@]+(?::[^/\s@]*)?@"#, "$1<credentials>@"),
            // ?query=string on a URL
            (#"(?i)(https?://[^\s?"')]+)\?[^\s"')]*"#, "$1?<query>"),
            // Authorization: Bearer xxx / Bearer xxx
            (#"(?i)\bbearer\s+[A-Za-z0-9._~+/=-]+"#, "Bearer <redacted>"),
            // token=..., "password": "...", api_key: ...
            (
                #"(?i)\b(access[_-]?token|refresh[_-]?token|token|password|passwd|secret|api[_-]?key|authorization|cookie)(["']?\s*[:=]\s*["']?)[^\s"',;&)}\]]+"#,
                "$1$2<redacted>"
            ),
            // Anything that still looks like a key or hash
            (#"\b[A-Za-z0-9_\-]{40,}\b"#, "<long-token>"),
        ]
        return table.compactMap { pattern, template in
            (try? NSRegularExpression(pattern: pattern)).map { ($0, template) }
        }
    }()

    static func redact(_ message: String) -> String {
        var text = message.count > maximumLineLength
            ? String(message.prefix(maximumLineLength)) + "…[truncated]" : message
        for (expression, template) in rules {
            let range = NSRange(text.startIndex..., in: text)
            text = expression.stringByReplacingMatches(
                in: text,
                range: range,
                withTemplate: template
            )
        }
        return text
    }
}
