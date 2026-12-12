import Foundation

/// Works out what a user changed after a dictation was pasted, so the fixes
/// they made by hand can be learned instead of retyped in Settings.
///
/// Word-level, substitution-only on purpose: rewording a sentence is
/// editing, not a mishearing, and must not be learned as a rule. Proposed
/// fixes are one-word-for-one-word swaps at the same position, or a short
/// misheard phrase merged into or split from one word ("get hub" ->
/// "GitHub") when both sides spell nearly the same letters.
enum DictationDiff {
    /// Longest phrase, in words, learned as one merged or split fix.
    private static let maxPhraseWords = 3

    /// Words too ordinary to be worth a permanent rule. Whisper getting
    /// "the"/"a" wrong is a one-off, not a vocabulary gap (Wispr Flow
    /// filters common words from auto-learning for the same reason).
    private static let commonWords: Set<String> = [
        "a", "an", "the", "and", "or", "but", "so", "if", "then", "than",
        "is", "are", "was", "were", "be", "been", "am", "do", "does", "did",
        "have", "has", "had", "i", "you", "he", "she", "it", "we", "they",
        "me", "him", "her", "us", "them", "my", "your", "his", "its", "our",
        "their", "this", "that", "these", "those", "to", "of", "in", "on",
        "at", "for", "with", "from", "by", "as", "not", "no", "yes", "can",
        "will", "would", "should", "could", "just", "very", "really", "now",
        "up", "out", "one", "two", "too", "there", "here", "what", "when",
        "where", "who", "how", "why", "all", "any", "some", "more", "most",
    ]

    /// Proposed `wrong -> right` pairs, in reading order and de-duplicated.
    /// Empty when the edit was a rewrite rather than a set of word fixes.
    static func proposedCorrections(original: String, edited: String) -> [(wrong: String, right: String)] {
        guard original.utf8.count <= 32_768, edited.utf8.count <= 32_768 else { return [] }
        let originalWords = words(in: original)
        let editedWords = words(in: edited)
        guard !originalWords.isEmpty, !editedWords.isEmpty else { return [] }

        var proposals: [(wrong: String, right: String)] = []
        var seen = Set<String>()
        for (wrong, right) in replacements(originalWords, editedWords) {
            guard isLearnable(wrong: wrong, right: right) else { continue }
            let key = wrong.lowercased()
            guard seen.insert(key).inserted else { continue }
            proposals.append((wrong, right))
        }
        return proposals
    }

    private static func isLearnable(wrong: String, right: String) -> Bool {
        guard !wrong.isEmpty, !right.isEmpty else { return false }
        // Pure casing/punctuation differences are the formatter's job.
        guard wrong.lowercased() != right.lowercased() else { return false }
        if wrong.contains(" ") || right.contains(" ") {
            // "in to" -> "into" is grammar, not a vocabulary gap.
            let heard = wrong.split(separator: " ")
            guard !heard.allSatisfy({ commonWords.contains($0.lowercased()) }) else { return false }
            return spellsAlike(wrong, right)
        }
        guard !commonWords.contains(wrong.lowercased()) else { return false }
        guard wrong.count > 2, right.count > 1 else { return false }
        return true
    }

    /// Replaced runs between the words both texts share, found from their
    /// longest common subsequence. Pure insertions and deletions are
    /// editing, so only runs with words on both sides become candidates.
    private static func replacements(_ before: [String], _ after: [String]) -> [(String, String)] {
        // Guard against pathological inputs: the LCS table is O(n*m).
        guard before.count <= 400, after.count <= 400 else { return [] }
        let left = before.map { $0.lowercased() }
        let right = after.map { $0.lowercased() }
        var lengths = Array(
            repeating: Array(repeating: 0, count: after.count + 1),
            count: before.count + 1
        )
        for i in stride(from: before.count - 1, through: 0, by: -1) {
            for j in stride(from: after.count - 1, through: 0, by: -1) {
                lengths[i][j] = left[i] == right[j]
                    ? lengths[i + 1][j + 1] + 1
                    : max(lengths[i + 1][j], lengths[i][j + 1])
            }
        }

        var result: [(String, String)] = []
        var heard: [String] = [], typed: [String] = []
        var i = 0, j = 0
        while i < before.count || j < after.count {
            if i < before.count, j < after.count, left[i] == right[j] {
                result += pairs(heard, typed)
                heard = []
                typed = []
                i += 1
                j += 1
            } else if j == after.count || (i < before.count && lengths[i + 1][j] >= lengths[i][j + 1]) {
                heard.append(before[i])
                i += 1
            } else {
                typed.append(after[j])
                j += 1
            }
        }
        return result + pairs(heard, typed)
    }

    /// Equal-length runs pair word by word. A run that merges into or
    /// splits from one word becomes a single phrase fix. Any other shape
    /// is a rewrite with no unambiguous pairing, so it proposes nothing.
    private static func pairs(_ heard: [String], _ typed: [String]) -> [(String, String)] {
        if heard.count == typed.count {
            return Array(zip(heard, typed))
        }
        guard min(heard.count, typed.count) == 1,
              max(heard.count, typed.count) <= maxPhraseWords else { return [] }
        return [(heard.joined(separator: " "), typed.joined(separator: " "))]
    }

    /// A merge or split of the same sounds keeps most of its letters
    /// ("get hub" / "GitHub"); a reworded phrase does not.
    private static func spellsAlike(_ a: String, _ b: String) -> Bool {
        let x = Array(a.lowercased().filter { $0.isLetter || $0.isNumber })
        let y = Array(b.lowercased().filter { $0.isLetter || $0.isNumber })
        guard !x.isEmpty, !y.isEmpty, max(x.count, y.count) <= 128 else { return false }
        var previous = Array(0...y.count)
        for i in 1...x.count {
            var current = [i] + Array(repeating: 0, count: y.count)
            for j in 1...y.count {
                current[j] = x[i - 1] == y[j - 1]
                    ? previous[j - 1]
                    : 1 + min(previous[j - 1], previous[j], current[j - 1])
            }
            previous = current
        }
        return previous[y.count] * 2 <= max(x.count, y.count)
    }

    private static func words(in text: String) -> [String] {
        text.split(whereSeparator: { $0.isWhitespace }).map { trimPunctuation(String($0)) }.filter { !$0.isEmpty }
    }

    private static func trimPunctuation(_ word: String) -> String {
        word.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
    }
}
