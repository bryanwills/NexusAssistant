import Foundation

/// Decides whether something said in voice mode means "end the conversation".
///
/// Voice mode keeps listening after every reply until one of these is heard, or the
/// user closes it. Matching is deliberately strict: a short utterance only counts when,
/// after taking out the exit phrase, every word left is a filler like "okay" or "thanks".
/// So "okay thanks, that's all" ends the conversation, but "stop the timer" does not.
nonisolated enum VoiceExitPhrases {
    /// Exit phrases, written the way `normalize` writes them (no apostrophes, lowercase).
    static let phrases: [String] = [
        "stop", "goodbye", "bye", "bye bye", "end conversation", "end the conversation",
        "thats all", "that is all", "that will be all", "thatll be all",
        "thats it", "that is it", "im done", "i am done", "were done", "we are done",
        "end call", "hang up", "talk to you later", "talk later", "later",
        "goodbye nexus", "bye nexus",
    ]

    /// Words that may surround an exit phrase without changing its meaning.
    static let fillers: Set<String> = [
        "ok", "okay", "alright", "all", "right", "thanks", "thank", "you", "nexus",
        "cool", "great", "perfect", "good", "for", "now", "today", "so", "hey", "then", "and",
        "yeah", "yes", "no", "please", "very", "much", "here",
    ]

    /// Longest utterance (in words) that can still count as an exit.
    static let maxWords = 8

    static func isExit(_ text: String) -> Bool {
        let words = normalize(text).split(separator: " ").map(String.init)
        guard !words.isEmpty, words.count <= maxWords else { return false }

        // Try longer phrases first so "that is all" wins over "all" being a filler.
        let candidates = phrases
            .map { $0.split(separator: " ").map(String.init) }
            .sorted { $0.count > $1.count }

        for phrase in candidates {
            guard let range = firstRange(of: phrase, in: words) else { continue }
            var rest = words
            rest.removeSubrange(range)
            if rest.allSatisfy({ fillers.contains($0) }) {
                return true
            }
        }
        return false
    }

    /// Lowercases, drops apostrophes ("that's" becomes "thats"), turns any other
    /// non-letter into a space and collapses runs of spaces.
    static func normalize(_ text: String) -> String {
        let lowered = text.lowercased()
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "\u{2019}", with: "")
        let lettersOnly = lowered.replacingOccurrences(of: "[^a-z]+", with: " ", options: .regularExpression)
        return lettersOnly.split(separator: " ").joined(separator: " ")
    }

    private static func firstRange(of phrase: [String], in words: [String]) -> Range<Int>? {
        guard !phrase.isEmpty, phrase.count <= words.count else { return nil }
        for start in 0...(words.count - phrase.count) where Array(words[start..<(start + phrase.count)]) == phrase {
            return start..<(start + phrase.count)
        }
        return nil
    }
}
