import AppKit
import UniformTypeIdentifiers

/// The list of apps in which nothing is read.
@MainActor
final class Exclusions: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private static let defaultsKey = "excludedApplications"
    private static let terminals = ["com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "com.github.wez.wezterm",
                                    "org.alacritty", "net.kovidgoyal.kitty", "dev.warp.Warp-Stable"]

    var onChange: ((Set<String>) -> Void)?
    let view = NSStackView()
    private let table = NSTableView()
    private let buttons = NSSegmentedControl()
    private(set) var identifiers: [String] {
        didSet {
            UserDefaults.standard.set(identifiers, forKey: Self.defaultsKey)
            onChange?(Set(identifiers))
        }
    }

    /// Excluded apps that are not installed stay excluded, but listing them would only be noise.
    private var installed: [(identifier: String, url: URL)] = []

    override init() {
        identifiers = UserDefaults.standard.stringArray(forKey: Self.defaultsKey) ?? Self.terminals
        super.init()
        let column = NSTableColumn(identifier: .init("app"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = 24
        table.allowsMultipleSelection = true
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityLabel("使わないアプリ")
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder

        buttons.segmentCount = 2
        buttons.trackingMode = .momentary
        for (index, item) in [("plus", "アプリを追加"), ("minus", "選んだアプリを一覧から外す")].enumerated() {
            buttons.setImage(NSImage(systemSymbolName: item.0, accessibilityDescription: item.1), forSegment: index)
            buttons.setToolTip(item.1, forSegment: index)
        }
        buttons.target = self
        buttons.action = #selector(edit)
        buttons.setAccessibilityLabel("使わないアプリの追加と削除")

        view.orientation = .vertical
        view.alignment = .leading
        view.spacing = 8
        view.addArrangedSubview(NSTextField(labelWithString: "使わないアプリ"))
        view.addArrangedSubview(scroll)
        view.addArrangedSubview(buttons)
        scroll.widthAnchor.constraint(equalTo: view.widthAnchor).isActive = true
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 130).isActive = true
        reload()
    }

    private func reload() {
        installed = identifiers.compactMap { identifier in
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier).map { (identifier, $0) }
        }
        table.reloadData()
        updateButtons()
    }

    private func updateButtons() { buttons.setEnabled(!table.selectedRowIndexes.isEmpty, forSegment: 1) }

    @objc private func edit() {
        if buttons.selectedSegment == 1 {
            let removed = table.selectedRowIndexes.map { installed[$0].identifier }
            identifiers.removeAll(where: removed.contains)
            reload()
            return
        }
        let open = NSOpenPanel()
        open.directoryURL = URL(filePath: "/Applications")
        open.allowedContentTypes = [.application]
        open.allowsMultipleSelection = true
        open.prompt = "追加"
        open.beginSheetModal(for: view.window!) { [weak self] response in
            guard let self, response == .OK else { return }
            let added = open.urls.compactMap { Bundle(url: $0)?.bundleIdentifier }.filter { !self.identifiers.contains($0) }
            guard !added.isEmpty else { return }
            identifiers += added
            reload()
        }
    }

    func numberOfRows(in _: NSTableView) -> Int { installed.count }

    func tableViewSelectionDidChange(_: Notification) { updateButtons() }

    func tableView(_ table: NSTableView, viewFor _: NSTableColumn?, row: Int) -> NSView? {
        let path = installed[row].url.path
        let icon = NSImageView(image: NSWorkspace.shared.icon(forFile: path))
        icon.widthAnchor.constraint(equalToConstant: 18).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 18).isActive = true
        icon.setAccessibilityElement(false)
        let label = NSTextField(labelWithString: (FileManager.default.displayName(atPath: path) as NSString).deletingPathExtension)
        label.lineBreakMode = .byTruncatingTail
        let cell = NSStackView(views: [icon, label])
        cell.spacing = 6
        return cell
    }
}
