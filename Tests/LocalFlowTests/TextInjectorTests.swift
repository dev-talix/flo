import XCTest
import AppKit
@testable import LocalFlow

final class TextInjectorTests: XCTestCase {
    @MainActor
    func testSelectionReadsFocusedTextWithoutPostingCopyOrUsingClipboard() throws {
        let element = AXUIElementCreateApplication(getpid())
        var attributes: [String] = []
        var results: [Result<String?, TextInjector.SelectionError>] = []
        TextInjector.copySelection(isSecureInputEnabled: { false }, focusedApplication: { element }, readAttribute: { _, attribute in
            attributes.append(attribute as String)
            if attribute as String == kAXSelectedTextAttribute {
                return (.success, "Selected words." as CFString)
            }
            return (.success, element)
        }, completion: { results.append($0) })

        XCTAssertEqual(attributes, [kAXFocusedUIElementAttribute, kAXSelectedTextAttribute])
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(try results[0].get(), "Selected words.")
    }

    @MainActor
    func testEmptySelectionAllowsGenerationButUnsupportedSelectionFails() throws {
        let element = AXUIElementCreateApplication(getpid())
        for (error, value, expected) in [
            (AXError.success, "" as CFTypeRef?, Result<String?, TextInjector.SelectionError>.success(nil)),
            (AXError.noValue, nil, .success(nil)),
            (AXError.attributeUnsupported, nil, .failure(.unavailable)),
            (AXError.cannotComplete, nil, .failure(.unavailable))
        ] {
            var result: Result<String?, TextInjector.SelectionError>?
            TextInjector.copySelection(isSecureInputEnabled: { false }, focusedApplication: { element }, readAttribute: { _, attribute in
                attribute as String == kAXSelectedTextAttribute ? (error, value) : (.success, element)
            }, completion: { result = $0 })
            XCTAssertEqual(result, expected)
        }
    }

    @MainActor
    func testMissingFocusOrInvalidAttributeDoesNotGenerateFromUnrelatedData() {
        let element = AXUIElementCreateApplication(getpid())
        for value: CFTypeRef? in [nil, "Unrelated clipboard contents" as CFString] {
            var result: Result<String?, TextInjector.SelectionError>?
            TextInjector.copySelection(isSecureInputEnabled: { false }, focusedApplication: { element }, readAttribute: { _, _ in
                (.success, value)
            }, completion: { result = $0 })
            XCTAssertEqual(result, .failure(.unavailable))
        }
    }

    @MainActor
    func testMissingFrontmostApplicationFailsWithoutReadingAnotherApp() {
        var result: Result<String?, TextInjector.SelectionError>?
        TextInjector.copySelection(isSecureInputEnabled: { false }, focusedApplication: { nil }, readAttribute: { _, _ in
            XCTFail("No app is available to read")
            return (.success, nil)
        }, completion: { result = $0 })
        XCTAssertEqual(result, .failure(.unavailable))
    }

    @MainActor
    func testPreparingElectronEnablesItsTreeOnlyWhenDisabled() {
        let element = AXUIElementCreateApplication(getpid())
        for (error, value, expectedWrites) in [
            (AXError.success, kCFBooleanFalse as CFTypeRef?, 1),
            (AXError.success, kCFBooleanTrue as CFTypeRef?, 0),
            (AXError.attributeUnsupported, nil, 0),
            (AXError.cannotComplete, nil, 0),
            (AXError.success, "unexpected" as CFTypeRef?, 0)
        ] {
            var writes = 0
            TextInjector.prepareSelectionAccess(focusedApplication: { element }, readAttribute: { app, attribute in
                XCTAssertTrue(CFEqual(app, element))
                XCTAssertEqual(attribute as String, "AXManualAccessibility")
                return (error, value)
            }, writeAttribute: { app, attribute, enabled in
                writes += 1
                XCTAssertTrue(CFEqual(app, element))
                XCTAssertEqual(attribute as String, "AXManualAccessibility")
                XCTAssertEqual(enabled as? Bool, true)
                return .success
            })
            XCTAssertEqual(writes, expectedWrites)
        }
    }

    @MainActor
    func testPreparationFailureDoesNotGenerateFromUnreadableSelection() {
        let element = AXUIElementCreateApplication(getpid())
        TextInjector.prepareSelectionAccess(focusedApplication: { element }, readAttribute: { _, _ in
            (.success, kCFBooleanFalse)
        }, writeAttribute: { _, _, _ in .cannotComplete })
        var result: Result<String?, TextInjector.SelectionError>?
        TextInjector.copySelection(isSecureInputEnabled: { false }, focusedApplication: { element }, readAttribute: { _, _ in
            (.noValue, nil)
        }, completion: { result = $0 })
        XCTAssertEqual(result, .failure(.unavailable))
    }

    @MainActor
    func testSecureInputDoesNotReadSelectionAttributes() throws {
        var result: Result<String?, TextInjector.SelectionError>?
        TextInjector.copySelection(isSecureInputEnabled: { true }, readAttribute: { _, _ in
            XCTFail("Secure fields must not be read")
            return (.failure, nil)
        }, completion: { result = $0 })
        XCTAssertNil(try XCTUnwrap(result).get())
    }

    @MainActor
    func testEmptyInputReportsFailureOnceWithoutDispatching() {
        var results: [TextInjector.InjectionResult] = []
        var dispatchCount = 0

        TextInjector.inject("", pasteboard: MemoryClipboard(), onDispatch: { dispatchCount += 1 }) {
            results.append($0)
        }

        XCTAssertEqual(results, [.dispatchFailed])
        XCTAssertEqual(dispatchCount, 0)
    }

    @MainActor
    func testDeliveryWarningsFitMenuWithoutTruncation() throws {
        XCTAssertNil(TextInjector.InjectionResult.dispatched.userFacingIssue)
        for result in [TextInjector.InjectionResult.clipboardChanged, .dispatchFailed, .targetChanged] {
            let issue = try XCTUnwrap(result.userFacingIssue)
            XCTAssertEqual(issue.menuSummary, issue.summary)
            XCTAssertFalse(issue.details.isEmpty)
        }
    }

