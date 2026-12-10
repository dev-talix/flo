import AppKit
import Foundation

/// Shared owner-only (0700/0600) filesystem, atomic publish, line-append, and
/// ISO-8601 JSON helpers used across history, diagnostics, and personal voice.
enum PrivateStorage {
    static func iso8601Encoder(formatting: JSONEncoder.OutputFormatting = []) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = formatting
        return encoder
    }

    static func iso8601Decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    static func createPrivateDirectory(at url: URL) throws {
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }

    @MainActor
    @discardableResult
    static func openPrivateFolder(_ url: URL) throws -> Bool {
        try createPrivateDirectory(at: url)
        return NSWorkspace.shared.open(url)
    }

    @MainActor
    @discardableResult
    static func presentAlert(
        title: String,
        message: String,
        buttons: [String] = ["OK"]
    ) -> NSApplication.ModalResponse {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        for button in buttons {
            alert.addButton(withTitle: button)
        }
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal()
    }

    /// Atomically publishes a freshly written temporary file to `destination`.
    static func publishAtomically(temporary: URL, to destination: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: temporary)
        } else {
            try fm.moveItem(at: temporary, to: destination)
        }
    }

    /// Writes `data` with 0600 permissions to a sibling temp file and publishes atomically.
    static func writePrivateAtomically(_ data: Data, to destination: URL, tempPrefix: String = ".") throws {
        let temporary = destination.deletingLastPathComponent()
            .appendingPathComponent("\(tempPrefix)\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(
            atPath: temporary.path,
            contents: data,
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { try? FileManager.default.removeItem(at: temporary) }
        try publishAtomically(temporary: temporary, to: destination)
    }

    /// Appends `data` to an existing file without loading it into memory.
    static func append(_ data: Data, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }

    /// Lists entries in `directory` excluding symlinks, returning empty if `directory` does not exist.
    static func nonSymlinkContents(
        of directory: URL,
        keys: [URLResourceKey],
        where predicate: (URL, URLResourceValues) -> Bool
    ) throws -> [URL] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let requestedKeys = Set(keys + [.isSymbolicLinkKey])
        return try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: Array(requestedKeys)
        ).filter { url in
            let values = try url.resourceValues(forKeys: requestedKeys)
            return values.isSymbolicLink != true && predicate(url, values)
        }
    }
}
