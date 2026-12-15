import Foundation

/// Strips the custom-vocabulary list when the transcription model echoes it
/// back as "speech". On silence or unintelligible audio the model sometimes
/// emits its own biasing context, e.g.
/// `… phone number. 'Altegio', 'Strapi', 'Supabase', 'EvoClinic', 'Gem`
/// (streaming interims can stop mid-term, hence the truncated tail).
///
/// A run of comma-separated vocabulary terms counts as an echo when it is
/// - ≥ 2 quoted terms (nobody dictates quote marks around a list), or
/// - ≥ 4 unquoted terms in the same order as the vocabulary list.
/// A naturally spoken "Altegio, Strapi and Supabase" passes untouched.
/// Pure logic, unit-tested.
enum VocabularyEcho {
    private static let quotes: Set<Character> = ["'", "\"", "‘", "’", "“", "”", "«", "»", "`"]
    private static let minQuoted = 2
    private static let minOrderedUnquoted = 4

    static func strip(_ text: String, vocabulary: [String]) -> String {
        var index: [String: Int] = [:]
        for (i, term) in vocabulary.enumerated() {
            let key = term.trimmingCharacters(in: .whitespaces).lowercased()
            if !key.isEmpty, index[key] == nil { index[key] = i }
        }
        guard !index.isEmpty, text.contains(",") else { return text }
        // Longest first so "Evolution Clinic" wins over "Evolution".
        let terms = index.keys.sorted { $0.count > $1.count }

        var chars = Array(text)
        var removedAny = false
        while let cut = findRun(in: chars, index: index, terms: terms) {
            chars.removeSubrange(cut)
            removedAny = true
        }
        guard removedAny else { return text }
        Log.transcription.info("stripped echoed vocabulary list from transcript")
        return tidy(String(chars))
    }

    // MARK: - Run detection

    private struct Item { let vocabIndex: Int; let quoted: Bool }

    /// Range of the first echo run in `chars`, including the comma that
    /// follows it when the run is not at the end of the text.
    private static func findRun(in chars: [Character], index: [String: Int], terms: [String]) -> Range<Int>? {
        // Comma-separated pieces as half-open ranges into `chars`.
        var pieces: [Range<Int>] = []
        var start = 0
        for (i, c) in chars.enumerated() where c == "," {
            pieces.append(start..<i)
            start = i + 1
        }
        pieces.append(start..<chars.count)
        guard pieces.count >= 2 else { return nil }

        for first in 0..<(pieces.count - 1) {
            guard let (runStart, head) = trailingTerm(chars[pieces[first]], offset: pieces[first].lowerBound,
                                                      index: index, terms: terms) else { continue }
            var items = [head]
            var last = first
            while last + 1 < pieces.count, let item = wholeTerm(chars[pieces[last + 1]], index: index) {
                items.append(item)
                last += 1
            }
            // A streaming interim can stop mid-term: `…, 'Gem`.
            var truncatedTail = false
            if last + 1 == pieces.count - 1, items.allSatisfy(\.quoted),
               isTruncatedQuotedTerm(chars[pieces[last + 1]], terms: terms) {
                truncatedTail = true
                last += 1
            }
            let quotedCount = items.filter(\.quoted).count
            let ordered = zip(items, items.dropFirst()).allSatisfy { $0.vocabIndex < $1.vocabIndex }
            let isEcho = (quotedCount == items.count && items.count + (truncatedTail ? 1 : 0) >= minQuoted)
                || (ordered && items.count >= minOrderedUnquoted)
            guard isEcho else { continue }
            var end = pieces[last].upperBound
            if end < chars.count { end += 1 }  // swallow the following comma
            return runStart..<end
        }
        return nil
    }

    /// The vocabulary term (optionally quoted) that ends `piece`, preceded
    /// by the start of the piece, whitespace, or punctuation.
    private static func trailingTerm(_ piece: ArraySlice<Character>, offset: Int,
                                     index: [String: Int], terms: [String]) -> (Int, Item)? {
        var body = Array(piece)
        while let c = body.last, c.isWhitespace { body.removeLast() }
        var quoted = false
        if let c = body.last, quotes.contains(c) { body.removeLast(); quoted = true }
        let lower = String(body).lowercased()
        for term in terms where lower.hasSuffix(term) {
            var startInBody = body.count - term.count
            if startInBody > 0 {
                let before = body[startInBody - 1]
                if quoted {
                    guard quotes.contains(before) else { continue }
                    startInBody -= 1
                } else if !(before.isWhitespace || before.isPunctuation) {
                    continue
                }
            } else if quoted {
                continue
            }
            // Leave the whitespace before the run in place; tidy() fixes it.
            return (offset + startInBody, Item(vocabIndex: index[term]!, quoted: quoted))
        }
        return nil
    }

    /// `piece` is exactly one vocabulary term, optionally quoted, optionally
    /// followed by a sentence-ending period.
    private static func wholeTerm(_ piece: ArraySlice<Character>, index: [String: Int]) -> Item? {
        var s = String(piece).trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasSuffix(".") || s.hasSuffix("…") { s.removeLast() }
        var quoted = false
        if let f = s.first, let l = s.last, s.count >= 2, quotes.contains(f), quotes.contains(l) {
            s = String(s.dropFirst().dropLast())
            quoted = true
        }
        guard let i = index[s.lowercased()] else { return nil }
        return Item(vocabIndex: i, quoted: quoted)
    }

    private static func isTruncatedQuotedTerm(_ piece: ArraySlice<Character>, terms: [String]) -> Bool {
        let s = String(piece).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let f = s.first, quotes.contains(f) else { return false }
        let rest = String(s.dropFirst()).lowercased()
        return !rest.isEmpty && terms.contains { $0.hasPrefix(rest) }
    }

    private static func tidy(_ s: String) -> String {
        var out = s
        while out.contains("  ") { out = out.replacingOccurrences(of: "  ", with: " ") }
        out = out.replacingOccurrences(of: " ,", with: ",")
        return out.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ",")))
    }
}
