import Foundation

/// Canonical form for Settings, monitoring and live cleanup.
package enum StorageExclusion {
    package static func normalized(_ raw: String, homeDirectory: String = NSHomeDirectory()) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
            return nil
        }
        guard trimmed.hasPrefix("/") || trimmed.hasPrefix("~/") else { return nil }
        let rawComponents = trimmed.split(separator: "/")
        guard !rawComponents.contains("..") else { return nil }

        let home = (homeDirectory as NSString).standardizingPath
        let expanded: String
        if trimmed.hasPrefix("~/") {
            let suffix = String(trimmed.dropFirst(2))
            expanded = home + "/" + suffix
        } else {
            expanded = trimmed
        }
        var standardized = (expanded as NSString).standardizingPath
        if standardized.count > 1 && standardized.hasSuffix("/") {
            standardized.removeLast()
        }
        let dataPrefix = "/System/Volumes/Data"
        if standardized == dataPrefix { return nil }
        if standardized.hasPrefix(dataPrefix + "/") {
            standardized = String(standardized.dropFirst(dataPrefix.count))
            if standardized.isEmpty { return nil }
        }
        let forbidden: Set<String> = ["/", "/System", "/Users", dataPrefix, home]
        guard standardized.hasPrefix("/"), !forbidden.contains(standardized) else { return nil }
        if standardized.hasPrefix(home + "/") {
            return "~/" + String(standardized.dropFirst(home.count + 1))
        }
        return standardized
    }

    package static func absolute(_ path: String, home: String = NSHomeDirectory()) -> String {
        let normalized = RuleEngine.normalizedPath(path, home: home)
        return normalized.hasPrefix("~/") ? home + normalized.dropFirst() : normalized
    }
}
