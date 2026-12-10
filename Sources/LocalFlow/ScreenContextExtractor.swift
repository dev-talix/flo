import AppKit
import Carbon.HIToolbox
import Foundation

/// Opt-in, local-only extractor for transient vocabulary hints from the active
/// window title and focused text field via macOS Accessibility.
///
/// Privacy & safety boundaries:
/// - Never logs extracted text or terms to `DiagLog` or `DictationTrace`.
/// - Returns `[]` immediately when Secure Input is active, when a pasteboard
///   read is pending (to avoid AX deadlock), or when the focused element has
///   the `AXSecureTextField` subrole.
/// - Filters credentials, API keys, JWTs, hashes, base64 blobs, URLs, and
///   email addresses before returning any candidate terms.
enum ScreenContextExtractor {
    typealias AttributeReader = @MainActor (AXUIElement, CFString) -> (AXError, CFTypeRef?)

    static let defaultTermLimit = 16
    static let maxFieldSliceLength = 500
    private static let maxTokenLength = 64
    private static let maxIdentifierLength = 48

    private static func frontmostAccessibilityApplication() -> AXUIElement? {
        NSWorkspace.shared.frontmostApplication.map { AXUIElementCreateApplication($0.processIdentifier) }
    }

    private static func readAXAttribute(_ element: AXUIElement, _ attribute: CFString) -> (AXError, CFTypeRef?) {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute, &value)
        return (error, value)
    }

    /// Reads transient high-signal vocabulary terms from the focused window
    /// title and focused text field. Returns `[]` whenever Secure Input is
    /// enabled, a pasteboard read is in flight, or focus is in a password field.
    @MainActor
    static func captureTerms(
        existingVocabulary: String = "",
        isSecureInputEnabled: () -> Bool = { IsSecureEventInputEnabled() },
        isAwaitingPasteboardRead: @MainActor () -> Bool = { TextInjector.isAwaitingPasteboardRead },
        focusedApplication: @MainActor () -> AXUIElement? = frontmostAccessibilityApplication,
        readAttribute: AttributeReader = readAXAttribute,
        limit: Int = defaultTermLimit
    ) -> [String] {
        guard limit > 0,
              !isSecureInputEnabled(),
              !isAwaitingPasteboardRead(),
              let app = focusedApplication() else {
            return []
        }

        // Check focused element and reject password fields before reading any
        // window title or field content.
        let focusedElement: AXUIElement?
        let (focusError, focusValue) = readAttribute(app, kAXFocusedUIElementAttribute as CFString)
        if focusError == .success, let focusValue, CFGetTypeID(focusValue) == AXUIElementGetTypeID() {
            let element = focusValue as! AXUIElement
            let (subroleError, subroleValue) = readAttribute(element, kAXSubroleAttribute as CFString)
            if subroleError == .success,
               let subrole = subroleValue as? String,
               subrole == kAXSecureTextFieldSubrole {
                return []
            }
            focusedElement = element
        } else {
            focusedElement = nil
        }

        var windowTitle: String?
        let (windowError, windowValue) = readAttribute(app, kAXFocusedWindowAttribute as CFString)
        if windowError == .success, let windowValue, CFGetTypeID(windowValue) == AXUIElementGetTypeID() {
            let window = windowValue as! AXUIElement
            let (titleError, titleValue) = readAttribute(window, kAXTitleAttribute as CFString)
            if titleError == .success, let title = titleValue as? String, !title.isEmpty {
                windowTitle = title
            }
        }

        var fieldParts: [String] = []
        if let focusedElement {
            let selectedText: String?
            let (selError, selValue) = readAttribute(focusedElement, kAXSelectedTextAttribute as CFString)
            if selError == .success, let text = selValue as? String, !text.isEmpty {
                selectedText = boundedSlice(of: text, around: nil, maxLength: maxFieldSliceLength)
            } else {
                selectedText = nil
            }

            let valueSlice: String?
            let (valError, valValue) = readAttribute(focusedElement, kAXValueAttribute as CFString)
            if valError == .success, let text = valValue as? String, !text.isEmpty {
                let range: CFRange? = (text as NSString).length > maxFieldSliceLength
                    ? readSelectedRange(in: focusedElement, readAttribute: readAttribute)
                    : nil
                valueSlice = boundedSlice(of: text, around: range, maxLength: maxFieldSliceLength)
            } else {
                valueSlice = nil
            }

            if let selectedText, !selectedText.isEmpty {
                fieldParts.append(selectedText)
            }
            if let valueSlice, !valueSlice.isEmpty, valueSlice != selectedText {
                fieldParts.append(valueSlice)
            }
        }

        let fieldText = fieldParts.isEmpty ? nil : fieldParts.joined(separator: "\n")
        return extractTerms(
            windowTitle: windowTitle,
            fieldText: fieldText,
            existingVocabulary: existingVocabulary,
            limit: limit
        )
    }

    @MainActor
    private static func readSelectedRange(
        in element: AXUIElement,
        readAttribute: AttributeReader
    ) -> CFRange? {
        let (error, value) = readAttribute(element, kAXSelectedTextRangeAttribute as CFString)
        var range = CFRange()
        guard error == .success, let value,
              CFGetTypeID(value) == AXValueGetTypeID(),
              AXValueGetValue(value as! AXValue, .cfRange, &range),
              range.location >= 0, range.length >= 0 else {
            return nil
        }
        return range
    }

    /// Returns a bounded slice (~`maxLength` UTF-16 units) centered around
    /// `range` when available, or prefix + suffix otherwise. Trims partial
    /// tokens at interior cuts so neither identifiers nor secrets are sliced
    /// in half.
    static func boundedSlice(
        of text: String,
        around range: CFRange?,
        maxLength: Int = maxFieldSliceLength
    ) -> String {
        guard maxLength > 0 else { return "" }
        let ns = text as NSString
        let total = ns.length
        guard total > 0 else { return "" }
        guard total > maxLength else { return text }

        if let range, range.location >= 0, range.length >= 0 {
            let loc = min(range.location, total)
            let selEnd = min(loc + range.length, total)
            let selLen = selEnd - loc
            let start: Int
            let end: Int
            if selLen >= maxLength {
                start = loc
                end = min(total, loc + maxLength)
            } else {
                let padding = (maxLength - selLen) / 2
                let tentativeStart = max(0, loc - padding)
                let tentativeEnd = min(total, tentativeStart + maxLength)
                start = max(0, tentativeEnd - maxLength)
                end = tentativeEnd
            }
            return safeWordBoundedSubstring(
                ns: ns,
                total: total,
                start: start,
                end: end,
                trimLeadingPartial: start > 0,
                trimTrailingPartial: end < total
            )
        }

        let half = max(1, maxLength / 2)
        let prefix = safeWordBoundedSubstring(
            ns: ns,
            total: total,
            start: 0,
            end: half,
            trimLeadingPartial: false,
            trimTrailingPartial: true
        )
        let suffix = safeWordBoundedSubstring(
            ns: ns,
            total: total,
            start: total - half,
            end: total,
            trimLeadingPartial: true,
            trimTrailingPartial: false
        )
        if prefix.isEmpty { return suffix }
        if suffix.isEmpty { return prefix }
        return prefix + "\n" + suffix
    }

    private static func safeWordBoundedSubstring(
        ns: NSString,
        total: Int,
        start rawStart: Int,
        end rawEnd: Int,
        trimLeadingPartial: Bool,
        trimTrailingPartial: Bool
    ) -> String {
        var start = max(0, min(rawStart, total))
        var end = max(start, min(rawEnd, total))
        if start > 0, start < total {
            let seq = ns.rangeOfComposedCharacterSequence(at: start)
            if seq.location < start {
                start = min(total, seq.location + seq.length)
            }
        }
        if end > 0, end < total {
            let seq = ns.rangeOfComposedCharacterSequence(at: end)
            if seq.location < end {
                end = seq.location
            }
        }
        guard start < end else { return "" }

        var slice = ns.substring(with: NSRange(location: start, length: end - start))

        if trimLeadingPartial, start > 0 {
            let prevSeq = ns.rangeOfComposedCharacterSequence(at: start - 1)
            let prevChar = ns.substring(with: prevSeq)
            if !prevChar.allSatisfy(\.isWhitespace), let first = slice.first, !first.isWhitespace {
                slice = String(slice.drop(while: { !$0.isWhitespace }))
            }
        }

        if trimTrailingPartial, end < total, !slice.isEmpty {
            let nextSeq = ns.rangeOfComposedCharacterSequence(at: end)
            let nextChar = ns.substring(with: nextSeq)
            if !nextChar.allSatisfy(\.isWhitespace), let last = slice.last, !last.isWhitespace {
                while let last = slice.last, !last.isWhitespace {
                    slice.removeLast()
                }
            }
        }

        return slice.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Pure Term Extraction

    /// Extracts high-signal vocabulary terms from an active window title and
    /// focused field text, skipping secrets/credentials/hashes/emails,
    /// deduplicating case-insensitively against itself and `existingVocabulary`,
    /// and capping at `limit`.
    static func extractTerms(
        windowTitle: String?,
        fieldText: String?,
        existingVocabulary: String = "",
        limit: Int = defaultTermLimit
    ) -> [String] {
        guard limit > 0 else { return [] }

        var seen = Set(
            existingVocabulary
                .split(whereSeparator: { $0 == "," || $0.isNewline })
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
        var terms: [String] = []

        if let windowTitle, !windowTitle.isEmpty {
            extract(from: windowTitle, into: &terms, seen: &seen, limit: limit)
        }
        if terms.count < limit, let fieldText, !fieldText.isEmpty {
            extract(from: fieldText, into: &terms, seen: &seen, limit: limit)
        }
        return terms
    }

    private static func extract(
        from text: String,
        into terms: inout [String],
        seen: inout Set<String>,
        limit: Int
    ) {
        func append(_ candidate: String) {
            guard terms.count < limit else { return }
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  trimmed.count <= maxTokenLength,
                  !isSecretOrSensitive(trimmed),
                  !isEmail(trimmed) else { return }
            let key = trimmed.lowercased()
            guard seen.insert(key).inserted else { return }
            terms.append(trimmed)
        }

        for rawLine in text.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline) {
            guard terms.count < limit else { return }
            var atSentenceStart = true
            var skipNextAsSecretValue = false
            var properPhrase: [String] = []

            func flushPhrase() {
                flushProperPhrase(&properPhrase, append: append)
            }

            let rawChunks = rawLine.split(whereSeparator: \.isWhitespace)
            for rawSub in rawChunks {
                guard terms.count < limit else { break }
                let rawChunk = String(rawSub)

                // Standalone separators (e.g. "—", "-", "|", "·", "//", "->")
                if isStandaloneSeparator(rawChunk) {
                    flushPhrase()
                    if isClauseBoundarySeparator(rawChunk) {
                        atSentenceStart = true
                    }
                    continue
                }

                let (cleaned, meta) = stripOuterPunctuation(from: rawChunk)

                // Guard tokens following "Bearer", "Authorization:", "Password:", etc.
                if skipNextAsSecretValue {
                    flushPhrase()
                    let lower = cleaned.lowercased()
                    // "Authorization: Bearer <token>" carries the secret guard across "Bearer"/"Basic".
                    if lower == "bearer" || lower == "basic" {
                        skipNextAsSecretValue = true
                    } else {
                        skipNextAsSecretValue = false
                    }
                    if meta.endsSentence { atSentenceStart = true }
                    continue
                }

                guard !cleaned.isEmpty else {
                    flushPhrase()
                    if meta.endsSentence { atSentenceStart = true }
                    continue
                }

                // Whole-chunk privacy guards BEFORE any sub-splitting.
                if cleaned.contains("://") || isEmail(cleaned) || isSecretOrSensitive(cleaned) {
                    flushPhrase()
                    atSentenceStart = meta.endsSentence
                    continue
                }

                let cleanedLower = cleaned.lowercased()
                if cleanedLower == "bearer" {
                    flushPhrase()
                    skipNextAsSecretValue = true
                    atSentenceStart = meta.endsSentence
                    continue
                }
                if meta.hadTrailingColon && sensitiveKeyNames.contains(cleanedLower) {
                    flushPhrase()
                    skipNextAsSecretValue = true
                    atSentenceStart = true
                    continue
                }

                if meta.hadLeadingBreak {
                    flushPhrase()
                }

                if containsCodeOrAssignmentDelimiter(cleaned) {
                    flushPhrase()
                    extractCodeChunk(cleaned, append: append)
                    atSentenceStart = meta.endsSentence
                    continue
                }

                if cleaned.contains("/") {
                    flushPhrase()
                    extractPathChunk(cleaned, append: append)
                    atSentenceStart = meta.endsSentence
                    continue
                }

                processAtom(
                    cleaned,
                    atSentenceStart: atSentenceStart,
                    inCodeOrPath: false,
                    properPhrase: &properPhrase,
                    append: append
                )

                if meta.hadTrailingBreak {
                    flushPhrase()
                }
                atSentenceStart = meta.endsSentence
            }

            flushPhrase()
        }
    }

    private static func extractCodeChunk(_ chunk: String, append: (String) -> Void) {
        // Handle key=value or key:value pairs first so sensitive assignments
        // like password=SuperSecret or api_key="MyToken" drop the right-hand side.
        if let eqIndex = firstInteriorAssignmentEquals(in: chunk) {
            let lhsRaw = String(chunk[..<eqIndex])
            let lhsKey = lastIdentifierPiece(in: lhsRaw).lowercased()
            let rhs = String(chunk[chunk.index(after: eqIndex)...])
            if !sensitiveKeyNames.contains(lhsKey) {
                extractCodeSubtokens(lhsRaw, append: append)
                extractCodeChunk(rhs, append: append)
            } else {
                // Still extract harmless outer identifiers before the sensitive key (e.g. "configure(password=...)").
                let parts = lhsRaw.split(whereSeparator: { codeSplitDelimiters.contains($0) })
                for part in parts.dropLast() {
                    extractCodeSubtokens(String(part), append: append)
                }
            }
            return
        }

        if let colonIndex = chunk.firstIndex(of: ":"),
           colonIndex > chunk.startIndex,
           chunk.index(after: colonIndex) < chunk.endIndex {
            let lhsRaw = String(chunk[..<colonIndex])
            let lhsKey = lastIdentifierPiece(in: lhsRaw).lowercased()
            let rhs = String(chunk[chunk.index(after: colonIndex)...])
            if !sensitiveKeyNames.contains(lhsKey) {
                extractCodeSubtokens(lhsRaw, append: append)
                extractCodeChunk(rhs, append: append)
            } else {
                let parts = lhsRaw.split(whereSeparator: { codeSplitDelimiters.contains($0) })
                for part in parts.dropLast() {
                    extractCodeSubtokens(String(part), append: append)
                }
            }
            return
        }

        extractCodeSubtokens(chunk, append: append)
    }

    private static func extractCodeSubtokens(_ text: String, append: (String) -> Void) {
        let parts = text.split(whereSeparator: { codeSplitDelimiters.contains($0) })
        var skipNext = false
        for partSub in parts {
            let (token, meta) = stripOuterPunctuation(from: String(partSub))
            if skipNext {
                skipNext = token.lowercased() == "bearer" || token.lowercased() == "basic"
                continue
            }
            guard !token.isEmpty else { continue }
            if token.contains("://") || isEmail(token) || isSecretOrSensitive(token) {
                continue
            }
            let lower = token.lowercased()
            if lower == "bearer" || (meta.hadTrailingColon && sensitiveKeyNames.contains(lower)) {
                skipNext = true
                continue
            }
            if token.contains("/") {
                extractPathChunk(token, append: append)
                continue
            }
            var unusedPhrase: [String] = []
            processAtom(
                token,
                atSentenceStart: true,
                inCodeOrPath: true,
                properPhrase: &unusedPhrase,
                append: append
            )
        }
    }

    private static func extractPathChunk(_ path: String, append: (String) -> Void) {
        for segmentSub in path.split(separator: "/") {
            let segment = stripOuterPunctuation(from: String(segmentSub)).text
            guard !segment.isEmpty,
                  !isEmail(segment),
                  !isSecretOrSensitive(segment) else { continue }
            var unusedPhrase: [String] = []
            processAtom(
                segment,
                atSentenceStart: true,
                inCodeOrPath: true,
                properPhrase: &unusedPhrase,
                append: append
            )
        }
    }

    private static func flushProperPhrase(_ properPhrase: inout [String], append: (String) -> Void) {
        defer { properPhrase.removeAll(keepingCapacity: true) }
        guard !properPhrase.isEmpty else { return }
        if properPhrase.count == 1 {
            let word = properPhrase[0]
            guard word.count >= 3 else { return }
            append(word)
        } else if properPhrase.count <= 3 {
            append(properPhrase.joined(separator: " "))
        } else {
            // Long runs of capitalized words are usually Title Case headings;
            // keep only non-stopword words rather than emitting one giant phrase.
            for word in properPhrase {
                let lower = word.lowercased()
                guard word.count >= 3,
                      !sentenceInitialStopwords.contains(lower),
                      !alwaysSkipProperNouns.contains(lower) else { continue }
                append(word)
            }
        }
    }

    private static func processAtom(
        _ rawToken: String,
        atSentenceStart: Bool,
        inCodeOrPath: Bool,
        properPhrase: inout [String],
        append: (String) -> Void
    ) {
        let token = stripPossessiveSuffix(rawToken)
        guard token.count >= 2, token.count <= maxTokenLength else {
            flushProperPhrase(&properPhrase, append: append)
            return
        }
        guard !isSecretOrSensitive(token), !isEmail(token), !isNumericOrVersionNoise(token) else {
            flushProperPhrase(&properPhrase, append: append)
            return
        }

        // 1. Dotted filenames & member expressions (e.g. AudioRecorder.swift, Type.method)
        if token.contains(".") {
            flushProperPhrase(&properPhrase, append: append)
            if isKnownFilename(token) {
                append(token)
            } else {
                for pieceSub in token.split(separator: ".") {
                    let piece = stripPossessiveSuffix(String(pieceSub))
                    guard piece.count >= 2,
                          piece.count <= maxIdentifierLength,
                          !isSecretOrSensitive(piece),
                          !isNumericOrVersionNoise(piece) else { continue }
                    if isCodeIdentifier(piece) || isAcronym(piece) {
                        append(piece)
                    }
                }
            }
            return
        }

        // 2. camelCase / PascalCase / snake_case identifiers
        if isCodeIdentifier(token) {
            flushProperPhrase(&properPhrase, append: append)
            append(token)
            return
        }

        // 3. ALL-CAPS acronyms (2–10 chars)
        if isAcronym(token) {
            flushProperPhrase(&properPhrase, append: append)
            append(token)
            return
        }

        // 4. Capitalized proper-noun words/phrases (prose & window titles)
        guard !inCodeOrPath else {
            flushProperPhrase(&properPhrase, append: append)
            return
        }

        if isPlainCapitalizedWord(token) {
            let lower = token.lowercased()
            if alwaysSkipProperNouns.contains(lower) {
                flushProperPhrase(&properPhrase, append: append)
                return
            }
            if atSentenceStart && properPhrase.isEmpty && sentenceInitialStopwords.contains(lower) {
                flushProperPhrase(&properPhrase, append: append)
                return
            }
            properPhrase.append(token)
            return
        }

        flushProperPhrase(&properPhrase, append: append)
    }

    // MARK: - Privacy & Secret Guards

    static func isSecretOrSensitive(_ raw: String) -> Bool {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return false }

        if token.contains("://") { return true }
        if isEmail(token) { return true }

        let lower = token.lowercased()

        // Explicit credential/token prefixes
        if lower.hasPrefix("sk-"), token.count >= 6 { return true }
        for prefix in lowercaseSecretPrefixes {
            if lower.hasPrefix(prefix), token.count > prefix.count { return true }
        }
        // Hugging Face / npm tokens (avoid normal snake_case like hf_model)
        for prefix in ["hf_", "npm_"] {
            if lower.hasPrefix(prefix) {
                let tail = token.dropFirst(prefix.count)
                if tail.count >= 10 && !tail.contains("_") && tail.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) {
                    return true
                }
            }
        }
        // AWS access key IDs (AKIA..., ASIA..., AIDA..., AROA...)
        for prefix in awsKeyPrefixes {
            if token.hasPrefix(prefix) {
                let tail = token.dropFirst(prefix.count)
                if tail.count >= 8 && tail.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber) }) {
                    return true
                }
            }
        }
        // Google API keys (AIza...)
        if token.hasPrefix("AIza"), token.count >= 14 { return true }

        // JWT-like tokens (eyJ... with dot, or 3 base64url segments separated by '.')
        if isJWTLike(token) { return true }

        // UUIDs (8-4-4-4-12 hex)
        if isUUID(token) { return true }

        // Long hex strings (>= 20 hex chars, optional 0x prefix)
        if isLongHex(token) { return true }

        // Long base64 / high-entropy opaque strings (>= 20 chars)
        if isLongBase64OrOpaqueToken(token) { return true }

        return false
    }

    private static func isEmail(_ token: String) -> Bool {
        guard let at = token.firstIndex(of: "@"),
              at > token.startIndex,
              at == token.lastIndex(of: "@") else { return false }
        let local = token[..<at]
        let domain = token[token.index(after: at)...]
        guard !local.isEmpty,
              let dot = domain.lastIndex(of: "."),
              dot > domain.startIndex,
              domain.distance(from: domain.index(after: dot), to: domain.endIndex) >= 2 else {
            return false
        }
        return domain.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }
    }

    private static func isJWTLike(_ token: String) -> Bool {
        guard token.contains(".") else { return false }
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        if token.hasPrefix("eyJ"), parts.count >= 2,
           parts[0].count >= 8, parts[1].count >= 4,
           parts.allSatisfy({ $0.allSatisfy(isBase64URLChar) }) {
            return true
        }
        if parts.count == 3, token.count >= 20,
           parts.allSatisfy({ $0.count >= 8 && $0.allSatisfy(isBase64URLChar) }) {
            return true
        }
        return false
    }

    private static func isUUID(_ token: String) -> Bool {
        guard token.count == 36 else { return false }
        let parts = token.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 5,
              parts.map(\.count) == [8, 4, 4, 4, 12] else { return false }
        return parts.allSatisfy { $0.allSatisfy(\.isHexDigit) }
    }

    private static func isLongHex(_ token: String) -> Bool {
        let body: Substring
        if token.hasPrefix("0x") || token.hasPrefix("0X") {
            body = token.dropFirst(2)
        } else {
            body = token[...]
        }
        return body.count >= 20 && body.allSatisfy(\.isHexDigit)
    }

    private static func isLongBase64OrOpaqueToken(_ token: String) -> Bool {
        guard token.count >= 20 else { return false }
        // File paths and dotted names are checked separately (JWTs already caught above).
        guard !token.contains(".") else { return false }

        // Standard base64 with '+', '/', or trailing '='
        let allStandardBase64 = token.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "+" || $0 == "/" || $0 == "=")
        }
        if allStandardBase64 {
            if token.contains("+") || token.hasSuffix("=") {
                return true
            }
            // Base64 containing '/' (not a readable file path)
            if token.contains("/") {
                let segments = token.split(separator: "/")
                if segments.contains(where: { seg in
                    var hasUpper = false
                    var hasLower = false
                    var digits = 0
                    var transitions = 0
                    var prevLower = false
                    for ch in seg {
                        if ch.isUppercase {
                            hasUpper = true
                            if prevLower { transitions += 1 }
                            prevLower = false
                        } else if ch.isLowercase {
                            hasLower = true
                            prevLower = true
                        } else if ch.isNumber {
                            digits += 1
                            prevLower = false
                        } else {
                            prevLower = false
                        }
                    }
                    return hasUpper && hasLower && (digits >= 2 || transitions >= 4)
                }) {
                    return true
                }
                return false
            }
        }

        // Base64url / random opaque credential strings (>= 20 chars)
        guard token.allSatisfy(isBase64URLChar) else { return false }

        var upperCount = 0
        var lowerCount = 0
        var digitCount = 0
        var digitRuns = 0
        var lowerToUpperTransitions = 0
        var maxConsecutiveUpper = 0
        var currentUpperRun = 0
        var prevKind = 0 // 1 = lower, 2 = upper, 3 = digit, 4 = sep

        for ch in token {
            if ch.isUppercase {
                upperCount += 1
                currentUpperRun += 1
                if currentUpperRun > maxConsecutiveUpper { maxConsecutiveUpper = currentUpperRun }
                if prevKind == 1 { lowerToUpperTransitions += 1 }
                prevKind = 2
            } else if ch.isLowercase {
                lowerCount += 1
                currentUpperRun = 0
                prevKind = 1
            } else if ch.isNumber {
                digitCount += 1
                currentUpperRun = 0
                if prevKind != 3 { digitRuns += 1 }
                prevKind = 3
            } else {
                currentUpperRun = 0
                prevKind = 4
            }
        }

        let hasSeparator = token.contains("_") || token.contains("-")

        // Long pure-uppercase alphanumeric blob without separators (e.g. AWS keys)
        if lowerCount == 0 && !hasSeparator && upperCount > 0 {
            return true
        }

        // Mixed-case with multiple digit runs or many digits (random tokens / base64)
        if upperCount > 0 && lowerCount > 0 {
            if digitRuns >= 2 || digitCount >= 4 {
                return true
            }
            if digitCount >= 1 && lowerToUpperTransitions >= 4 {
                return true
            }
            // High case-flip density typical of base64 without digits/padding
            if lowerToUpperTransitions >= 6 && Double(token.count) / Double(lowerToUpperTransitions + 1) <= 4.5 {
                return true
            }
            // Long uppercase run inside mixed-case token without separators (base64 of caps)
            if !hasSeparator && maxConsecutiveUpper >= 6 {
                return true
            }
            // Base64url with separators mixed with random upper+lower+digits
            if hasSeparator && (digitCount >= 2 || lowerToUpperTransitions >= 4) {
                return true
            }
        } else if digitCount >= 4 && (upperCount > 0 || lowerCount > 0) && !hasSeparator {
            return true
        }

        return false
    }

    private static func isBase64URLChar(_ ch: Character) -> Bool {
        ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == "_")
    }

    // MARK: - Token Classification Helpers

    private static func isKnownFilename(_ token: String) -> Bool {
        guard !token.hasPrefix("."), !token.hasSuffix("."), !token.contains("..") else { return false }
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2,
              let ext = parts.last.map({ $0.lowercased() }),
              knownFileExtensions.contains(ext) else { return false }
        let stem = parts.dropLast().joined(separator: ".")
        guard stem.count >= 2,
              stem.contains(where: \.isLetter),
              stem.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == ".") }),
              !parts.dropLast().contains(where: { isSecretOrSensitive(String($0)) }) else {
            return false
        }
        return true
    }

    private static func isCodeIdentifier(_ token: String) -> Bool {
        guard token.count >= 3, token.count <= maxIdentifierLength else { return false }
        guard token.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }) else { return false }

        // snake_case / SCREAMING_SNAKE_CASE
        if token.contains("_") {
            let trimmed = token.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
            guard trimmed == token else { return false }
            let segments = token.split(separator: "_", omittingEmptySubsequences: false)
            guard segments.count >= 2,
                  segments.allSatisfy({ !$0.isEmpty }),
                  segments.contains(where: { $0.first?.isLetter == true }),
                  token.filter(\.isLetter).count >= 2 else { return false }
            return true
        }

        // Must start with an ASCII letter for camelCase / PascalCase
        guard let first = token.first, first.isLetter else { return false }

        // camelCase: starts lowercase, contains at least one uppercase letter (e.g. extractTerms, macOS, gRPC)
        if first.isLowercase {
            return token.dropFirst().contains(where: \.isUppercase)
        }

        // PascalCase: starts uppercase, contains both lowercase and another uppercase letter
        // (e.g. AudioRecorder, WhisperKit, NSWindow, CoreML, URLSession)
        if first.isUppercase {
            let tail = token.dropFirst()
            let lowerCount = tail.filter(\.isLowercase).count
            let upperCount = tail.filter(\.isUppercase).count
            guard lowerCount >= 1, upperCount >= 1 else { return false }
            // Exclude pluralized acronyms like "APIs" / "URLs" from PascalCase
            if lowerCount == 1 && token.hasSuffix("s") {
                return false
            }
            return true
        }

        return false
    }

    private static func isAcronym(_ token: String) -> Bool {
        guard token.count >= 2, token.count <= 10 else { return false }
        var upperCount = 0
        for ch in token {
            guard ch.isASCII && (ch.isUppercase || ch.isNumber) else { return false }
            if ch.isUppercase { upperCount += 1 }
        }
        guard upperCount >= 2 else { return false }
        return !uppercaseStopwords.contains(token)
    }

    private static func isPlainCapitalizedWord(_ token: String) -> Bool {
        guard token.count >= 2,
              let first = token.first, first.isLetter, first.isUppercase else { return false }
        var hasLower = false
        for ch in token.dropFirst() {
            if ch.isLowercase {
                hasLower = true
            } else if ch == "-" || ch == "'" || ch == "\u{2019}" {
                continue
            } else if ch.isUppercase {
                // Allow capitalized segment after hyphen or apostrophe (e.g. Jean-Luc, O'Brien)
                continue
            } else {
                return false
            }
        }
        return hasLower && !token.hasSuffix("-") && !token.hasSuffix("'") && !token.hasSuffix("\u{2019}")
    }

    private static func isNumericOrVersionNoise(_ token: String) -> Bool {
        if token.allSatisfy({ $0.isNumber || $0 == "." || $0 == "," || $0 == "-" || $0 == "+" || $0 == "%" || $0 == ":" }) {
            return true
        }
        // Version strings like v1.2, v1.13.0, v2
        if (token.hasPrefix("v") || token.hasPrefix("V")),
           token.count >= 2,
           token.dropFirst().first?.isNumber == true,
           token.dropFirst().allSatisfy({ $0.isNumber || $0 == "." }) {
            return true
        }
        // Numeric-leading units like 500ms, 16kHz, 32px
        if token.first?.isNumber == true && !token.contains(".") {
            return true
        }
        return false
    }

    // MARK: - Punctuation & Delimiter Helpers

    private struct TokenMeta {
        let hadLeadingBreak: Bool
        let hadTrailingBreak: Bool
        let hadTrailingColon: Bool
        let endsSentence: Bool
    }

    private static func stripOuterPunctuation(from raw: String) -> (text: String, meta: TokenMeta) {
        var start = raw.startIndex
        var end = raw.endIndex
        var hadLeadingBreak = false
        var hadTrailingBreak = false
        var hadTrailingColon = false
        var endsSentence = false

        while start < end, outerLeadingChars.contains(raw[start]) {
            hadLeadingBreak = true
            start = raw.index(after: start)
        }

        while end > start {
            let prev = raw.index(before: end)
            let ch = raw[prev]
            if outerTrailingChars.contains(ch) {
                hadTrailingBreak = true
                if ch == ":" { hadTrailingColon = true }
                if sentenceEndingChars.contains(ch) { endsSentence = true }
                end = prev
            } else {
                break
            }
        }

        let text = start < end ? String(raw[start..<end]) : ""
        return (text, TokenMeta(
            hadLeadingBreak: hadLeadingBreak,
            hadTrailingBreak: hadTrailingBreak,
            hadTrailingColon: hadTrailingColon,
            endsSentence: endsSentence
        ))
    }

    private static func stripPossessiveSuffix(_ token: String) -> String {
        if token.hasSuffix("'s") || token.hasSuffix("\u{2019}s") {
            return String(token.dropLast(2))
        }
        return token
    }

    private static func isStandaloneSeparator(_ chunk: String) -> Bool {
        chunk.allSatisfy { separatorOnlyChars.contains($0) }
    }

    private static func isClauseBoundarySeparator(_ chunk: String) -> Bool {
        chunk.contains(where: { clauseBoundaryChars.contains($0) })
    }

    private static func containsCodeOrAssignmentDelimiter(_ text: String) -> Bool {
        if firstInteriorAssignmentEquals(in: text) != nil { return true }
        if let colon = text.firstIndex(of: ":"),
           colon > text.startIndex, text.index(after: colon) < text.endIndex {
            return true
        }
        return text.contains(where: { codeSplitDelimiters.contains($0) })
    }

    /// Finds an `=` that separates a key and value (not trailing base64 `=`/`==` padding).
    private static func firstInteriorAssignmentEquals(in text: String) -> String.Index? {
        guard let eq = text.firstIndex(of: "="), eq > text.startIndex else { return nil }
        let after = text[text.index(after: eq)...]
        guard !after.isEmpty, !after.allSatisfy({ $0 == "=" }) else { return nil }
        return eq
    }

    private static func lastIdentifierPiece(in text: String) -> String {
        let parts = text.split(whereSeparator: { codeSplitDelimiters.contains($0) })
        guard let last = parts.last else { return "" }
        return stripOuterPunctuation(from: String(last)).text
    }

    // MARK: - Static Lookup Tables

    private static let outerLeadingChars: Set<Character> = [
        "(", "[", "{", "<", "\"", "'", "`", "\u{201C}", "\u{2018}",
        "#", "*", "•", "·", "~", "!", "?", ",", ";", ":", "."
    ]

    private static let outerTrailingChars: Set<Character> = [
        ")", "]", "}", ">", "\"", "'", "`", "\u{201D}", "\u{2019}",
        ",", ";", ":", ".", "!", "?", "…", "*", "~"
    ]

    private static let sentenceEndingChars: Set<Character> = [
        ".", "!", "?", "…", ";", ":"
    ]

    private static let separatorOnlyChars: Set<Character> = [
        "-", "—", "–", "|", "•", "·", "/", "\\", ":", ";", "=", ">", "<", "+", "*", "~"
    ]

    private static let clauseBoundaryChars: Set<Character> = [
        "-", "—", "–", "|", "•", "·", "/", ":", ";"
    ]

    private static let codeSplitDelimiters: Set<Character> = [
        "(", ")", "[", "]", "{", "}", "<", ">", ",", ";",
        "\"", "'", "`", "|", "~", "^", "&", "%", "$", "#", "\\", "?", "!", "*"
    ]

    private static let lowercaseSecretPrefixes: [String] = [
        "sk_live_", "sk_test_", "pk_live_", "pk_test_", "rk_live_", "rk_test_",
        "ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat_",
        "glpat-", "xoxb-", "xoxp-", "xoxa-", "xoxr-", "xoxs-", "pypi-"
    ]

    private static let awsKeyPrefixes: [String] = [
        "AKIA", "ASIA", "AIDA", "AROA", "ANPA", "ANVA"
    ]

    private static let sensitiveKeyNames: Set<String> = [
        "authorization", "bearer", "password", "passwd", "pwd", "secret",
        "token", "api_key", "apikey", "api-key", "x-api-key", "access_key",
        "access-key", "private_key", "private-key", "client_secret", "client-secret",
        "cookie", "credentials", "auth_token", "access_token", "refresh_token",
        "id_token", "session_token"
    ]

    private static let knownFileExtensions: Set<String> = [
        "swift", "py", "ts", "tsx", "js", "jsx", "mjs", "cjs", "rs", "go", "rb",
        "java", "kt", "kts", "c", "cc", "cpp", "cxx", "h", "hh", "hpp", "m", "mm",
        "cs", "php", "sh", "zsh", "bash", "fish", "sql", "json", "jsonl", "yaml",
        "yml", "toml", "xml", "plist", "md", "mdx", "txt", "html", "htm", "css",
        "scss", "sass", "less", "vue", "svelte", "pbxproj", "xcconfig", "xcodeproj",
        "xcworkspace", "gradle", "cmake", "proto", "graphql", "gql", "tf", "hcl",
        "ini", "cfg", "conf", "csv", "tsv", "wav", "mp3", "m4a", "aac", "flac",
        "png", "jpg", "jpeg", "gif", "webp", "svg", "pdf", "app", "dmg", "pkg",
        "zip", "tar", "gz", "mlmodelc", "mlpackage", "log", "lock", "mod", "sum",
        "ex", "exs", "erl", "hs", "ml", "zig", "nim", "dart", "lua", "scala",
        "clj", "vim", "el", "tex", "dockerfile", "makefile"
    ]

    private static let uppercaseStopwords: Set<String> = [
        "NO", "OK", "TO", "IN", "ON", "AT", "OF", "OR", "AS", "IS", "IT", "BY",
        "UP", "IF", "SO", "WE", "HE", "ME", "MY", "US", "AN", "AM", "DO", "GO",
        "BE", "RE", "FW", "VS",
        "THE", "AND", "FOR", "NOT", "ARE", "BUT", "YOU", "ALL", "CAN", "HER",
        "WAS", "ONE", "OUR", "OUT", "NEW", "NOW", "YES", "GET", "SET", "ADD",
        "RUN", "USE", "END", "TOP", "OFF", "SEE", "TRY", "HOW", "WHY", "WHO",
        "HIS", "HAS", "HAD", "ITS", "MAY", "OLD", "OWN", "SAY", "SHE", "TOO",
        "TWO", "WAY", "DAY", "DID", "LET", "PUT",
        "WHAT", "WHEN", "WITH", "FROM", "THIS", "THAT", "HAVE", "WILL", "YOUR",
        "HERE", "ONLY", "ALSO", "MORE", "VERY", "JUST", "INTO", "OVER", "THEN",
        "THAN", "EACH", "SOME", "SUCH", "LIKE", "MUST", "BOTH", "DOES", "DONE",
        "TODO", "NOTE", "FIX", "EDIT", "FILE", "VIEW", "HELP", "SAVE", "OPEN",
        "COPY", "PASTE", "CLOSE", "ERROR", "WARN", "INFO", "DEBUG", "PASS",
        "FAIL", "TRUE", "FALSE", "NULL", "NONE", "VOID", "MAIN", "TEST", "NAME",
        "TYPE", "TEXT", "CODE", "DATA", "LIST", "ITEM", "USER", "TIME", "DATE",
        "README", "WARNING", "SECRET", "TOKEN", "PASSWORD", "BEARER"
    ]

    private static let alwaysSkipProperNouns: Set<String> = [
        "the", "a", "an", "and", "or", "but", "nor", "for", "yet", "so",
        "in", "on", "at", "to", "of", "by", "from", "with", "into", "onto",
        "re", "fwd", "fw", "subject", "bearer", "basic", "authorization",
        "password", "passwd", "secret", "token", "cookie",
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "january", "february", "march", "april", "may", "june", "july", "august",
        "september", "october", "november", "december",
        "today", "tomorrow", "yesterday",
        "untitled", "draft", "inbox", "sent", "unread", "settings", "preferences",
        "window", "file", "edit", "view", "help", "search", "general", "default",
        "error", "warning", "todo", "fixme", "cancel", "submit", "loading", "ready"
    ]

    private static let sentenceInitialStopwords: Set<String> = [
        "the", "a", "an", "this", "that", "these", "those", "it", "its",
        "he", "she", "they", "them", "we", "you", "my", "our", "your", "his", "her", "their",
        "there", "here", "where", "when", "what", "which", "who", "whom", "whose", "why", "how",
        "if", "in", "on", "at", "to", "for", "of", "with", "by", "from", "as", "into",
        "about", "after", "before", "during", "under", "over", "between", "through",
        "without", "within", "since", "until", "while", "although", "though", "because", "unless",
        "however", "therefore", "moreover", "furthermore", "meanwhile", "otherwise", "instead",
        "also", "then", "now", "next", "first", "second", "third", "finally", "lastly",
        "please", "thanks", "thank", "hello", "hi", "hey", "dear", "good", "great", "sure",
        "yes", "no", "not", "never", "always", "just", "only", "even", "still", "already",
        "maybe", "perhaps", "probably", "actually", "basically", "honestly", "anyway", "well",
        "so", "but", "and", "or", "nor", "yet", "all", "any", "some", "each", "every",
        "both", "either", "neither", "many", "much", "most", "more", "few", "several",
        "other", "another", "such", "same", "new", "old", "make", "let", "use", "check",
        "see", "look", "note", "add", "update", "fix", "remove", "delete", "create",
        "build", "run", "test", "set", "get", "keep", "take", "give", "find", "send",
        "read", "write", "open", "close", "start", "stop", "try", "need", "want",
        "can", "could", "would", "should", "will", "shall", "may", "might", "must",
        "do", "does", "did", "is", "are", "was", "were", "be", "been", "being",
        "have", "has", "had", "contact", "review", "configure", "enable", "disable",
        "document", "page", "tab", "chapter", "section", "step", "item", "part", "version",
        "return", "import", "struct", "class", "enum", "func", "protocol", "extension",
        "private", "public", "internal", "static", "final", "guard", "switch", "case",
        "break", "continue", "throw", "throws", "async", "await", "override", "self",
        "super", "true", "false", "nil", "null", "none", "void", "var", "const", "type",
        "interface", "export", "package", "module", "def", "elif", "else", "except",
        "lambda", "pass", "raise", "yield"
    ]
}
