// SearchEngine.swift
//
// What: finds and ranks history items for what you type in the search box.
// Why:  the first version used one SQL "LIKE" match: the words had to appear
//       exactly as typed and next to each other, only the first 1,000
//       characters were searched, typos found nothing, and results were just
//       newest-first. This engine fixes all of that.
//
// How a search works:
//   1. Text is "folded": lowercase, accents removed (café → cafe).
//   2. The query is split into words. EVERY word must match somewhere in the
//      item (its full text, the words read from an image, or the app name),
//      in any order.
//   3. Each word scores by how well it matches:
//        whole word  3.0   ·   start of a word  2.2   ·   inside a word  1.5
//        typo (1–2 letters off, only if nothing matched exactly)  1.0 / 0.7
//   4. Bonuses: all words together as a phrase +2, match near the start +0.5,
//      pinned +1, and up to +1.5 for recent items (fades over about a week).
//   5. Highest score first; ties go to the newer item.
//
// It is plain Swift with no database or UI, so it's fast to test, and the app
// runs it in the background so typing never stutters.

import Foundation

/// What the engine needs to know about one history item.
struct SearchEntry: Sendable, Equatable {
    var id: Int64
    /// The item's full text (up to 20,000 characters), or its preview.
    var text: String
    /// Words read from an image by OCR, if any.
    var ocrText: String?
    var appName: String?
    var createdAt: Date
    var isPinned: Bool
}

struct SearchEngine: Sendable {
    /// One entry, pre-processed once so each keystroke is cheap.
    private struct Prepared: Sendable {
        let id: Int64
        let createdAt: Date
        let isPinned: Bool
        /// Folded text + OCR text + app name, for "inside a word" and phrase matches.
        let haystack: String
        /// The first 120 folded characters: matches here get a small bonus.
        let head: String
        /// Every distinct word, for whole-word and start-of-word matches.
        let wordSet: Set<String>
        /// Distinct words for typo matching (capped so huge items stay fast).
        let typoWords: [[UInt32]]
    }

    private let entries: [Prepared]

    init(entries: [SearchEntry]) {
        self.entries = entries.map { entry in
            let text = Self.fold(entry.text)
            let extra = [entry.ocrText, entry.appName].compactMap { $0 }.map(Self.fold).joined(separator: "\n")
            let haystack = extra.isEmpty ? text : text + "\n" + extra
            let words = Self.words(in: haystack)
            var seen = Set<String>()
            let distinct = words.filter { seen.insert($0).inserted }
            return Prepared(
                id: entry.id,
                createdAt: entry.createdAt,
                isPinned: entry.isPinned,
                haystack: haystack,
                head: String(text.prefix(120)),
                wordSet: seen,
                typoWords: distinct.prefix(400).filter { $0.count >= 3 }.map { $0.unicodeScalars.map(\.value) }
            )
        }
    }

    /// The ids of matching items, best first.
    func search(_ query: String, now: Date = .now, limit: Int = 200) -> [Int64] {
        let foldedQuery = Self.fold(query).trimmingCharacters(in: .whitespacesAndNewlines)
        let terms = Self.words(in: foldedQuery)
        guard !terms.isEmpty else { return [] }
        let phrase = terms.joined(separator: " ")

        // Pass 1: exact matches only. Pass 2 (only if that found few): allow typos.
        var scored = rank(terms: terms, phrase: phrase, now: now, allowTypos: false)
        if scored.count < 20 {
            scored = rank(terms: terms, phrase: phrase, now: now, allowTypos: true)
        }
        return scored
            .sorted { $0.score != $1.score ? $0.score > $1.score : $0.createdAt > $1.createdAt }
            .prefix(limit)
            .map { $0.id }
    }

    // MARK: - Scoring

