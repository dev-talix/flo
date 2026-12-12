import XCTest
@testable import LocalFlow

/// Daily-log rendering and disk operations under disposable temporary folders.
final class DictationHistoryTests: XCTestCase {
    private func date(_ iso: String) -> Date {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.date(from: iso)!
    }

    func testFileNameIsOnePerCalendarDay() {
        XCTAssertEqual(DictationHistory.fileName(for: date("2026-08-08 09:14:22")), "2026-08-08.md")
        XCTAssertEqual(DictationHistory.fileName(for: date("2026-08-08 23:59:59")), "2026-08-08.md")
        XCTAssertEqual(DictationHistory.fileName(for: date("2026-12-31 00:00:01")), "2026-12-31.md")
    }

    func testEntryIsATimestampedMarkdownSection() {
        XCTAssertEqual(
            DictationHistory.entry(for: "Ship it.", at: date("2026-08-08 09:14:22")),
            "## 09:14:22\n\nShip it.\n\n")
    }

    func testEntryPreservesMultiLineFormattingVerbatim() {
        let dictation = "1. Review the PR.\n2. Merge it."
        XCTAssertEqual(
            DictationHistory.entry(for: dictation, at: date("2026-08-08 14:02:00")),
            "## 14:02:00\n\n1. Review the PR.\n2. Merge it.\n\n")
    }

    func testHistoryFolderStaysOutOfICloudSyncedDocuments() {
        // ~/Documents is iCloud-synced on most Macs; transcripts must not
        // leave the machine.
        let path = DictationHistory.folder.path
        XCTAssertTrue(path.contains("Application Support/LocalFlow/History"), path)
        XCTAssertFalse(path.contains("/Documents/"), path)
    }

    func testDeletionWaitsForPendingRecordsAndDoesNotResurrectHistory() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("History")
        let queue = DispatchQueue(label: "DictationHistoryTests.pending")
        let writer = DictationHistoryWriter(folder: folder, queue: queue)
        queue.suspend()
        writer.record("Pending first dictation.")
        writer.record("Pending second dictation.")
        let deleted = expectation(description: "queued history deleted")