    // MARK: - Receipt-based clipboard restore

    @MainActor
    func testRestoreDelayHonorsFloorAndGrace() {
        let timing = TextInjector.RestoreTiming.standard
        XCTAssertEqual(TextInjector.restoreDelay(sinceDispatch: 0.1, timing: timing), 2.4, accuracy: 1e-9)
        XCTAssertEqual(TextInjector.restoreDelay(sinceDispatch: 2.4, timing: timing), 0.2, accuracy: 1e-9)
        XCTAssertEqual(TextInjector.restoreDelay(sinceDispatch: 5, timing: timing), 0.2, accuracy: 1e-9)
    }

    @MainActor
    func testFirstReadSuppliesTextAndMovesRestoreToGraceAfterFloor() throws {
        let harness = PasteHarness(test: self)
        harness.inject("dictated")

        XCTAssertEqual(harness.scheduled.map(\.delay), [10])
        let changeCount = harness.board.changeCount
        harness.time += 0.5
        // An in-process read reaches the provider synchronously.
        XCTAssertEqual(harness.board.string(forType: .string), "dictated")
        XCTAssertEqual(harness.board.changeCount, changeCount, "supplying promised data must not look like a copy")
        XCTAssertEqual(harness.scheduled.map(\.delay), [10, 2.0])
        XCTAssertTrue(harness.scheduled[0].work.isCancelled)
        XCTAssertTrue(harness.results.isEmpty)

        harness.time += 2.0
        harness.scheduled[1].work.perform()

        XCTAssertEqual(harness.board.string(forType: .string), "user clipboard")
        XCTAssertEqual(harness.results, [.dispatched])
        XCTAssertEqual(harness.names, [.pasteDispatched, .pasteboardRead, .clipboardWindowResolved])
        let read = try XCTUnwrap(harness.events.events.first { $0.name == .pasteboardRead })
        XCTAssertEqual(try XCTUnwrap(read.fields["readLatencyMs"]), 500, accuracy: 1e-6)
        let resolved = try XCTUnwrap(harness.events.events.last)
        XCTAssertEqual(resolved.status, .unchangedClipboard)
        XCTAssertEqual(resolved.fields["readObserved"], 1)
        XCTAssertEqual(try XCTUnwrap(resolved.fields["restoreDelayMs"]), 2500, accuracy: 1e-6)
    }

    @MainActor
    func testUnreadTextRestoresAtCeiling() throws {
        let harness = PasteHarness(test: self)
        harness.inject("dictated")

        harness.time += 10
        try XCTUnwrap(harness.scheduled.first).work.perform()

        XCTAssertEqual(harness.board.string(forType: .string), "user clipboard")
        XCTAssertEqual(harness.results, [.dispatched])
        XCTAssertEqual(harness.scheduled.count, 1)
        let resolved = try XCTUnwrap(harness.events.events.last)
        XCTAssertEqual(resolved.name, .clipboardWindowResolved)
        XCTAssertEqual(resolved.fields["readObserved"], 0)
        XCTAssertEqual(try XCTUnwrap(resolved.fields["restoreDelayMs"]), 10_000, accuracy: 1e-6)
    }

    @MainActor
    func testUserCopyBeforeRestoreKeepsTheirClipboard() throws {
        let harness = PasteHarness(test: self)
        harness.inject("dictated")

        harness.board.clearContents()
        harness.board.setString("copied meanwhile", forType: .string)
        try XCTUnwrap(harness.scheduled.first).work.perform()

        XCTAssertEqual(harness.board.string(forType: .string), "copied meanwhile")
        XCTAssertEqual(harness.results, [.clipboardChanged])
        XCTAssertEqual(harness.events.events.last?.status, .changedClipboard)
    }

    @MainActor
    func testSupersedingInjectionKeepsFirstSnapshotAndResolvesEarlierOne() throws {
        let harness = PasteHarness(test: self)
        harness.inject("first")
        XCTAssertEqual(harness.board.string(forType: .string), "first")
        let firstRestore = try XCTUnwrap(harness.scheduled.last)

        harness.inject("second")

        XCTAssertEqual(harness.results, [.dispatched])
        XCTAssertTrue(firstRestore.work.isCancelled)
        XCTAssertEqual(harness.board.string(forType: .string), "second")
        try XCTUnwrap(harness.scheduled.last).work.perform()

        XCTAssertEqual(harness.board.string(forType: .string), "user clipboard")
        XCTAssertEqual(harness.results, [.dispatched, .dispatched])
        let resolved = harness.events.events.filter { $0.name == .clipboardWindowResolved }
        XCTAssertEqual(resolved.map { $0.fields["readObserved"] }, [1, 1])
    }

    @MainActor
    func testReadAfterRestoreIsIgnored() throws {
        let harness = PasteHarness(test: self)
        harness.inject("dictated")
        try XCTUnwrap(harness.scheduled.first).work.perform()
        let eventCount = harness.events.events.count

        XCTAssertEqual(harness.board.string(forType: .string), "user clipboard")
        TextInjector.restoreNow()

        XCTAssertEqual(harness.scheduled.count, 1)
        XCTAssertEqual(harness.events.events.count, eventCount)
        XCTAssertEqual(harness.results, [.dispatched])
    }

    @MainActor
    func testFailedPasteRestoresImmediatelyWithoutScheduling() {
        let harness = PasteHarness(test: self)
        harness.inject("dictated", postPaste: false)

        XCTAssertEqual(harness.board.string(forType: .string), "user clipboard")
        XCTAssertEqual(harness.results, [.dispatchFailed])
        XCTAssertTrue(harness.scheduled.isEmpty)
        XCTAssertEqual(harness.names, [.pasteDispatched])
        XCTAssertEqual(harness.events.events.first?.status, .failed)
    }