    private func rank(terms: [String], phrase: String, now: Date, allowTypos: Bool) -> [(id: Int64, score: Double, createdAt: Date)] {
        let termScalars = terms.map { $0.unicodeScalars.map(\.value) }
        var results: [(id: Int64, score: Double, createdAt: Date)] = []

        for entry in entries {
            var total = 0.0
            var matchedAll = true
            for (index, term) in terms.enumerated() {
                let score = Self.score(term: term, scalars: termScalars[index], in: entry, allowTypos: allowTypos)
                if score == 0 { matchedAll = false; break }
                total += score
            }
            guard matchedAll else { continue }

            if terms.count > 1, entry.haystack.contains(phrase) { total += 2 }
            if entry.head.contains(terms[0]) { total += 0.5 }
            if entry.isPinned { total += 1 }
            let ageDays = max(0, now.timeIntervalSince(entry.createdAt)) / 86_400
            total += 1.5 * exp(-ageDays / 7)

            results.append((entry.id, total, entry.createdAt))
        }
        return results
    }

    private static func score(term: String, scalars: [UInt32], in entry: Prepared, allowTypos: Bool) -> Double {
        if entry.wordSet.contains(term) { return 3.0 }
        if entry.wordSet.contains(where: { $0.hasPrefix(term) }) { return 2.2 }
        if entry.haystack.contains(term) { return 1.5 }

        // Typos: only for words of 4+ letters (short words would match everything).
        guard allowTypos, scalars.count >= 4 else { return 0 }
        let maxDistance = scalars.count >= 8 ? 2 : 1
        var best = Int.max
        for word in entry.typoWords where abs(word.count - scalars.count) <= maxDistance
            || word.count > scalars.count { // also compare with the start of longer words ("bangalor" ~ "bangalore…")
            let candidate = word.count > scalars.count + maxDistance ? Array(word.prefix(scalars.count)) : word
            let distance = editDistance(scalars, candidate, limit: maxDistance)
            if distance < best { best = distance }
            if best == 1 { break }
        }
        // editDistance returns maxDistance + 1 for "too different", so check the limit first.
        guard best <= maxDistance else { return 0 }
        switch best {
        case 0, 1: return 1.0
        case 2: return 0.7
        default: return 0
        }
    }

    // MARK: - Text helpers

    /// Lowercase, accents and full-width characters removed.
    static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    /// Splits text into words (letters and digits); everything else separates.
    static func words(in text: String) -> [String] {
        text.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    /// How many single-letter edits (insert, delete, change, or swap two
    /// neighbours) turn `a` into `b`. Stops early and returns limit + 1 once it
    /// can't be within `limit`.
    static func editDistance(_ a: [UInt32], _ b: [UInt32], limit: Int) -> Int {
        if abs(a.count - b.count) > limit { return limit + 1 }
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var previousPrevious = [Int](repeating: 0, count: b.count + 1)
        var previous = Array(0...b.count)
        var current = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            current[0] = i
            var rowMinimum = current[0]
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                var value = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + cost)
                if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] {
                    value = min(value, previousPrevious[j - 2] + 1) // swapped neighbours ("recieve")
                }
                current[j] = value
                rowMinimum = min(rowMinimum, value)
            }
            if rowMinimum > limit { return limit + 1 }
            (previousPrevious, previous, current) = (previous, current, previousPrevious)
        }
        return previous[b.count]
    }
}

/// Keeps one ready-to-use engine and rebuilds it only after history changes.
/// Safe to use from a background thread.
final class SearchService: @unchecked Sendable {
    private let lock = NSLock()
    private var engine: SearchEngine?

    /// Call after anything in history changes (new copy, delete, pin, OCR…).
    func invalidate() {
        lock.withLock { engine = nil }
    }

    /// Matching item ids, best first. Builds the engine from the store if needed.
    func search(_ query: String, store: HistoryStore, now: Date = .now) -> [Int64] {
        let ready: SearchEngine = lock.withLock {
            if let engine { return engine }
            let built = SearchEngine(entries: (try? store.searchEntries()) ?? [])
            engine = built
            return built
        }
        return ready.search(query, now: now)
    }
}