        writer.deleteAll { result in
            if case .failure(let error) = result { XCTFail("Deletion failed: \(error)") }
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
            deleted.fulfill()
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        queue.resume()

        await fulfillment(of: [deleted], timeout: 3)
        queue.sync {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testNewRecordAfterDeletionCreatesOnlyNewHistory() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("History")
        let queue = DispatchQueue(label: "DictationHistoryTests.new-record")
        let writer = DictationHistoryWriter(folder: folder, queue: queue)
        let recordedAt = date("2026-08-08 09:14:22")
        writer.record("Old dictation.", at: recordedAt)
        let deleted = expectation(description: "old history deleted")
        writer.deleteAll { result in
            if case .failure(let error) = result { XCTFail("Deletion failed: \(error)") }
            deleted.fulfill()
        }
        await fulfillment(of: [deleted], timeout: 3)

        writer.record("New dictation.", at: recordedAt)
        queue.sync {}

        let contents = try String(contentsOf: folder.appendingPathComponent("2026-08-08.md"))
        XCTAssertEqual(contents, "# Dictations 2026-08-08\n\n## 09:14:22\n\nNew dictation.\n\n")
    }

    func testDeletingMissingHistorySucceedsRepeatedly() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("History")
        let writer = DictationHistoryWriter(folder: folder)
        for _ in 0..<2 {
            let deleted = expectation(description: "missing history is already deleted")
            writer.deleteAll { result in
                if case .failure(let error) = result { XCTFail("Deletion failed: \(error)") }
                deleted.fulfill()
            }
            await fulfillment(of: [deleted], timeout: 3)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testDeletionReportsDiskFailureAndAllowsRetry() async throws {
        let root = try temporaryDirectory()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
            try? FileManager.default.removeItem(at: root)
        }
        let folder = root.appendingPathComponent("History")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let file = folder.appendingPathComponent("test.md")
        try "Saved dictation.".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
        let writer = DictationHistoryWriter(folder: folder)
        let failed = expectation(description: "deletion fails visibly")

        writer.deleteAll { result in
            if case .success = result { XCTFail("Expected a filesystem permission failure") }
            failed.fulfill()
        }
        await fulfillment(of: [failed], timeout: 3)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        let retried = expectation(description: "deletion retry succeeds")
        writer.deleteAll { result in
            if case .failure(let error) = result { XCTFail("Retry failed: \(error)") }
            retried.fulfill()
        }
        await fulfillment(of: [retried], timeout: 3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    @MainActor
    func testSettingsModelReportsHistoryDeletionFailureWithoutBlockingTheUI() async throws {
        let root = try temporaryDirectory()
        let defaultsName = "LocalFlow.DictationHistoryTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsName)!
        defer {
            defaults.removePersistentDomain(forName: defaultsName)
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
            try? FileManager.default.removeItem(at: root)
        }
        let folder = root.appendingPathComponent("History")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
        let queue = DispatchQueue(label: "DictationHistoryTests.settings")
        let writer = DictationHistoryWriter(folder: folder, queue: queue)
        let application = SettingsApplication(
            defaults: defaults,
            supportedWhisperModels: ["test-model"],
            defaultWhisperModel: "test-model",
            effects: .init(
                applyHotkey: { _ in },
                reloadWhisperModel: { _ in },
                selectMicrophone: { _ in },
                applyAutomaticUpdates: { _ in }
            ),
            loginItem: .init(isEnabled: { false }, setEnabled: { _ in })
        )
        let model = SettingsModel(settingsApplication: application, historyWriter: writer)
        queue.suspend()

        model.deleteHistory()
        XCTAssertTrue(model.deletingHistory)
        XCTAssertNil(model.lastIssue)
        // A queue barrier schedules the check after the deletion callback.
        let reported = expectation(description: "settings displays deletion failure")
        queue.async {
            DispatchQueue.main.async {
                XCTAssertFalse(model.deletingHistory)
                XCTAssertEqual(model.lastIssue?.summary, "Couldn't delete dictation history")
                XCTAssertTrue(model.lastIssue?.details.contains("Try again") == true)
                reported.fulfill()
            }
        }
        queue.resume()
        await fulfillment(of: [reported], timeout: 3)
    }

    func testParseEntriesHandlesEmptyAndHeaderOnlyFiles() {
        XCTAssertEqual(DictationHistory.parseEntries(from: "", day: "2026-08-08"), [])
        XCTAssertEqual(DictationHistory.parseEntries(from: "   \n\n  ", day: "2026-08-08"), [])
        XCTAssertEqual(
            DictationHistory.parseEntries(from: "# Dictations 2026-08-08\n\n", day: "2026-08-08"),
            []
        )
    }

    func testParseEntriesReturnsSingleAndMultipleEntriesNewestFirst() {
        let single = "# Dictations 2026-08-08\n\n## 09:14:22\n\nShip it.\n\n"
        XCTAssertEqual(
            DictationHistory.parseEntries(from: single, day: "2026-08-08"),
            [
                DictationHistoryEntry(
                    id: "2026-08-08-09:14:22-0",
                    day: "2026-08-08",
                    time: "09:14:22",
                    text: "Ship it."
                )
            ]
        )

        let multiple = """
        # Dictations 2026-08-08

        ## 09:14:22

        First dictation.

        ## 14:02:00

        Second dictation.

        ## 14:02:00

        Third dictation in same second.

        """
        let parsed = DictationHistory.parseEntries(from: multiple, day: "2026-08-08")
        XCTAssertEqual(parsed.map(\.time), ["14:02:00", "14:02:00", "09:14:22"])
        XCTAssertEqual(parsed.map(\.text), [
            "Third dictation in same second.",
            "Second dictation.",
            "First dictation.",
        ])
        XCTAssertEqual(Set(parsed.map(\.id)).count, 3)
    }

    func testParseEntriesPreservesMultiLineAndHashPrefixedLinesVerbatim() {
        let markdown = """
        # Dictations 2026-08-08

        ## 10:00:00

        # Release checklist
        ## Pre-flight
        ## 10:00:00 not a section heading
        ### 10:00:00
        ## 9:00:00

        1. Run tests
        2. Tag release

        ## 11:30:45

        Done.

        """
        let entries = DictationHistory.parseEntries(from: markdown, day: "2026-08-08")
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries[0].time, "11:30:45")
        XCTAssertEqual(entries[0].text, "Done.")
        XCTAssertEqual(entries[1].time, "10:00:00")
        XCTAssertEqual(
            entries[1].text,
            """
            # Release checklist
            ## Pre-flight
            ## 10:00:00 not a section heading
            ### 10:00:00
            ## 9:00:00

            1. Run tests
            2. Tag release
            """
        )

        let crlf = "# Dictations 2026-08-08\r\n\r\n## 12:00:00\r\n\r\nLine 1\r\n# Line 2\r\n\r\n"
        let crlfEntries = DictationHistory.parseEntries(from: crlf, day: "2026-08-08")
        XCTAssertEqual(crlfEntries.map(\.text), ["Line 1\n# Line 2"])
    }

    func testParseEntriesSkipsEmptySections() {
        let markdown = "## 09:00:00\n\n## 09:05:00\n\nActual note.\n\n## 09:10:00\n\n"
        let entries = DictationHistory.parseEntries(from: markdown, day: "2026-08-08")
        XCTAssertEqual(entries.map(\.time), ["09:05:00"])
        XCTAssertEqual(entries.map(\.text), ["Actual note."])
    }

    func testSearchOrdersCrossDayReverseChronologicallyAndDeliversOnMainActor() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("History")
        let writer = DictationHistoryWriter(
            folder: folder,
            queue: DispatchQueue(label: "DictationHistoryTests.search-order")
        )
        writer.record("Monday morning", at: date("2026-08-08 08:00:00"))
        writer.record("Monday evening", at: date("2026-08-08 19:30:00"))
        writer.record("Tuesday noon", at: date("2026-08-09 12:00:00"))
        writer.record("Wednesday early", at: date("2026-08-10 07:15:00"))
        writer.record("Wednesday late", at: date("2026-08-10 21:45:00"))

        let callbackDone = expectation(description: "search callback delivered on main thread")
        var callbackEntries: [DictationHistoryEntry] = []
        writer.search(query: "") { entries in
            XCTAssertTrue(Thread.isMainThread)
            callbackEntries = entries
            callbackDone.fulfill()
        }
        await fulfillment(of: [callbackDone], timeout: 3)

        let expected = [
            "Wednesday late",
            "Wednesday early",
            "Tuesday noon",
            "Monday evening",
            "Monday morning",
        ]
        XCTAssertEqual(callbackEntries.map(\.text), expected)
        XCTAssertEqual(callbackEntries.map(\.day), [
            "2026-08-10", "2026-08-10", "2026-08-09", "2026-08-08", "2026-08-08"
        ])

        let asyncEntries = await writer.search(query: "   ")
        XCTAssertEqual(asyncEntries, callbackEntries)
    }

    func testSearchFiltersCaseInsensitivelyAndCapsAtLimit() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("History")
        let writer = DictationHistoryWriter(
            folder: folder,
            queue: DispatchQueue(label: "DictationHistoryTests.search-filter")
        )
        writer.record("Ship alpha release", at: date("2026-08-08 09:00:00"))
        writer.record("Buy groceries", at: date("2026-08-08 10:00:00"))
        writer.record("SHIP beta build", at: date("2026-08-09 11:00:00"))
        writer.record("Ready to ship gamma", at: date("2026-08-10 12:00:00"))
        writer.record("ship delta now", at: date("2026-08-10 13:00:00"))

        let filtered = await writer.search(query: "  sHiP  ")
        XCTAssertEqual(filtered.map(\.text), [
            "ship delta now",
            "Ready to ship gamma",
            "SHIP beta build",
            "Ship alpha release",
        ])

        let capped = await writer.search(query: "ship", limit: 2)
        XCTAssertEqual(capped.map(\.text), [
            "ship delta now",
            "Ready to ship gamma",
        ])

        let emptyLimit = await writer.search(query: "", limit: 0)
        XCTAssertEqual(emptyLimit, [])

        let noMatches = await writer.search(query: "nonexistent-phrase")
        XCTAssertEqual(noMatches, [])
    }