    @MainActor
    func testDictationIsMarkedTransientForClipboardManagers() throws {
        let harness = PasteHarness(test: self)
        harness.inject("dictated")

        let types = try XCTUnwrap(harness.board.pasteboardItems?.first).types
        XCTAssertTrue(types.contains(TextInjector.transientType))
        XCTAssertTrue(types.contains(.string))
        XCTAssertNotNil(harness.board.receipt)
    }

    @MainActor
    func testAwaitingPasteboardReadLastsFromDispatchUntilTheRead() {
        let harness = PasteHarness(test: self)
        XCTAssertFalse(TextInjector.isAwaitingPasteboardRead)
        harness.inject("dictated")
        XCTAssertTrue(TextInjector.isAwaitingPasteboardRead)

        XCTAssertEqual(harness.board.string(forType: .string), "dictated")

        XCTAssertFalse(TextInjector.isAwaitingPasteboardRead)
    }

    @MainActor
    func testRestoreNowResolvesPendingRestoreOnce() {
        let harness = PasteHarness(test: self)
        harness.inject("dictated")

        TextInjector.restoreNow()
        TextInjector.restoreNow()

        XCTAssertEqual(harness.board.string(forType: .string), "user clipboard")
        XCTAssertEqual(harness.results, [.dispatched])
        XCTAssertTrue(harness.scheduled[0].work.isCancelled)
    }

    func testUTF16ChunksRoundTripWithoutSplittingSurrogatePairs() async {
        // Nine ASCII units followed by an emoji puts the high surrogate exactly
        // at a naive ten-unit boundary.
        let text = "123456789😀tail"
        let chunks = await TextInjector.utf16Chunks(text, maxUnits: 10)

        XCTAssertEqual(chunks.flatMap { $0 }, Array(text.utf16))
        XCTAssertTrue(chunks.allSatisfy { !$0.isEmpty && $0.count <= 10 })
        for chunk in chunks {
            XCTAssertFalse((0xD800 ... 0xDBFF).contains(chunk.last!))
            XCTAssertFalse((0xDC00 ... 0xDFFF).contains(chunk.first!))
        }
    }

    func testUTF16ChunksHandlesEmptyAndASCIIText() async {
        let empty = await TextInjector.utf16Chunks("")
        let ascii = await TextInjector.utf16Chunks("abcdefgh", maxUnits: 3)

        XCTAssertTrue(empty.isEmpty)
        XCTAssertEqual(ascii.map(\.count), [3, 3, 2])
        XCTAssertEqual(ascii.flatMap { $0 }, Array("abcdefgh".utf16))
    }

    // MARK: - Direct Accessibility insertion

    @MainActor
    func testDirectInsertSuccessSkipsClipboardAndInvokesCallbacksImmediately() {
        let board = MemoryClipboard()
        board.setString("user clipboard", forType: .string)
        let initialChangeCount = board.changeCount
        board.onSnapshot = { XCTFail("Direct insertion must not snapshot the clipboard") }

        let events = TraceEvents()
        let trace = DictationTrace(sink: { events.append($0) })
        var callbackOrder: [String] = []
        var insertedPayloads: [(String, TextInjector.CommandTarget?)] = []
        var results: [TextInjector.InjectionResult] = []

        DictationTrace.$current.withValue(trace) {
            TextInjector.inject(
                "hello direct",
                pasteboard: board,
                isSecureInputEnabled: { false },
                postPaste: { XCTFail("Direct insertion must not post Cmd+V"); return false },
                schedule: { _, _ in XCTFail("Direct insertion must not schedule clipboard restore") },
                directInsert: { text, target in
                    insertedPayloads.append((text, target))
                    return true
                },
                onReadyForNext: { callbackOrder.append("ready") },
                onDispatch: { callbackOrder.append("dispatch") },
                completion: { result in
                    callbackOrder.append("completion")
                    results.append(result)
                }
            )
        }

        XCTAssertEqual(insertedPayloads.count, 1)
        XCTAssertEqual(insertedPayloads[0].0, "hello direct")
        XCTAssertNil(insertedPayloads[0].1)
        XCTAssertEqual(results, [.dispatched])
        XCTAssertEqual(callbackOrder, ["dispatch", "completion", "ready"])
        XCTAssertEqual(board.changeCount, initialChangeCount)
        XCTAssertNil(board.receipt)
        XCTAssertEqual(board.string(forType: .string), "user clipboard")
        XCTAssertFalse(TextInjector.isAwaitingPasteboardRead)
        XCTAssertEqual(events.events.map(\.name), [.accessibilityDispatched])
        XCTAssertEqual(events.events.first?.status, .success)
    }

    @MainActor
    func testDirectInsertFallbackUsesClipboardAndCmdV() throws {
        let harness = PasteHarness(test: self)
        var directAttempts: [String] = []

        harness.inject("fallback text", directInsert: { text, _ in
            directAttempts.append(text)
            return false
        })

        XCTAssertEqual(directAttempts, ["fallback text"])
        XCTAssertEqual(harness.board.string(forType: .string), "fallback text")
        XCTAssertEqual(harness.scheduled.map(\.delay), [10, 2.5])
        try XCTUnwrap(harness.scheduled.last).work.perform()

        XCTAssertEqual(harness.board.string(forType: .string), "user clipboard")
        XCTAssertEqual(harness.results, [.dispatched])
        XCTAssertEqual(harness.names, [.pasteDispatched, .pasteboardRead, .clipboardWindowResolved])
    }

    @MainActor
    func testDirectInsertIsSkippedWhileAwaitingPasteboardRead() throws {
        let harness = PasteHarness(test: self)
        harness.inject("first")
        XCTAssertTrue(TextInjector.isAwaitingPasteboardRead)

        harness.inject("second", directInsert: { _, _ in
            XCTFail("Direct AX insertion must not run while awaiting a pasteboard read")
            return true
        })

        XCTAssertEqual(harness.board.string(forType: .string), "second")
        try XCTUnwrap(harness.scheduled.last).work.perform()
        XCTAssertEqual(harness.board.string(forType: .string), "user clipboard")
        XCTAssertEqual(harness.results, [.dispatched, .dispatched])
    }

