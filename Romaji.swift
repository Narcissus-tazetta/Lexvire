/// The katakana reading of the keys pressed in Apple's romaji input.
struct Romaji: Sendable {
    /// Nil when the keys do not make up a complete reading.
    var reading: String? {
        guard isKnown else { return nil }
        // The IME turns a last n into ん when the text is confirmed.
        return pending.isEmpty ? kana : pending == "n" ? kana + "ン" : nil
    }

    private var kana = ""
    private var pending = ""
    private var isKnown = true

    mutating func type(_ character: Character) {
        guard isKnown else { return }
        if let mark = Self.marks[character] {
            finish()
            kana.append(mark)
            return
        }
        guard character.isASCII, character.isLowercase || character.isNumber || character == "'" else { return giveUp() }
        if character.isNumber {
            finish()
            kana.append(character)
            return
        }
        pending.append(character)
        while !pending.isEmpty {
            // A single n may still become な.
            if pending != "n", let syllable = Self.syllables[pending] {
                kana += syllable
                pending = ""
            } else if Self.beginnings.contains(pending) {
                return
            } else if pending.first == "n" {
                kana += "ン"
                pending.removeFirst()
            } else if let first = pending.first, pending.count > 1, !"aiueo".contains(first),
                      pending.dropFirst().first == first || pending.hasPrefix("tch") {
                kana += "ッ"
                pending.removeFirst()
            } else {
                return giveUp()
            }
        }
    }

    /// Takes back one kana, or one letter that is not a kana yet, as the IME does.
    mutating func deleteBackward() {
        if !pending.isEmpty { pending.removeLast() } else if !kana.isEmpty { kana.removeLast() } else { giveUp() }
    }

    /// For keys whose effect on the reading is not followed.
    mutating func giveUp() {
        self = Romaji()
        isKnown = false
    }

    private mutating func finish() {
        if pending == "n" { kana += "ン" } else if !pending.isEmpty { return giveUp() }
        pending = ""
    }

    private static let marks: [Character: Character] = ["-": "ー", ",": "、", ".": "。", "?": "？", "!": "！", "[": "「", "]": "」", "/": "・"]

    private static let syllables: [String: String] = {
        var result = ["nn": "ン", "n'": "ン", "xn": "ン", "shi": "シ", "chi": "チ", "tsu": "ツ", "fu": "フ", "ji": "ジ",
                      "xtu": "ッ", "ltu": "ッ", "xtsu": "ッ", "ltsu": "ッ", "xwa": "ヮ", "lwa": "ヮ", "wi": "ウィ", "we": "ウェ", "vu": "ヴ",
                      "thi": "ティ", "dhi": "ディ", "thu": "テュ", "dhu": "デュ", "twu": "トゥ", "dwu": "ドゥ", "she": "シェ", "che": "チェ", "je": "ジェ", "ye": "イェ"]
        let rows = ["": "アイウエオ", "k": "カキクケコ", "s": "サシスセソ", "t": "タチツテト", "n": "ナニヌネノ", "h": "ハヒフヘホ", "m": "マミムメモ",
                    "r": "ラリルレロ", "g": "ガギグゲゴ", "z": "ザジズゼゾ", "d": "ダヂヅデド", "b": "バビブベボ", "p": "パピプペポ",
                    "x": "ァィゥェォ", "l": "ァィゥェォ"]
        for (consonant, kana) in rows { for (vowel, kana) in zip("aiueo", kana) { result[consonant + String(vowel)] = String(kana) } }
        result.merge(["ya": "ヤ", "yu": "ユ", "yo": "ヨ", "wa": "ワ", "wo": "ヲ"]) { $1 }
        for (vowel, small) in zip("auo", "ャュョ") {
            for (consonant, kana) in ["ky": "キ", "sy": "シ", "sh": "シ", "ty": "チ", "ch": "チ", "cy": "チ", "ny": "ニ", "hy": "ヒ", "my": "ミ", "ry": "リ",
                                      "gy": "ギ", "zy": "ジ", "jy": "ジ", "j": "ジ", "dy": "ヂ", "by": "ビ", "py": "ピ"] {
                result[consonant + String(vowel)] = kana + String(small)
            }
            for prefix in ["xy", "ly"] { result[prefix + String(vowel)] = String(small) }
        }
        for (consonant, kana) in ["sy": "シ", "ty": "チ", "cy": "チ", "zy": "ジ", "jy": "ジ"] { result[consonant + "e"] = kana + "ェ" }
        for (vowel, small) in zip("aieo", "ァィェォ") {
            result["f" + String(vowel)] = "フ" + String(small)
            result["v" + String(vowel)] = "ヴ" + String(small)
        }
        return result
    }()

    private static let beginnings = Set(syllables.keys.flatMap { key in (1..<key.count).map { String(key.prefix($0)) } }).union(["tc"])
}