    func testSearchIgnoresNonMatchingFilesDirectoriesAndSymlinks() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("History")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let externalSecret = root.appendingPathComponent("secret.md")
        try "# Dictations 2026-08-10\n\n## 12:00:00\n\nSecret outside folder\n\n"
            .write(to: externalSecret, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("2026-08-10.md"),
            withDestinationURL: externalSecret
        )
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("2026-08-12.md"),
            withDestinationURL: root.appendingPathComponent("missing.md")
        )
        try FileManager.default.createDirectory(
            at: folder.appendingPathComponent("2026-08-11.md"),
            withIntermediateDirectories: true
        )
        try "## 10:00:00\n\nIgnored notes\n\n"
            .write(to: folder.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)
        try "## 10:00:00\n\nIgnored txt\n\n"
            .write(to: folder.appendingPathComponent("2026-08-09.txt"), atomically: true, encoding: .utf8)
        try "## 10:00:00\n\nIgnored short date\n\n"
            .write(to: folder.appendingPathComponent("2026-8-9.md"), atomically: true, encoding: .utf8)

        let writer = DictationHistoryWriter(
            folder: folder,
            queue: DispatchQueue(label: "DictationHistoryTests.search-symlinks")
        )
        writer.record("Valid saved dictation", at: date("2026-08-08 09:30:00"))

        let results = await writer.search(query: "")
        XCTAssertEqual(results.map(\.day), ["2026-08-08"])
        XCTAssertEqual(results.map(\.text), ["Valid saved dictation"])
    }

    func testSearchReturnsEmptyForMissingFolderAndAfterDeleteAll() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("History")
        let writer = DictationHistoryWriter(
            folder: folder,
            queue: DispatchQueue(label: "DictationHistoryTests.search-delete")
        )

        let initial = await writer.search(query: "")
        XCTAssertEqual(initial, [])

        writer.record("Temporary note", at: date("2026-08-08 09:00:00"))
        let beforeDelete = await writer.search(query: "temporary")
        XCTAssertEqual(beforeDelete.map(\.text), ["Temporary note"])

        let deleted = expectation(description: "history deleted")
        writer.deleteAll { result in
            if case .failure(let error) = result { XCTFail("Deletion failed: \(error)") }
            deleted.fulfill()
        }
        await fulfillment(of: [deleted], timeout: 3)

        let afterDelete = await writer.search(query: "")
        XCTAssertEqual(afterDelete, [])
    }

    @MainActor
    func testSettingsModelSearchesHistoryAndRefreshesAfterDeleteHistory() async throws {
        let root = try temporaryDirectory()
        let defaultsName = "LocalFlow.DictationHistoryTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsName)!
        defer {
            defaults.removePersistentDomain(forName: defaultsName)
            try? FileManager.default.removeItem(at: root)
        }
        let folder = root.appendingPathComponent("History")
        let queue = DispatchQueue(label: "DictationHistoryTests.settings-search")
        let writer = DictationHistoryWriter(folder: folder, queue: queue)
        writer.record("Design review notes", at: date("2026-08-08 10:00:00"))
        writer.record("Deploy checklist", at: date("2026-08-09 11:00:00"))

        let application = SettingsApplication(
            defaults: defaults,
            supportedWhisperModels: ["test-model"],
            defaultWhisperModel: "test-model",
            effects: .init(
                applyHotkey: { _ in },
                reloadWhisperModel: { _ in },
                selectMicrophone: { _ in },
                applyAutomaticUpdates: { _ in }
            ),
            loginItem: .init(isEnabled: { false }, setEnabled: { _ in })
        )
        let model = SettingsModel(settingsApplication: application, historyWriter: writer)

        model.searchHistory(query: "deploy")
        await waitUntil { !model.searchingHistory && model.historySearchResults.count == 1 }
        XCTAssertEqual(model.historySearchResults.map(\.text), ["Deploy checklist"])

        model.deleteHistory()
        await waitUntil { !model.deletingHistory && !model.searchingHistory && model.historySearchResults.isEmpty }
        XCTAssertEqual(model.historySearchResults, [])
    }

    func testPruneKeepsTodayAndPreviousDaysForEachOption() async throws {
        let now = date("2026-03-10 00:30:00")
        for days in DictationHistory.expiryDayOptions {
            let root = try temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let folder = root.appendingPathComponent("History")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let names = [-1, 0, 1, days - 1, days, days + 40].map { offset in
                DictationHistory.fileName(for: Calendar.current.date(byAdding: .day, value: -offset, to: now)!)
            }
            for name in names { try writeLog(name, in: folder) }

            try await prune(DictationHistoryWriter(folder: folder), keepingDays: days, now: now)

            XCTAssertEqual(try logNames(in: folder), Set(names.prefix(4)), "\(days) days")
        }
    }

    func testPruneCountsCalendarDaysAcrossMonthBoundaries() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("History")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        for name in ["2026-03-03.md", "2026-03-04.md", "2026-03-10.md", "2026-02-28.md"] {
            try writeLog(name, in: folder)
        }

        try await prune(DictationHistoryWriter(folder: folder), keepingDays: 7, now: date("2026-03-10 23:59:59"))

        XCTAssertEqual(try logNames(in: folder), ["2026-03-04.md", "2026-03-10.md"])
    }

    func testPruneTreatsUnsupportedDayCountsAsDisabled() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("History")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try writeLog("2000-01-01.md", in: folder)
        let writer = DictationHistoryWriter(folder: folder)

        for days in [0, -7, 1, 14, 365, Int.min, Int.max] {
            try await prune(writer, keepingDays: days, now: date("2026-08-10 12:00:00"))
        }

        XCTAssertEqual(try logNames(in: folder), ["2000-01-01.md"])
    }

    func testPruneRemovesOnlyExpiredDailyLogs() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("History")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let outside = root.appendingPathComponent("outside.md")
        try "My notes".write(to: folder.appendingPathComponent("2001-01-01.md"), atomically: true, encoding: .utf8)
        try "Not history.".write(to: outside, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("2020-01-02.md"),
            withDestinationURL: outside
        )
        try FileManager.default.createDirectory(
            at: folder.appendingPathComponent("2020-01-03.md"),
            withIntermediateDirectories: false
        )
        for name in [
            "2020-01-01.md", "notes.md", "2020-01-04.txt", "2020-1-5.md",
            "2020-13-01.md", "2020-02-30.md", "0000-00-00.md", ".2020-01-06.md", "2026-08-10.md",
        ] {
            try writeLog(name, in: folder)
        }

        try await prune(DictationHistoryWriter(folder: folder), keepingDays: 30, now: date("2026-08-10 12:00:00"))

        XCTAssertEqual(try logNames(in: folder), [
            "2001-01-01.md", "2020-01-02.md", "2020-01-03.md", "notes.md", "2020-01-04.txt", "2020-1-5.md",
            "2020-13-01.md", "2020-02-30.md", "0000-00-00.md", ".2020-01-06.md", "2026-08-10.md",
        ])
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "Not history.")
    }

    func testPruneRefusesSymlinkedFolder() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("Elsewhere")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try writeLog("2000-01-01.md", in: target)
        let folder = root.appendingPathComponent("History")
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: target)

        do {
            try await prune(DictationHistoryWriter(folder: folder), keepingDays: 7, now: date("2026-08-10 12:00:00"))
            XCTFail("Expected a symlinked history folder to be refused")
        } catch {}

        XCTAssertEqual(try logNames(in: target), ["2000-01-01.md"])
    }

    func testPruneSucceedsWhenFolderIsMissing() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("History")

        try await prune(DictationHistoryWriter(folder: folder), keepingDays: 7, now: date("2026-08-10 12:00:00"))

        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testPruneRunsAfterPendingRecordsAndCompletesOnMainThread() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("History")
        let queue = DispatchQueue(label: "DictationHistoryTests.prune-order")
        let writer = DictationHistoryWriter(folder: folder, queue: queue)
        queue.suspend()
        writer.record("Old dictation.", at: date("2026-07-01 09:00:00"))
        writer.record("Recent dictation.", at: date("2026-08-04 09:00:00"))
        let pruned = expectation(description: "expired history pruned")

        writer.prune(keepingDays: 7, now: date("2026-08-10 12:00:00")) { result in
            XCTAssertTrue(Thread.isMainThread)
            if case .failure(let error) = result { XCTFail("Prune failed: \(error)") }
            pruned.fulfill()
        }
        queue.resume()
        await fulfillment(of: [pruned], timeout: 3)

        XCTAssertEqual(try logNames(in: folder), ["2026-08-04.md"])
    }

    func testPruneReportsDiskFailureAndKeepsFiles() async throws {
        let root = try temporaryDirectory()
        let folder = root.appendingPathComponent("History")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try writeLog("2000-01-01.md", in: folder)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)

        do {
            try await prune(DictationHistoryWriter(folder: folder), keepingDays: 7, now: date("2026-08-10 12:00:00"))
            XCTFail("Expected a filesystem permission failure")
        } catch {}

        XCTAssertEqual(try logNames(in: folder), ["2000-01-01.md"])
    }

    private func prune(_ writer: DictationHistoryWriter, keepingDays days: Int, now: Date) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            writer.prune(keepingDays: days, now: now) { continuation.resume(with: $0) }
        }
    }

    private func writeLog(_ name: String, in folder: URL) throws {
        try "# Dictations \(name.dropLast(3))\n\n## 09:00:00\n\nSaved dictation.\n\n"
            .write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    private func logNames(in folder: URL) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: folder.path))
    }

    @MainActor
    private func waitUntil(
        _ condition: () -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        for _ in 0..<200 {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for condition", file: file, line: line)
    }

    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DictationHistoryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

}
