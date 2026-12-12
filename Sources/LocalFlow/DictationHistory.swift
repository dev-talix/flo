import Foundation

/// One saved dictation entry parsed from a daily Markdown history log.
struct DictationHistoryEntry: Identifiable, Equatable, Sendable {
    let id: String
    let day: String
    let time: String
    let text: String
}

/// Appends every finished dictation to a daily Markdown file under
/// ~/Library/Application Support/LocalFlow/History.
///
/// Application Support rather than ~/Documents on purpose: Documents is
/// iCloud-synced on most Macs (the Whisper model cache had to be moved out
/// of it for the same reason), and dictation transcripts must not leave the
/// machine. Nothing is pruned unless the user opts into daily expiry. Plain
/// text is tiny and the history is the user's record.
enum DictationHistory {
    /// Day counts offered for automatic expiry. Any other value means off.
    static let expiryDayOptions = [7, 30, 90]

    static let folder: URL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent(AppIdentity.current.historyDirectory, isDirectory: true)

    static let writer = DictationHistoryWriter(folder: folder)

    /// Records one dictation. Fire-and-forget; failures are logged, never
    /// surfaced. Losing a history line must not disturb a good dictation.
    static func record(_ text: String, at date: Date = Date()) {
        guard Settings.saveHistory else { return }
        writer.record(text, at: date)
    }

    /// `## 14:32:07` followed by the dictation, verbatim. Text is never
    /// escaped: this is a record of what was written, and fidelity beats
    /// Markdown purity for the rare dictation that starts with "#".
    static func entry(for text: String, at date: Date) -> String {
        "## \(timeFormatter.string(from: date))\n\n\(text)\n\n"
    }

    static func fileName(for date: Date) -> String {
        "\(dayFormatter.string(from: date)).md"
    }

    /// Parses timestamped sections from one daily Markdown log, returning
    /// entries in reverse-chronological order (newest first within the day).
    /// Only exact `## HH:mm:ss` lines start a new section, so dictation bodies
    /// containing lines starting with `#` are preserved verbatim.
    static func parseEntries(from markdown: String, day: String) -> [DictationHistoryEntry] {
        guard !markdown.isEmpty else { return [] }
        let normalized = markdown.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)

        var entries: [DictationHistoryEntry] = []
        var currentTime: String?
        var currentBodyLines: [Substring] = []

        func flushCurrent() {
            guard let time = currentTime else { return }
            let text = currentBodyLines
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                let index = entries.count
                entries.append(
                    DictationHistoryEntry(
                        id: "\(day)-\(time)-\(index)",
                        day: day,
                        time: time,
                        text: text
                    )
                )
            }
            currentTime = nil
            currentBodyLines.removeAll(keepingCapacity: true)
        }

        for line in lines {
            if let time = timestampHeading(from: line) {
                flushCurrent()
                currentTime = time
            } else if currentTime != nil {
                currentBodyLines.append(line)
            }
        }
        flushCurrent()

        return entries.reversed()
    }

    /// Extracts `YYYY-MM-DD` from an exact `YYYY-MM-DD.md` filename.
    static func day(fromFileName fileName: String) -> String? {
        let bytes = fileName.utf8
        guard bytes.count == 13 else { return nil }
        var index = bytes.startIndex
        func next() -> UInt8 {
            defer { index = bytes.index(after: index) }
            return bytes[index]
        }
        func isDigit(_ byte: UInt8) -> Bool { byte >= 48 && byte <= 57 }
        guard isDigit(next()), isDigit(next()), isDigit(next()), isDigit(next()),
              next() == 45, // "-"
              isDigit(next()), isDigit(next()),
              next() == 45, // "-"
              isDigit(next()), isDigit(next()),
              next() == 46, // "."
              next() == 109, // "m"
              next() == 100  // "d"
        else { return nil }
        return String(fileName.dropLast(3))
    }

    /// Matches an exact `^## \d{2}:\d{2}:\d{2}$` heading and returns `HH:mm:ss`.
    private static func timestampHeading(from line: Substring) -> String? {
        let bytes = line.utf8
        guard bytes.count == 11 else { return nil }
        var index = bytes.startIndex
        func next() -> UInt8 {
            defer { index = bytes.index(after: index) }
            return bytes[index]
        }
        func isDigit(_ byte: UInt8) -> Bool { byte >= 48 && byte <= 57 }
        guard next() == 35, next() == 35, next() == 32, // "## "
              isDigit(next()), isDigit(next()),
              next() == 58, // ":"
              isDigit(next()), isDigit(next()),
              next() == 58, // ":"
              isDigit(next()), isDigit(next())
        else { return nil }
        return String(line.dropFirst(3))
    }

    /// Searches saved dictations across daily logs without blocking the caller.
    static func search(
        query: String,
        limit: Int = 200,
        completion: @escaping @MainActor ([DictationHistoryEntry]) -> Void
    ) {
        writer.search(query: query, limit: limit, completion: completion)
    }

    static func search(query: String, limit: Int = 200) async -> [DictationHistoryEntry] {
        await writer.search(query: query, limit: limit)
    }

    /// Deletes every stored transcript without waiting on disk on the caller.
    static func deleteAll(completion: @escaping @MainActor (Result<Void, Error>) -> Void) {
        writer.deleteAll(completion: completion)
    }

    fileprivate static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
}

