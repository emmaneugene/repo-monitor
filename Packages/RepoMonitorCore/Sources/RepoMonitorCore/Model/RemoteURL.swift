import Foundation

/// The web page for a remote URL, or nil for local paths.
///
/// Handles `https://[user@]host/path[.git]`, `ssh://[user@]host[:port]/path`
/// and scp-style `user@host:path`. SSH host aliases from `~/.ssh/config`
/// are not resolved.
public func browserURL(forRemote remote: String) -> URL? {
    let trimmed = remote.trimmingCharacters(in: .whitespaces)
    var host: String
    var path: String
    var scheme = "https"
    if let components = URLComponents(string: trimmed), let parsedHost = components.host, let urlScheme = components.scheme {
        switch urlScheme {
        case "http", "https": scheme = urlScheme
        case "ssh", "git", "git+ssh", "ssh+git": break
        default: return nil
        }
        host = parsedHost
        path = components.path
    } else if !trimmed.contains("://"), let colon = trimmed.firstIndex(of: ":"), !trimmed.hasPrefix("/") {
        let authority = trimmed[..<colon]
        host = String(authority.split(separator: "@").last ?? authority)
        path = "/" + trimmed[trimmed.index(after: colon)...]
    } else {
        return nil
    }
    guard !host.isEmpty else { return nil }
    if path.hasSuffix(".git") { path.removeLast(4) }
    if path.hasSuffix("/") { path.removeLast() }
    if !path.hasPrefix("/") { path = "/" + path }
    return URL(string: "\(scheme)://\(host)\(path)")
}