    @MainActor
    func testDirectInsertDuringEarlierRestoreWindowPreservesPendingRestore() throws {
        let harness = PasteHarness(test: self)
        harness.inject("first via clipboard")
        XCTAssertEqual(harness.board.string(forType: .string), "first via clipboard")
        XCTAssertFalse(TextInjector.isAwaitingPasteboardRead)
        let firstRestore = try XCTUnwrap(harness.scheduled.last)
        let changeCountBeforeDirect = harness.board.changeCount

        var directTexts: [String] = []
        harness.inject("second via ax", directInsert: { text, _ in
            directTexts.append(text)
            return true
        })

        XCTAssertEqual(directTexts, ["second via ax"])
        XCTAssertEqual(harness.results, [.dispatched])
        XCTAssertFalse(firstRestore.work.isCancelled)
        XCTAssertEqual(harness.board.changeCount, changeCountBeforeDirect)

        firstRestore.work.perform()
        XCTAssertEqual(harness.board.string(forType: .string), "user clipboard")
        XCTAssertEqual(harness.results, [.dispatched, .dispatched])
    }

    @MainActor
    func testCommandTargetValidationFailurePreventsDirectInsert() {
        let board = MemoryClipboard()
        board.setString("user clipboard", forType: .string)
        let initialChangeCount = board.changeCount
        board.onSnapshot = { XCTFail("Invalid command target must not snapshot clipboard") }

        let target = makeCommandTarget()
        var results: [TextInjector.InjectionResult] = []
        var dispatchCount = 0
        var readyCount = 0

        TextInjector.inject(
            "rewritten",
            pasteboard: board,
            target: target,
            validateTarget: { _ in false },
            isSecureInputEnabled: { false },
            postPaste: { XCTFail("Invalid target must not post Cmd+V"); return false },
            directInsert: { _, _ in
                XCTFail("Direct insertion must not run when target validation fails")
                return true
            },
            onReadyForNext: { readyCount += 1 },
            onDispatch: { dispatchCount += 1 },
            completion: { results.append($0) }
        )

        XCTAssertEqual(results, [.targetChanged])
        XCTAssertEqual(dispatchCount, 0)
        XCTAssertEqual(readyCount, 1)
        XCTAssertEqual(board.changeCount, initialChangeCount)
        XCTAssertEqual(board.string(forType: .string), "user clipboard")
    }

    @MainActor
    func testValidCommandTargetUsesDirectInsertWithoutClipboard() {
        let board = MemoryClipboard()
        board.setString("user clipboard", forType: .string)
        board.onSnapshot = { XCTFail("Direct insertion must not snapshot clipboard") }

        let target = makeCommandTarget()
        var receivedTarget: TextInjector.CommandTarget?
        var results: [TextInjector.InjectionResult] = []
        var dispatchCount = 0
        var readyCount = 0

        TextInjector.inject(
            "rewritten",
            pasteboard: board,
            target: target,
            validateTarget: { $0 == target },
            isSecureInputEnabled: { false },
            postPaste: { XCTFail("Direct insertion must not post Cmd+V"); return false },
            directInsert: { text, candidate in
                XCTAssertEqual(text, "rewritten")
                receivedTarget = candidate
                return true
            },
            onReadyForNext: { readyCount += 1 },
            onDispatch: { dispatchCount += 1 },
            completion: { results.append($0) }
        )

        XCTAssertEqual(receivedTarget, target)
        XCTAssertEqual(results, [.dispatched])
        XCTAssertEqual(dispatchCount, 1)
        XCTAssertEqual(readyCount, 1)
        XCTAssertEqual(board.string(forType: .string), "user clipboard")
    }

    @MainActor
    func testCommandTargetFallbackRevalidatesAfterSnapshot() {
        let board = MemoryClipboard()
        board.setString("user clipboard", forType: .string)
        let initialChangeCount = board.changeCount

        let target = makeCommandTarget()
        var targetStillValid = true
        board.onSnapshot = { targetStillValid = false }

        var directAttempts = 0
        var results: [TextInjector.InjectionResult] = []
        var readyCount = 0

        TextInjector.inject(
            "rewritten",
            pasteboard: board,
            target: target,
            validateTarget: { _ in targetStillValid },
            isSecureInputEnabled: { false },
            postPaste: { XCTFail("Changed target during snapshot must not paste"); return false },
            directInsert: { _, _ in
                directAttempts += 1
                return false
            },
            onReadyForNext: { readyCount += 1 },
            completion: { results.append($0) }
        )

        XCTAssertEqual(directAttempts, 1)
        XCTAssertEqual(results, [.targetChanged])
        XCTAssertEqual(readyCount, 1)
        XCTAssertEqual(board.changeCount, initialChangeCount)
    }

