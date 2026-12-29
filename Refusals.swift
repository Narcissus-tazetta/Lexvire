import AppKit

/// Suggestions the user keeps leaving alone. After three times in a row one is no longer made, until the user asks for it again here.
@MainActor
final class Refusals: NSStackView {
    struct Pair: Codable, Hashable, Sendable {
        let word, replacement: String
    }

    private static let defaultsKey = "refusedSuggestions"
    private static let limit = 3

    var onChange: ((Set<Pair>) -> Void)?
    var blocked: Set<Pair> { Set(counts.filter { $0.value >= Self.limit }.keys) }

    private var counts: [Pair: Int]
    private let message = NSTextField(wrappingLabelWithString: "")
    private let button = NSButton(title: "また出す", target: nil, action: nil)

    init() {
        let saved = UserDefaults.standard.array(forKey: Self.defaultsKey) as? [[String]] ?? []
        counts = Dictionary(saved.filter { $0.count == 3 }.map { (Pair(word: $0[0], replacement: $0[1]), Int($0[2]) ?? 0) }) { $1 }
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 8
        message.textColor = .secondaryLabelColor
        message.isSelectable = true
        button.bezelStyle = .push
        button.target = self
        button.action = #selector(clear)
        addArrangedSubview(message)
        addArrangedSubview(button)
        message.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        update()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func refused(_ pair: Pair) {
        counts[pair, default: 0] += 1
        save()
    }

    /// Undoing an automatic change says more than leaving a suggestion alone, so once is enough.
    func reverted(_ pair: Pair) {
        counts[pair] = Self.limit
        save()
    }

    func accepted(_ pair: Pair) {
        guard counts.removeValue(forKey: pair) != nil else { return }
        save()
    }

    @objc private func clear() {
        counts = [:]
        save()
    }

    private func save() {
        UserDefaults.standard.set(counts.map { [$0.key.word, $0.key.replacement, String($0.value)] }, forKey: Self.defaultsKey)
        update()
        onChange?(blocked)
    }

    private func update() {
        let pairs = blocked.map { "\($0.word)→\($0.replacement)" }.sorted()
        isHidden = pairs.isEmpty
        let shown = pairs.prefix(5).joined(separator: "、") + (pairs.count > 5 ? " ほか" : "")
        message.stringValue = "\(Self.limit)回続けて使わなかったか、元に戻したおすすめを止めています（\(pairs.count)件）: \(shown)"
    }
}
