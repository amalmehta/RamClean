import Foundation

/// What an app leaves in `~/Library` when only the app itself is moved to the Trash.
public enum AppLeftovers {
    /// The app's own files and folders, found by exact name so nothing of another app's is offered:
    /// everything named after its bundle ID, plus a settings or log folder with the app's name.
    /// Group Containers are left out, since several apps can share one.
    public static func find(bundleID: String, appName: String, library: URL) -> [URL] {
        guard isSafe(bundleID) else { return [] }
        var paths = [
            "Application Support/\(bundleID)", "Caches/\(bundleID)", "Preferences/\(bundleID).plist",
            "Saved Application State/\(bundleID).savedState", "HTTPStorages/\(bundleID)",
            "HTTPStorages/\(bundleID).binarycookies", "Cookies/\(bundleID).binarycookies", "WebKit/\(bundleID)",
            "Logs/\(bundleID)", "Containers/\(bundleID)", "Application Scripts/\(bundleID)",
        ]
        if isSafeName(appName) { paths += ["Application Support/\(appName)", "Logs/\(appName)"] }
        let fm = FileManager.default
        var found = paths.map { library.appendingPathComponent($0) }.filter { fm.fileExists(atPath: $0.path) }
        // Per-Mac settings: "<bundle ID>.<hardware UUID>.plist".
        let byHost = library.appendingPathComponent("Preferences/ByHost")
        let names = (try? fm.contentsOfDirectory(atPath: byHost.path)) ?? []
        found += names.filter { name in
            guard name.hasPrefix(bundleID + "."), name.hasSuffix(".plist") else { return false }
            return UUID(uuidString: String(name.dropFirst(bundleID.count + 1).dropLast(6))) != nil
        }.sorted().map { byHost.appendingPathComponent($0) }
        return found
    }

    /// A real bundle ID, not Apple's and nothing that could lead out of its folder.
    static func isSafe(_ id: String) -> Bool {
        let parts = id.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count >= 2 && parts.allSatisfy { !$0.isEmpty } && !id.hasPrefix("com.apple.")
            && id.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || ".-_".unicodeScalars.contains($0) }
    }

    /// Folders macOS or several apps use, which an app's name could happen to match.
    private static let shared: Set<String> = ["adobe", "apple", "caches", "google", "microsoft", "mozilla", "jetbrains", "logs", "preferences",
                                              "crashreporter", "diagnosticreports", "com.apple", "addressbook", "dock", "icloud"]

    static func isSafeName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.contains("/") && !shared.contains(name.lowercased())
    }
}