    @MainActor
    func testSecureInputBypassesDirectInsertForDictationAndCommands() {
        let board = MemoryClipboard()
        board.setString("user clipboard", forType: .string)
        let initialChangeCount = board.changeCount

        var typedTexts: [String] = []
        var dictationResults: [TextInjector.InjectionResult] = []
        var dispatchCount = 0
        var readyCount = 0

        TextInjector.inject(
            "secret text",
            pasteboard: board,
            isSecureInputEnabled: { true },
            postPaste: { XCTFail("Secure input must not paste"); return false },
            typeText: { text, finish in
                typedTexts.append(text)
                finish(true)
            },
            directInsert: { _, _ in
                XCTFail("Secure input must bypass direct AX insertion")
                return true
            },
            onReadyForNext: { readyCount += 1 },
            onDispatch: { dispatchCount += 1 },
            completion: { dictationResults.append($0) }
        )

        XCTAssertEqual(typedTexts, ["secret text"])
        XCTAssertEqual(dictationResults, [.dispatched])
        XCTAssertEqual(dispatchCount, 1)
        XCTAssertEqual(readyCount, 1)
        XCTAssertEqual(board.changeCount, initialChangeCount)

        // Command with target under Secure Input rejects with .targetChanged without directInsert or typeText.
        let target = makeCommandTarget()
        var commandResults: [TextInjector.InjectionResult] = []
        var commandReadyCount = 0

        TextInjector.inject(
            "secret command",
            pasteboard: board,
            target: target,
            validateTarget: { _ in XCTFail("Secure command must reject before target validation"); return true },
            isSecureInputEnabled: { true },
            postPaste: { XCTFail("Secure command must not paste"); return false },
            typeText: { _, _ in XCTFail("Secure command must not type") },
            directInsert: { _, _ in XCTFail("Secure command must not direct-insert"); return true },
            onReadyForNext: { commandReadyCount += 1 },
            completion: { commandResults.append($0) }
        )

        XCTAssertEqual(commandResults, [.targetChanged])
        XCTAssertEqual(commandReadyCount, 1)
        XCTAssertEqual(board.changeCount, initialChangeCount)
    }

    @MainActor
    func testSupportsDirectAccessibilityInsertFiltersRolesSubrolesAndSettability() {
        XCTAssertTrue(TextInjector.supportsDirectAccessibilityInsert(role: kAXTextFieldRole, subrole: nil, isSelectedTextSettable: true))
        XCTAssertTrue(TextInjector.supportsDirectAccessibilityInsert(role: kAXTextAreaRole, subrole: nil, isSelectedTextSettable: true))
        XCTAssertTrue(TextInjector.supportsDirectAccessibilityInsert(role: kAXComboBoxRole, subrole: nil, isSelectedTextSettable: true))
        XCTAssertTrue(TextInjector.supportsDirectAccessibilityInsert(role: kAXTextFieldRole, subrole: "AXSearchField", isSelectedTextSettable: true))

        // Reject secure password fields regardless of role.
        XCTAssertFalse(TextInjector.supportsDirectAccessibilityInsert(role: kAXTextFieldRole, subrole: "AXSecureTextField", isSelectedTextSettable: true))
        XCTAssertFalse(TextInjector.supportsDirectAccessibilityInsert(role: kAXTextAreaRole, subrole: "AXSecureTextField", isSelectedTextSettable: true))
        XCTAssertFalse(TextInjector.supportsDirectAccessibilityInsert(role: kAXComboBoxRole, subrole: "AXSecureTextField", isSelectedTextSettable: true))

        // Reject non-text roles.
        XCTAssertFalse(TextInjector.supportsDirectAccessibilityInsert(role: "AXWebArea", subrole: nil, isSelectedTextSettable: true))
        XCTAssertFalse(TextInjector.supportsDirectAccessibilityInsert(role: kAXButtonRole, subrole: nil, isSelectedTextSettable: true))
        XCTAssertFalse(TextInjector.supportsDirectAccessibilityInsert(role: kAXStaticTextRole, subrole: nil, isSelectedTextSettable: true))
        XCTAssertFalse(TextInjector.supportsDirectAccessibilityInsert(role: nil, subrole: nil, isSelectedTextSettable: true))

        // Reject non-settable AXSelectedText.
        XCTAssertFalse(TextInjector.supportsDirectAccessibilityInsert(role: kAXTextFieldRole, subrole: nil, isSelectedTextSettable: false))
        XCTAssertFalse(TextInjector.supportsDirectAccessibilityInsert(role: kAXTextAreaRole, subrole: nil, isSelectedTextSettable: false))
        XCTAssertFalse(TextInjector.supportsDirectAccessibilityInsert(role: kAXComboBoxRole, subrole: nil, isSelectedTextSettable: false))
    }

    @MainActor
    func testWebEditorUsesPasteEvenWhenSelectedTextReportsWritable() {
        let harness = PasteHarness(test: self)
        let app = AXUIElementCreateApplication(200)
        let editor = AXUIElementCreateApplication(201)
        harness.inject("web dictation") { text, _ in
            TextInjector.tryDirectAccessibilityInsert(
                text, isSecureInputEnabled: { false }, focusedApplication: { app },
                readAttribute: { _, attribute in
                    switch attribute as String {
                    case kAXFocusedUIElementAttribute: return (.success, editor)
                    case kAXRoleAttribute: return (.success, kAXTextAreaRole as CFString)
                    case kAXDOMIdentifierAttribute: return (.success, "" as CFString)
                    default: return (.attributeUnsupported, nil)
                    }
                },
                isAttributeSettable: { _, _ in (.success, true) },
                writeAttribute: { _, _, _ in XCTFail("A web editor can silently ignore this write"); return .success }
            )
        }
        XCTAssertEqual(harness.board.string(forType: .string), "web dictation")
        XCTAssertEqual(harness.names, [.pasteDispatched, .pasteboardRead])
    }

