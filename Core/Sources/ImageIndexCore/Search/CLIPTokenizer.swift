import Foundation

/// The standard CLIP BPE tokenizer (vocab 49408, context length 77), as used
/// by MobileCLIP's text encoder. Vocabulary is derived from the bundled
/// `clip-merges.txt` (OpenAI CLIP, MIT license) exactly the way the reference
/// Python implementation builds it: 256 byte-units, their `</w>` variants,
/// one entry per merge, then the two special tokens.
public final class CLIPTokenizer: Sendable {
    public static let contextLength = 77
    public let startToken: Int32
    public let endToken: Int32

    private let encoder: [String: Int32]
    private let bpeRanks: [Pair: Int]
    private let byteEncoder: [UInt8: Character]

    private struct Pair: Hashable {
        let first: String
        let second: String
    }

    public enum TokenizerError: Error {
        case mergesFileMissing
    }

    public convenience init() throws {
        guard let url = Bundle.module.url(forResource: "clip-merges", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8)
        else { throw TokenizerError.mergesFileMissing }
        self.init(mergesText: text)
    }

    public init(mergesText: String) {
        // GPT-2 byte→unicode table. Insertion order matters: the vocabulary
        // lists printable bytes first, then the remapped ones — identical to
        // the reference Python implementation, NOT sorted by byte value.
        let printable: [Int] = Array(33...126) + Array(161...172) + Array(174...255)
        let printableSet = Set(printable)
        var bytesInOrder = printable
        var scalarsInOrder = printable
        var next = 0
        for byte in 0...255 where !printableSet.contains(byte) {
            bytesInOrder.append(byte)
            scalarsInOrder.append(256 + next)
            next += 1
        }
        var byteEncoder: [UInt8: Character] = [:]
        var units: [String] = []
        units.reserveCapacity(256)
        for (byte, scalar) in zip(bytesInOrder, scalarsInOrder) {
            let character = Character(UnicodeScalar(scalar)!)
            byteEncoder[UInt8(byte)] = character
            units.append(String(character))
        }
        self.byteEncoder = byteEncoder

        // Only the first line is a "#version" header — real merges can start
        // with a literal '#' (hashtag pieces), so don't filter by prefix.
        var lines = mergesText.split(separator: "\n", omittingEmptySubsequences: true)[...]
        if lines.first?.hasPrefix("#version") == true {
            lines = lines.dropFirst()
        }
        var merges: [(String, String)] = []
        merges.reserveCapacity(lines.count)
        for line in lines {
            let parts = line.split(separator: " ")
            guard parts.count == 2 else { continue }
            merges.append((String(parts[0]), String(parts[1])))
        }

        var ranks: [Pair: Int] = [:]
        ranks.reserveCapacity(merges.count)
        for (rank, merge) in merges.enumerated() {
            ranks[Pair(first: merge.0, second: merge.1)] = rank
        }
        self.bpeRanks = ranks

        // Vocabulary order: byte units, byte units + "</w>", merges, specials.
        var vocab: [String] = units
        vocab += units.map { $0 + "</w>" }
        vocab += merges.map { $0.0 + $0.1 }
        vocab += ["<|startoftext|>", "<|endoftext|>"]

        var encoder: [String: Int32] = [:]
        encoder.reserveCapacity(vocab.count)
        for (index, token) in vocab.enumerated() {
            encoder[token] = Int32(index)
        }
        self.encoder = encoder
        self.startToken = encoder["<|startoftext|>"] ?? 49406
        self.endToken = encoder["<|endoftext|>"] ?? 49407
    }

    /// Padded, truncated token sequence of exactly `contextLength`,
    /// always start-token-led and end-token-terminated.
    public func encode(_ text: String) -> [Int32] {
        var tokens: [Int32] = [startToken]
        for word in Self.splitWords(in: cleaned(text)) {
            let encoded = byteEncode(word)
            for piece in bpe(encoded) {
                if let id = encoder[piece] {
                    tokens.append(id)
                }
            }
            if tokens.count > Self.contextLength { break }
        }
        if tokens.count > Self.contextLength - 1 {
            tokens = Array(tokens.prefix(Self.contextLength - 1))
        }
        tokens.append(endToken)
        while tokens.count < Self.contextLength {
            tokens.append(0)
        }
        return tokens
    }

    // MARK: Pieces

    private func cleaned(_ text: String) -> String {
        text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    private static let wordPattern: NSRegularExpression = {
        let pattern = "<\\|startoftext\\|>|<\\|endoftext\\|>|'s|'t|'re|'ve|'m|'ll|'d|[\\p{L}]+|[\\p{N}]|[^\\s\\p{L}\\p{N}]+"
        return try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()

    private static func splitWords(in text: String) -> [String] {
        let ns = text as NSString
        let matches = wordPattern.matches(in: text, range: NSRange(location: 0, length: ns.length))
        return matches.map { ns.substring(with: $0.range) }
    }

    private func byteEncode(_ word: String) -> String {
        String(Array(word.utf8).compactMap { byteEncoder[$0] })
    }

    private func bpe(_ token: String) -> [String] {
        guard !token.isEmpty else { return [] }
        var word: [String] = token.dropLast().map(String.init)
        word.append(String(token.last!) + "</w>")
        if word.count == 1 { return word }

        while word.count > 1 {
            var best: (pair: Pair, rank: Int)?
            for i in 0 ..< word.count - 1 {
                let pair = Pair(first: word[i], second: word[i + 1])
                if let rank = bpeRanks[pair], rank < (best?.rank ?? .max) {
                    best = (pair, rank)
                }
            }
            guard let (pair, _) = best else { break }

            var merged: [String] = []
            merged.reserveCapacity(word.count)
            var i = 0
            while i < word.count {
                if i < word.count - 1, word[i] == pair.first, word[i + 1] == pair.second {
                    merged.append(pair.first + pair.second)
                    i += 2
                } else {
                    merged.append(word[i])
                    i += 1
                }
            }
            word = merged
        }
        return word
    }
}
