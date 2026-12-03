import Foundation

/// Shared file-path normalization and home-relative display helpers.
nonisolated enum PathUtilities {
    /// Strips trailing slashes (preserving `"/"`) so path prefix checks never emit double slashes (`//`).
    static func canonicalPath(_ path: String) -> String {
        var cleaned = path
        while cleaned.count > 1 && cleaned.hasSuffix("/") {
            cleaned.removeLast()
        }
        return cleaned
    }

    /// Lexical canonical path from `standardizedFileURL`, with trailing `/` removed.
    static func canonicalPath(_ url: URL) -> String {
        canonicalPath(url.standardizedFileURL.path(percentEncoded: false))
    }

    /// Symlink-resolved canonical path, with trailing `/` removed.
    static func canonicalResolvedPath(_ url: URL) -> String {
        canonicalPath(url.resolvingSymlinksInPath())
    }

    /// Formats `path` relative to `homePath` using `~` while preserving root and sibling-prefix boundaries.
    static func abbreviatedPath(_ path: String, homePath: String) -> String {
        let cleanPath = canonicalPath(path)
        let cleanHome = canonicalPath(homePath)
        if cleanPath == cleanHome {
            return "~"
        }
        if cleanHome == "/" {
            return cleanPath
        }
        if cleanPath.hasPrefix(cleanHome + "/") {
            return "~" + cleanPath.dropFirst(cleanHome.count)
        }
        return cleanPath
    }

    /// Formats `url` relative to `homeDirectory` using `~`.
    static func abbreviatedPath(
        _ url: URL,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String {
        abbreviatedPath(canonicalPath(url), homePath: canonicalPath(homeDirectory))
    }
}