    @MainActor
    func testTryDirectAccessibilityInsertHonorsRoleSubroleSettableAndTargetElement() {
        let app = AXUIElementCreateApplication(200)
        let focused = AXUIElementCreateApplication(201)

        // Succeeds for each native editable role when AXSelectedText is settable and subrole is absent/non-secure.
        for (role, subroleResult) in [
            (kAXTextAreaRole, (AXError.noValue, nil as CFTypeRef?)),
            (kAXTextFieldRole, (AXError.attributeUnsupported, nil as CFTypeRef?)),
            (kAXComboBoxRole, (AXError.success, "AXComboBoxSubrole" as CFTypeRef?)),
        ] {
            var written: (AXUIElement, String, String)?
            let inserted = TextInjector.tryDirectAccessibilityInsert(
                "hello",
                isSecureInputEnabled: { false },
                focusedApplication: { app },
                readAttribute: { element, attribute in
                    switch attribute as String {
                    case kAXFocusedUIElementAttribute:
                        XCTAssertTrue(CFEqual(element, app))
                        return (.success, focused)
                    case kAXRoleAttribute:
                        XCTAssertTrue(CFEqual(element, focused))
                        return (.success, role as CFString)
                    case kAXSubroleAttribute:
                        return subroleResult
                    default:
                        return (.attributeUnsupported, nil)
                    }
                },
                isAttributeSettable: { element, attribute in
                    XCTAssertTrue(CFEqual(element, focused))
                    XCTAssertEqual(attribute as String, kAXSelectedTextAttribute)
                    return (.success, true)
                },
                writeAttribute: { element, attribute, value in
                    written = (element, attribute as String, value as? String ?? "")
                    return .success
                }
            )
            XCTAssertTrue(inserted, "Expected direct insert to succeed for \(role)")
            XCTAssertTrue(written.map { CFEqual($0.0, focused) } ?? false)
            XCTAssertEqual(written?.1, kAXSelectedTextAttribute)
            XCTAssertEqual(written?.2, "hello")
        }

        // Uses validated target.element directly without re-querying frontmost app or focus.
        let target = makeCommandTarget()
        var targetWrittenElement: AXUIElement?
        let targetInserted = TextInjector.tryDirectAccessibilityInsert(
            "replacement",
            target: target,
            isSecureInputEnabled: { false },
            focusedApplication: { XCTFail("Should use target.element directly"); return nil },
            readAttribute: { element, attribute in
                XCTAssertTrue(CFEqual(element, target.element))
                switch attribute as String {
                case kAXRoleAttribute: return (.success, kAXTextAreaRole as CFString)
                case kAXSubroleAttribute: return (.noValue, nil)
                case kAXDOMIdentifierAttribute: return (.attributeUnsupported, nil)
                default: XCTFail("Unexpected attribute read: \(attribute)"); return (.attributeUnsupported, nil)
                }
            },
            isAttributeSettable: { _, _ in (.success, true) },
            writeAttribute: { element, _, value in
                targetWrittenElement = element
                XCTAssertEqual(value as? String, "replacement")
                return .success
            }
        )
        XCTAssertTrue(targetInserted)
        XCTAssertTrue(targetWrittenElement.map { CFEqual($0, target.element) } ?? false)
    }

    @MainActor
    func testTryDirectAccessibilityInsertRejectsUnsafeOrUnsupportedControls() {
        let app = AXUIElementCreateApplication(300)
        let focused = AXUIElementCreateApplication(301)

        // Secure Input blocks all AX reads/writes.
        XCTAssertFalse(TextInjector.tryDirectAccessibilityInsert(
            "nope",
            isSecureInputEnabled: { true },
            focusedApplication: { XCTFail("Must not query app under Secure Input"); return nil },
            readAttribute: { _, _ in XCTFail("Must not read AX under Secure Input"); return (.failure, nil) },
            isAttributeSettable: { _, _ in XCTFail("Must not check settable under Secure Input"); return (.failure, false) },
            writeAttribute: { _, _, _ in XCTFail("Must not write AX under Secure Input"); return .failure }
        ))

        // AXSecureTextField subrole is rejected before settable check or write.
        XCTAssertFalse(TextInjector.tryDirectAccessibilityInsert(
            "nope",
            isSecureInputEnabled: { false },
            focusedApplication: { app },
            readAttribute: { _, attribute in
                switch attribute as String {
                case kAXFocusedUIElementAttribute: return (.success, focused)
                case kAXRoleAttribute: return (.success, kAXTextFieldRole as CFString)
                case kAXSubroleAttribute: return (.success, "AXSecureTextField" as CFString)
                default: return (.attributeUnsupported, nil)
                }
            },
            isAttributeSettable: { _, _ in XCTFail("Must not check settable on secure text field"); return (.success, true) },
            writeAttribute: { _, _, _ in XCTFail("Must not write to secure text field"); return .success }
        ))

        // Non-text role (AXWebArea) short-circuits before subrole, settable, or write.
        XCTAssertFalse(TextInjector.tryDirectAccessibilityInsert(
            "nope",
            isSecureInputEnabled: { false },
            focusedApplication: { app },
            readAttribute: { _, attribute in
                switch attribute as String {
                case kAXFocusedUIElementAttribute: return (.success, focused)
                case kAXRoleAttribute: return (.success, "AXWebArea" as CFString)
                default: XCTFail("Should short-circuit after non-text role"); return (.attributeUnsupported, nil)
                }
            },
            isAttributeSettable: { _, _ in XCTFail("Must not check settable on AXWebArea"); return (.success, true) },
            writeAttribute: { _, _, _ in XCTFail("Must not write to AXWebArea"); return .success }
        ))

        // Subrole IPC failure fails safe without writing.
        XCTAssertFalse(TextInjector.tryDirectAccessibilityInsert(
            "nope",
            isSecureInputEnabled: { false },
            focusedApplication: { app },
            readAttribute: { _, attribute in
                switch attribute as String {
                case kAXFocusedUIElementAttribute: return (.success, focused)
                case kAXRoleAttribute: return (.success, kAXTextFieldRole as CFString)
                case kAXSubroleAttribute: return (.cannotComplete, nil)
                default: return (.attributeUnsupported, nil)
                }
            },
            isAttributeSettable: { _, _ in XCTFail("Must not proceed after subrole error"); return (.success, true) },
            writeAttribute: { _, _, _ in XCTFail("Must not write after subrole error"); return .success }
        ))

        // Non-settable AXSelectedText returns false without writing.
        XCTAssertFalse(TextInjector.tryDirectAccessibilityInsert(
            "nope",
            isSecureInputEnabled: { false },
            focusedApplication: { app },
            readAttribute: { _, attribute in
                switch attribute as String {
                case kAXFocusedUIElementAttribute: return (.success, focused)
                case kAXRoleAttribute: return (.success, kAXTextAreaRole as CFString)
                case kAXSubroleAttribute: return (.noValue, nil)
                default: return (.attributeUnsupported, nil)
                }
            },
            isAttributeSettable: { _, _ in (.success, false) },
            writeAttribute: { _, _, _ in XCTFail("Must not write when not settable"); return .success }
        ))

        // Write error returns false so caller can fall back to Cmd+V.
        XCTAssertFalse(TextInjector.tryDirectAccessibilityInsert(
            "nope",
            isSecureInputEnabled: { false },
            focusedApplication: { app },
            readAttribute: { _, attribute in
                switch attribute as String {
                case kAXFocusedUIElementAttribute: return (.success, focused)
                case kAXRoleAttribute: return (.success, kAXTextAreaRole as CFString)
                case kAXSubroleAttribute: return (.noValue, nil)
                default: return (.attributeUnsupported, nil)
                }
            },
            isAttributeSettable: { _, _ in (.success, true) },
            writeAttribute: { _, _, _ in .cannotComplete }
        ))

        // Awaiting pasteboard read refuses AX calls completely.
        let harness = PasteHarness(test: self)
        harness.inject("pending clipboard")
        XCTAssertTrue(TextInjector.isAwaitingPasteboardRead)
        XCTAssertFalse(TextInjector.tryDirectAccessibilityInsert(
            "nope",
            isSecureInputEnabled: { false },
            focusedApplication: { XCTFail("Must not call AX while awaiting pasteboard read"); return nil },
            readAttribute: { _, _ in XCTFail("Must not read AX while awaiting pasteboard read"); return (.failure, nil) },
            isAttributeSettable: { _, _ in XCTFail("Must not check settable while awaiting pasteboard read"); return (.failure, false) },
            writeAttribute: { _, _, _ in XCTFail("Must not write AX while awaiting pasteboard read"); return .failure }
        ))
    }