/// Owns disk operations for one history folder. Writes, reads, and deletion
/// share a serial queue so searches and deletions observe earlier writes cleanly.
final class DictationHistoryWriter {
    private let folder: URL
    private let queue: DispatchQueue

    init(
        folder: URL,
        queue: DispatchQueue = DispatchQueue(label: "app.talix.localflow.history", qos: .utility)
    ) {
        self.folder = folder
        self.queue = queue
    }

    func record(_ text: String, at date: Date = Date()) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        queue.async {
            self.append(DictationHistory.entry(for: trimmed, at: date), toFileFor: date)
        }
    }

    /// Reads non-symlink `YYYY-MM-DD.md` logs newest-day first, filters entries
    /// case-insensitively on the trimmed query (empty query returns the most
    /// recent `limit` entries), stops once `limit` matches are collected, and
    /// delivers results on `@MainActor`.
    func search(
        query: String,
        limit: Int = 200,
        completion: @escaping @MainActor ([DictationHistoryEntry]) -> Void
    ) {
        guard limit > 0 else {
            DispatchQueue.main.async { completion([]) }
            return
        }
        queue.async {
            let entries = self.readMatchingEntries(query: query, limit: limit)
            DispatchQueue.main.async { completion(entries) }
        }
    }

    func search(query: String, limit: Int = 200) async -> [DictationHistoryEntry] {
        await withCheckedContinuation { continuation in
            search(query: query, limit: limit) { entries in
                continuation.resume(returning: entries)
            }
        }
    }

    /// Completion runs on the main queue after all earlier records are removed.
    /// Records submitted after this call may create a new history folder.
    func deleteAll(completion: @escaping @MainActor (Result<Void, Error>) -> Void) {
        queue.async {
            let result: Result<Void, Error>
            do {
                try FileManager.default.removeItem(at: self.folder)
                result = .success(())
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                result = .success(())
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    /// Removes daily logs older than `days` calendar days, counting today as
    /// day one, and completes on the main queue after earlier records. Only
    /// regular `YYYY-MM-DD.md` files with a real date are removed; a value
    /// outside `DictationHistory.expiryDayOptions` disables expiry.
    func prune(
        keepingDays days: Int,
        now: Date = Date(),
        completion: @escaping @MainActor (Result<Void, Error>) -> Void = { _ in }
    ) {
        guard DictationHistory.expiryDayOptions.contains(days) else {
            DispatchQueue.main.async { completion(.success(())) }
            return
        }
        queue.async {
            let result = Result { try self.removeLogs(olderThanDays: days, now: now) }
            DispatchQueue.main.async { completion(result) }
        }
    }

    private func removeLogs(olderThanDays days: Int, now: Date) throws {
        let fm = FileManager.default
        let calendar = Calendar.current
        guard let oldestKept = calendar.date(byAdding: .day, value: -(days - 1), to: calendar.startOfDay(for: now))
        else { return }
        let oldestKeptDay = DictationHistory.dayFormatter.string(from: oldestKept)

        // lstat, so a symlinked folder is refused rather than followed.
        let folderType: FileAttributeType?
        do {
            folderType = try fm.attributesOfItem(atPath: folder.path)[.type] as? FileAttributeType
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return
        }
        guard folderType == .typeDirectory else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: folder.path])
        }

        let expired = try PrivateStorage.nonSymlinkContents(of: folder, keys: [.isRegularFileKey]) { url, values in
            guard values.isRegularFile == true,
                  let day = DictationHistory.day(fromFileName: url.lastPathComponent),
                  DictationHistory.dayFormatter.date(from: day).map(DictationHistory.dayFormatter.string(from:)) == day
            else { return false }
            return day < oldestKeptDay
        }

        var firstError: Error?
        for file in expired {
            do {
                // Re-check right before removal in case the entry was swapped.
                guard try fm.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType == .typeRegular
                else { continue }
                let header = Data("# Dictations \(file.deletingPathExtension().lastPathComponent)\n".utf8)
                let handle = try FileHandle(forReadingFrom: file)
                defer { try? handle.close() }
                guard try handle.read(upToCount: header.count) == header else { continue }
                try fm.removeItem(at: file)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                continue
            } catch {
                DiagLog.log("could not expire dictation history file %@: %@", file.lastPathComponent, error.localizedDescription)
                firstError = firstError ?? error
            }
        }
        if let firstError { throw firstError }
    }

    private func readMatchingEntries(query: String, limit: Int) -> [DictationHistoryEntry] {
        let folderValues = try? folder.resourceValues(forKeys: [.isSymbolicLinkKey])
        guard folderValues?.isSymbolicLink != true else { return [] }

        let dayFiles: [(url: URL, day: String)]
        do {
            let urls = try PrivateStorage.nonSymlinkContents(
                of: folder,
                keys: [.isRegularFileKey]
            ) { url, values in
                values.isRegularFile == true && DictationHistory.day(fromFileName: url.lastPathComponent) != nil
            }
            dayFiles = urls
                .compactMap { url in
                    DictationHistory.day(fromFileName: url.lastPathComponent).map { (url: url, day: $0) }
                }
                .sorted { $0.day > $1.day }
        } catch {
            DiagLog.log("could not list dictation history: %@", error.localizedDescription)
            return []
        }

        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var matches: [DictationHistoryEntry] = []
        matches.reserveCapacity(min(limit, 64))

        for file in dayFiles {
            let markdown: String
            do {
                markdown = try String(contentsOf: file.url, encoding: .utf8)
            } catch {
                DiagLog.log("could not read dictation history file %@: %@", file.url.lastPathComponent, error.localizedDescription)
                continue
            }

            let entries = DictationHistory.parseEntries(from: markdown, day: file.day)
            for entry in entries {
                if trimmedQuery.isEmpty || entry.text.localizedCaseInsensitiveContains(trimmedQuery) {
                    matches.append(entry)
                    if matches.count >= limit {
                        return matches
                    }
                }
            }
        }

        return matches
    }

    private func append(_ entry: String, toFileFor date: Date) {
        let fm = FileManager.default
        let file = folder.appendingPathComponent(DictationHistory.fileName(for: date))
        do {
            if !fm.fileExists(atPath: folder.path) {
                // Owner-only: a dictation log is as private as the dictations.
                try PrivateStorage.createPrivateDirectory(at: folder)
            }
            guard fm.fileExists(atPath: file.path) else {
                let header = "# Dictations \(DictationHistory.dayFormatter.string(from: date))\n\n"
                try PrivateStorage.writePrivateAtomically(Data((header + entry).utf8), to: file)
                return
            }
            // Append without reading the whole day back into memory.
            try PrivateStorage.append(Data(entry.utf8), to: file)
        } catch {
            DiagLog.log("could not write dictation history: %@", error.localizedDescription)
        }
    }
}
