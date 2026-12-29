import AppKit

/// The optional list of names: downloads it, or removes it.
@MainActor
final class WordFilesView: NSStackView {
    var onChange: (() -> Void)?

    private let button = NSButton(title: "", target: nil, action: nil)
    private let spinner = NSProgressIndicator()
    private let message = NSTextField(wrappingLabelWithString: "")
    private var isInstalled: Bool { FileManager.default.fileExists(atPath: WordFiles.location.path) }

    init() {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 8
        button.bezelStyle = .push
        button.target = self
        button.action = #selector(change)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.setAccessibilityLabel("辞書を作成中")
        message.textColor = .secondaryLabelColor
        message.isSelectable = true
        addArrangedSubview(NSTextField(labelWithString: "固有名詞の辞書（オプション）"))
        addArrangedSubview(message)
        addArrangedSubview(NSStackView(views: [button, spinner]))
        message.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        update()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Reports a list that cannot be used.
    func check() {
        guard isInstalled else { return }
        do { _ = try NameList(WordFiles.location) } catch { show("辞書を読み込めませんでした: \(error.localizedDescription)") }
    }

    private func update() {
        button.title = isInstalled ? "辞書を消す" : "辞書を取得"
        message.stringValue = isInstalled
            ? "使用中です。人名・地名・会社名・作品名なども、文に合うときにおすすめします。Appleの候補にない語をTabで選ぶと、変換中の文も確定します。"
            : "人名・地名・会社名・作品名など約200万語も、文に合うときにおすすめします。GitHubから約26MBを取得し、約26MBを使います。"
    }

    @objc private func change() {
        if isInstalled {
            do {
                try WordFiles.remove()
                onChange?()
                update()
            } catch {
                show("辞書を消せませんでした: \(error.localizedDescription)")
            }
            return
        }
        button.isEnabled = false
        spinner.startAnimation(nil)
        show("辞書を取得しています…")
        Task {
            do {
                try await WordFiles.make()
                update()
                onChange?()
            } catch {
                show("辞書を取得できませんでした: \(error.localizedDescription)")
            }
            spinner.stopAnimation(nil)
            button.isEnabled = true
        }
    }

    private func show(_ text: String) {
        message.stringValue = text
        NSAccessibility.post(element: NSApp!, notification: .announcementRequested, userInfo: [
            .announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue
        ])
    }
}