    @MainActor
    func testClipboardFallbackPreservesDataAcrossSnapshotLimit() async throws {
        for size in [NSPasteboard.maxSnapshotBytes, NSPasteboard.maxSnapshotBytes + 1] {
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            let type = NSPasteboard.PasteboardType("app.talix.flo.test.data")
            let original = Data(repeating: 42, count: size)
            let item = NSPasteboardItem()
            XCTAssertTrue(item.setData(original, forType: type))
            XCTAssertTrue(board.writeObjects([item]))
            let count = board.changeCount
            var posted = false
            let ready = expectation(description: "Queue released")
            ready.assertForOverFulfill = true
            var typed: [String] = []
            var result: TextInjector.InjectionResult?
            TextInjector.inject("sample", pasteboard: board, dictation: .init(processID: 101),
                                frontmostPID: { 101 }, isSecureInputEnabled: { false },
                                postPaste: { posted = true; return true }, schedule: { _, _ in },
                                typeText: { text, finish in typed.append(text); finish(true) },
                                directInsert: { _, _ in false }, onReadyForNext: { ready.fulfill() },
                                completion: { result = $0 })
            if size == NSPasteboard.maxSnapshotBytes {
                XCTAssertEqual(board.string(forType: .string), "sample")
                XCTAssertTrue(posted)
                XCTAssertTrue(typed.isEmpty)
            } else {
                XCTAssertFalse(posted)
                XCTAssertEqual(board.changeCount, count)
                XCTAssertEqual(typed, ["sample"])
            }
            TextInjector.restoreNow()
            await fulfillment(of: [ready], timeout: 1)
            XCTAssertEqual(result, .dispatched)
            XCTAssertEqual(board.data(forType: type), original)
        }
    }

    @MainActor
    func testUnsafeTypingFallbackKeepsClipboardAndOffersRecovery() {
        let board = MemoryClipboard()
        board.setString("original", forType: .string)
        board.snapshotUnavailable = true
        let target = makeCommandTarget()
        for (text, command) in [("line one\nline two", nil), ("replacement", target)] {
            var result: TextInjector.InjectionResult?
            TextInjector.inject(text, pasteboard: board, target: command,
                                dictation: command == nil ? .init(processID: 101) : nil,
                                frontmostPID: { 101 }, validateTarget: { _ in true },
                                isSecureInputEnabled: { false }, postPaste: { XCTFail("Unexpected paste"); return false },
                                typeText: { _, _ in XCTFail("Unexpected typing") }, completion: { result = $0 })
            XCTAssertEqual(result, .clipboardUnavailable)
            XCTAssertEqual(board.string(forType: .string), "original")
        }
    }

    @MainActor
    func testClipboardChangeDuringSnapshotStopsBothPasteAndTyping() {
        let board = MemoryClipboard()
        board.onSnapshot = { [weak board] in board?.setString("new copy", forType: .string) }
        var result: TextInjector.InjectionResult?
        TextInjector.inject("sample", pasteboard: board, dictation: .init(processID: 101),
                            frontmostPID: { 101 }, isSecureInputEnabled: { false },
                            postPaste: { XCTFail("Unexpected paste"); return false },
                            typeText: { _, _ in XCTFail("Unexpected typing") }, completion: { result = $0 })
        XCTAssertEqual(result, .clipboardUnavailable)
        XCTAssertEqual(board.string(forType: .string), "new copy")
    }

    // MARK: - Bounded clipboard snapshotting

