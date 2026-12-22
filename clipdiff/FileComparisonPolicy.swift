import Foundation
import UniformTypeIdentifiers

nonisolated enum FileComparisonPolicy {
    private static let binaryExtensions: Set<String> = [
        "a", "app", "bundle", "class", "dmg", "dylib", "framework", "jar",
        "kext", "mpkg", "o", "pkg", "so", "xpc", "zip",
        "appx", "appxbundle", "com", "cpl", "dll", "drv", "efi", "exe",
        "msi", "msix", "msixbundle", "msp", "mst", "mui", "ocx", "scr", "sys",
        "png", "jpg", "jpeg", "gif", "pdf", "sqlite", "sqlite3"
    ]

    private static let binaryTypes: [UTType] = [
        .image, .audiovisualContent, .archive, .pdf, .executable, .font, .database
    ]

    // Finder must be able to decide without opening files or resolving aliases.
    static func allowsFinderSelection(_ urls: [URL]) -> Bool {
        (1...2).contains(urls.count) && urls.allSatisfy { url in
            guard url.isFileURL,
                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isAliasFileKey]),
                  values.isRegularFile == true else { return false }
            return values.isAliasFile == true || mayContainText(url)
        }
    }

    // Unknown types still go through the app's bounded content checks.
    static func mayContainText(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if binaryExtensions.contains(ext) { return false }
        // TypeScript extensions can also identify MPEG transport streams.
        if ext.isEmpty || ext == "ts" || ext == "mts" { return true }
        guard let type = UTType(filenameExtension: ext) else { return true }
        // SVG and JavaScript also conform to image and executable types.
        return type.conforms(to: .text) || !binaryTypes.contains { type.conforms(to: $0) }
    }
}
