import Foundation

/// Caramel-2 tokenizer: the HF `tokenizer.json` BPE pipeline with the
/// upstream normalizer (prepend "▁", spaces → "▁"), no pre-tokenizer, and
/// byte fallback for characters outside the vocabulary. Mirrors upstream
/// `caramel.py`'s `CaramelTokenizer`, so prompt token IDs match the model.
struct CaramelTokenizer: Sendable {

    static let bosID = 1
    static let audioStartID = 101

    /// Pause tokens are plain IDs in the acoustic model's embedding table
    /// (see PAUSE_TOKENS in caramel.py).
    private static let pauseTokens: [(text: String, id: Int)] = [
        ("<p:200>", 73442),
        ("<p:500>", 73443),
        ("<p:900>", 73444),
    ]

    private struct Pair: Hashable, Sendable {
        let a: String
        let b: String
    }

    private let vocab: [String: Int]
    private let ranks: [Pair: Int]
    private let unkID: Int

    init(tokenizerJSON url: URL) throws {
        let data = try Data(contentsOf: url)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let model = root["model"] as? [String: Any],
              let vocabRaw = model["vocab"] as? [String: Int],
              let mergesRaw = model["merges"] as? [Any]
        else {
            throw CaramelError.tokenizer("tokenizer.json is not a BPE tokenizer")
        }

        var ranks = [Pair: Int]()
        ranks.reserveCapacity(mergesRaw.count)
        for (index, entry) in mergesRaw.enumerated() {
            if let line = entry as? String {
                let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2 else { continue }
                ranks[Pair(a: String(parts[0]), b: String(parts[1]))] = index
            } else if let pair = entry as? [String], pair.count == 2 {
                ranks[Pair(a: pair[0], b: pair[1])] = index
            }
        }

        self.vocab = vocabRaw
        self.ranks = ranks
        self.unkID = vocabRaw["<unk>"] ?? 0
    }

    /// BOS + prompt tokens + AUDIO_START. Text is whitespace-collapsed first
    /// (upstream: `re.sub(r"\s+", " ", text.strip())`).
    func encodePrompt(_ text: String) -> [Int] {
        let collapsed = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        var ids = [Self.bosID]
        for chunk in Self.splitPauses(collapsed) {
            if let pause = Self.pauseTokens.first(where: { $0.text == chunk }) {
                ids.append(pause.id)
                continue
            }
            let trimmed = chunk.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            ids.append(contentsOf: encodeRaw(trimmed))
        }
        ids.append(Self.audioStartID)
        return ids
    }

    /// Splits on the three pause markers, keeping the markers as pieces.
    private static func splitPauses(_ text: String) -> [String] {
        var pieces: [String] = []
        var current = ""
        var index = text.startIndex
        while index < text.endIndex {
            if text[index] == "<", let match = pauseTokens.first(where: { text[index...].hasPrefix($0.text) }) {
                pieces.append(current)
                current = ""
                pieces.append(match.text)
                index = text.index(index, offsetBy: match.text.count)
                continue
            }
            current.append(text[index])
            index = text.index(after: index)
        }
        pieces.append(current)
        return pieces
    }

    private func encodeRaw(_ text: String) -> [Int] {
        // Normalizer: prepend one "▁", then replace every space with "▁".
        let normalized = "\u{2581}" + text.replacingOccurrences(of: " ", with: "\u{2581}")

        var symbols: [String] = []
        symbols.reserveCapacity(normalized.unicodeScalars.count)
        for scalar in normalized.unicodeScalars {
            let piece = String(scalar)
            if vocab[piece] != nil {
                symbols.append(piece)
            } else {
                // Byte fallback: one <0xXX> token per UTF-8 byte.
                for byte in piece.utf8 {
                    symbols.append(String(format: "<0x%02X>", byte))
                }
            }
        }

        // BPE: always merge the adjacent pair with the lowest merge rank.
        while symbols.count > 1 {
            var bestIndex = -1
            var bestRank = Int.max
            for i in 0..<(symbols.count - 1) {
                if let rank = ranks[Pair(a: symbols[i], b: symbols[i + 1])], rank < bestRank {
                    bestRank = rank
                    bestIndex = i
                }
            }
            if bestIndex < 0 { break }
            let merged = symbols[bestIndex] + symbols[bestIndex + 1]
            symbols.replaceSubrange(bestIndex...(bestIndex + 1), with: [merged])
        }

        return symbols.map { vocab[$0] ?? unkID }
    }
}