    @MainActor
    func testBoundedSnapshotItemsPreservesNormalItemsAndRepresentations() throws {
        XCTAssertEqual(NSPasteboard.maxSnapshotBytes, 25 * 1024 * 1024)

        let empty = try XCTUnwrap(NSPasteboard.boundedSnapshotItems(from: [], maxBytes: 1024))
        XCTAssertTrue(empty.isEmpty)

        let textItem = NSPasteboardItem()
        let plainData = Data("hello world".utf8)
        let rtfData = Data("{\\rtf1 hello}".utf8)
        let htmlData = Data("<p>hello</p>".utf8)
        textItem.setData(plainData, forType: .string)
        textItem.setData(rtfData, forType: .rtf)
        textItem.setData(htmlData, forType: .html)

        let mediaItem = NSPasteboardItem()
        let urlData = Data("https://example.com".utf8)
        let pngData = Data(repeating: 0x89, count: 64)
        mediaItem.setData(urlData, forType: .URL)
        mediaItem.setData(pngData, forType: .png)

        let exactTotal = plainData.count + rtfData.count + htmlData.count + urlData.count + pngData.count
        let copied = try XCTUnwrap(NSPasteboard.boundedSnapshotItems(from: [textItem, mediaItem], maxBytes: exactTotal))
        XCTAssertEqual(copied.count, 2)
        XCTAssertFalse(copied[0] === textItem)
        XCTAssertFalse(copied[1] === mediaItem)
        XCTAssertEqual(copied[0].data(forType: .string), plainData)
        XCTAssertEqual(copied[0].data(forType: .rtf), rtfData)
        XCTAssertEqual(copied[0].data(forType: .html), htmlData)
        XCTAssertEqual(copied[1].data(forType: .URL), urlData)
        XCTAssertEqual(copied[1].data(forType: .png), pngData)
    }

    @MainActor
    func testBoundedSnapshotItemsSkipsOversizedPayloadsAndStopsReadingEarly() {
        let first = NSPasteboardItem()
        first.setData(Data(repeating: 0x41, count: 60), forType: .string)
        first.setData(Data(repeating: 0x42, count: 60), forType: .rtf)

        let second = NSPasteboardItem()
        second.setData(Data(repeating: 0x43, count: 10), forType: .html)

        // Cap of 100 bytes trips on the second type of `first` (60 + 60 > 100) and never reads `second`.
        var reads: [NSPasteboard.PasteboardType] = []
        let oversized = NSPasteboard.boundedSnapshotItems(from: [first, second], maxBytes: 100) { item, type in
            reads.append(type)
            return item.data(forType: type)
        }
        XCTAssertNil(oversized)
        XCTAssertEqual(reads.count, 2)
        XCTAssertFalse(reads.contains(.html), "Should stop reading remaining items once the byte ceiling is exceeded")

        // Single oversized representation also returns nil immediately.
        let huge = NSPasteboardItem()
        huge.setData(Data(repeating: 0xFF, count: 101), forType: .tiff)
        XCTAssertNil(NSPasteboard.boundedSnapshotItems(from: [huge], maxBytes: 100))

        // A partial snapshot would silently drop a clipboard format on restore.
        let sparse = NSPasteboardItem()
        sparse.setData(Data(repeating: 0x41, count: 10), forType: .string)
        sparse.setData(Data(repeating: 0x42, count: 500), forType: .tiff)
        let partial = NSPasteboard.boundedSnapshotItems(from: [sparse], maxBytes: 100) { item, type in
            type == .tiff ? nil : item.data(forType: type)
        }
        XCTAssertNil(partial)
    }

    private func makeCommandTarget() -> TextInjector.CommandTarget {
        TextInjector.CommandTarget(
            application: AXUIElementCreateApplication(400),
            element: AXUIElementCreateApplication(401),
            window: AXUIElementCreateApplication(402),
            selection: "original",
            range: CFRange(location: 0, length: 8)
        )
    }
}

/// Drives the paste path against an in-memory clipboard with a fake clock and
/// scheduler. `postPaste` is stubbed so no real Cmd+V goes out.
@MainActor
private final class PasteHarness {
    let board = MemoryClipboard()
    let events = TraceEvents()
    var time: TimeInterval = 100
    var scheduled: [(delay: TimeInterval, work: DispatchWorkItem)] = []
    var results: [TextInjector.InjectionResult] = []
    private lazy var trace = DictationTrace(sink: { [events] in events.append($0) })

    var names: [DictationTrace.Name] { events.events.map(\.name) }

    init(test: XCTestCase) {
        board.clearContents()
        board.setString("user clipboard", forType: .string)
        test.addTeardownBlock { @MainActor in
            TextInjector.restoreNow()
        }
    }

    func inject(
        _ text: String,
        postPaste: Bool = true,
        directInsert: (@MainActor (String, TextInjector.CommandTarget?) -> Bool)? = nil
    ) {
        DictationTrace.$current.withValue(trace) {
            TextInjector.inject(
                text, pasteboard: board, isSecureInputEnabled: { false }, postPaste: { postPaste },
                now: { self.time },
                schedule: { delay, work in self.scheduled.append((delay, work)) },
                directInsert: directInsert,
                completion: { self.results.append($0) }
            )
        }
    }
}

/// No pasteboard server, AX requests, or keyboard events are used by this fake.
@MainActor
final class MemoryClipboard: InjectionClipboard {
    private(set) var changeCount = 0
    private(set) var pasteboardItems: [NSPasteboardItem]? = []
    private(set) var receipt: PasteReceipt?
    var onSnapshot: (() -> Void)?
    var snapshotUnavailable = false

    func snapshotItems() -> [NSPasteboardItem]? {
        onSnapshot?()
        return snapshotUnavailable ? nil : pasteboardItems ?? []
    }

    func replaceItems(_ items: [NSPasteboardItem]) {
        clearContents()
        pasteboardItems = items
    }

    func promise(_ receipt: PasteReceipt) {
        let item = NSPasteboardItem()
        item.setData(Data(), forType: .string)
        item.setData(Data(), forType: TextInjector.transientType)
        replaceItems([item])
        self.receipt = receipt
    }

    func clearContents() {
        receipt?.finish()
        receipt = nil
        pasteboardItems = []
        changeCount += 1
    }

    func setString(_ text: String, forType type: NSPasteboard.PasteboardType) {
        let item = NSPasteboardItem()
        item.setString(text, forType: type)
        replaceItems([item])
    }

    func string(forType type: NSPasteboard.PasteboardType) -> String? {
        guard let item = pasteboardItems?.first else { return nil }
        if let receipt {
            receipt.pasteboard(nil, item: item, provideDataForType: type)
        }
        return item.string(forType: type)
    }
}
