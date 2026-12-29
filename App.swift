import AppKit
import ServiceManagement
import Sparkle

@main
enum Main {
    static func main() {
        let arguments = CommandLine.arguments
        if arguments.dropFirst().first == WordFiles.workerFlag {
            Task.detached { await WordFiles.runWorker() }
            dispatchMain()
        }
        if arguments.dropFirst().first == Engine.workerFlag { Engine.runWorker() }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

extension ZenzRanker.Failure: LocalizedError {
    var errorDescription: String? { description }
}

/// Runs without a Dock or menu bar icon. Opening the app again brings back the settings window.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as! String
    private var updater: SPUStandardUpdaterController?
    /// Made when first shown: at login that is usually never, and a window more than doubles the memory of an idle app.
    private lazy var window = makeWindow()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let action = NSButton(title: "", target: nil, action: nil)
    private let progress = NSProgressIndicator()
    private let exclusions = Exclusions()
    private let wordFiles = WordFilesView()
    private let refusals = Refusals()
    private let loginItem = NSButton(checkboxWithTitle: "ログイン時に自動で起動", target: nil, action: nil)
    private let automatic = NSButton(checkboxWithTitle: "変換を確定したとき、自動でおすすめに直す", target: nil, action: nil)
    private static let automaticKey = "correctsAutomatically"
    private let engine = Engine()
    private var isReady = false
    private var assistant: Assistant?
    private var permissionCheck: Timer?
    private var openedAtLogin = false

    func applicationDidFinishLaunching(_: Notification) {
        UserDefaults.standard.register(defaults: [Self.automaticKey: true])
        // The package script writes both keys only when a feed has been set up.
        let info = Bundle.main.infoDictionary!
        if info["SUFeedURL"] != nil, info["SUPublicEDKey"] != nil {
            updater = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
        }
        NSApp.mainMenu = makeMenu()
        exclusions.onChange = { [weak self] in self?.assistant?.excluded = $0 }
        wordFiles.onChange = { [engine] in engine.reset() }
        // At login the window opens only if something needs attention.
        let event = NSAppleEventManager.shared().currentAppleEvent
        openedAtLogin = event?.eventID == AEEventID(kAEOpenApplication)
            && event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
        if !openedAtLogin { showWindow() }
        if FileManager.default.fileExists(atPath: ModelFile.location.path) { load() } else { askForModel() }
    }

    /// The setting can also be changed in System Settings.
    func applicationDidBecomeActive(_: Notification) { updateLoginItem() }

    private func updateLoginItem() { loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off }

    @objc private func changeLoginItem() {
        do {
            if loginItem.state == .on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            let alert = NSAlert(error: error)
            alert.messageText = "自動起動の設定を変更できませんでした"
            alert.informativeText = error.localizedDescription
            alert.beginSheetModal(for: window)
        }
        updateLoginItem()
        if SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
    }

    @objc private func changeAutomatic() {
        UserDefaults.standard.set(automatic.state == .on, forKey: Self.automaticKey)
        assistant?.correctsAutomatically = automatic.state == .on
    }

    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows _: Bool) -> Bool {
        showWindow()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool { false }

    func applicationWillTerminate(_: Notification) {
        assistant?.stop()
    }

    private func showWindow() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    // MARK: - Setup

    private func askForModel() {
        show("変換モデル（約74MB）が必要です。Hugging Faceから取得します。", button: "モデルを取得", #selector(downloadModel))
    }

    @objc private func downloadModel() {
        show("モデルを取得しています…")
        progress.isHidden = false
        Task {
            do {
                try await ModelFile.download { [progress] in progress.observedProgress = $0 }
                progress.isHidden = true
                load()
            } catch {
                progress.isHidden = true
                show("モデルを取得できませんでした: \(error.localizedDescription)", button: "もう一度取得", #selector(downloadModel))
            }
        }
    }

    private func load() {
        show("モデルを読み込んでいます…")
        Task {
            do {
                engine.reset()
                try await Task.detached(priority: .userInitiated) { [engine] in
                    // The first inference ever compiles the GPU pipelines; do it before typing starts. An ordinary sentence would stop halfway.
                    _ = try engine.proposal(for: "太陽のように光る高生だ", range: NSRange(location: 0, length: 11), clause: nil, typed: nil)
                }.value
                isReady = true
                wordFiles.check()
                start()
            } catch {
                show("モデルを読み込めませんでした: \(error.localizedDescription)", button: "モデルを取得し直す", #selector(downloadModel))
            }
        }
    }

    @objc private func start() {
        guard isReady else { return }
        guard AXIsProcessTrusted() else {
            show("ほかのアプリの変換候補を読むために、アクセシビリティの許可が必要です。", button: "許可の画面を開く", #selector(requestPermission))
            if permissionCheck == nil {
                // The system sends no notification when the permission is granted.
                permissionCheck = .scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { if AXIsProcessTrusted() { self?.start() } }
                }
            }
            return
        }
        permissionCheck?.invalidate()
        permissionCheck = nil
        self.assistant?.stop()
        engine.blocked = refusals.blocked
        refusals.onChange = { [engine] in engine.blocked = $0 }
        let assistant = Assistant(engine: engine, excluded: Set(exclusions.identifiers),
                                  correctsAutomatically: UserDefaults.standard.bool(forKey: Self.automaticKey))
        assistant.onFailure = { [weak self] error in
            self?.assistant = nil
            self?.show("提案を停止しました: \(error.localizedDescription)", button: "再開", #selector(AppDelegate.start))
            self?.showWindow()
        }
        assistant.onPermissionLost = { [weak self] in
            self?.assistant?.stop()
            self?.assistant = nil
            self?.start()
            self?.showWindow()
        }
        assistant.onAccept = { [refusals] in refusals.accepted($0) }
        assistant.onRevert = { [refusals] in refusals.reverted($0) }
        assistant.onRefuse = { [refusals] in refusals.refused($0) }
        self.assistant = assistant
        show("動作中です。日本語の変換候補におすすめがあると、枠が付きます。Tabで選べます。このウインドウは閉じてもかまいません。")
    }

    @objc private func requestPermission() {
        AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        // An entry left by a copy with another signature looks switched on, but does not apply to this one.
        show("アクセシビリティの一覧で\(name)をオンにしてください。オンなのにこの表示が消えないときは、一覧の\(name)を「−」で消してから、もう一度下のボタンを押してください。",
             button: "許可の画面を開く", #selector(requestPermission))
    }

    private func show(_ message: String, button: String? = nil, _ selector: Selector? = nil) {
        status.stringValue = message
        action.title = button ?? ""
        action.action = selector
        action.isHidden = button == nil
        if button != nil, openedAtLogin {
            openedAtLogin = false
            showWindow()
        }
        NSAccessibility.post(element: NSApp!, notification: .announcementRequested, userInfo: [
            .announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue
        ])
    }

    // MARK: - Interface

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 600),
                          styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = name
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 440, height: 580)

        action.bezelStyle = .push
        action.target = self
        progress.isIndeterminate = false
        progress.isHidden = true
        progress.setAccessibilityLabel("モデルの取得")
        status.isSelectable = true

        automatic.target = self
        automatic.action = #selector(changeAutomatic)
        automatic.state = UserDefaults.standard.bool(forKey: Self.automaticKey) ? .on : .off
        automatic.toolTip = "長い文を打つ間に先に確定した部分も直します。候補を開いて自分で選んだ部分は変えません"

        loginItem.target = self
        loginItem.action = #selector(changeLoginItem)
        updateLoginItem()

        let update = NSButton(title: updater == nil ? "アップデートの配布元が未設定" : "アップデートを確認…",
                              target: updater, action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)))
        update.isEnabled = updater != nil
        let quit = NSButton(title: "終了", target: NSApp, action: #selector(NSApplication.terminate(_:)))
        quit.toolTip = "おすすめの表示を止めて、アプリを終了します"
        let footer = NSStackView(views: [update, NSView(), quit])

        let content = NSStackView(views: [status, progress, action, automatic, exclusions.view, wordFiles, refusals, loginItem, footer])
        if let updater {
            let checksUpdates = NSButton(checkboxWithTitle: "自動でアップデートを確認", target: nil, action: nil)
            checksUpdates.bind(.value, to: updater.updater, withKeyPath: "automaticallyChecksForUpdates")
            content.insertArrangedSubview(checksUpdates, at: 8)
        }
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 14
        content.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        for view in [status, progress, exclusions.view, wordFiles, refusals, footer] {
            view.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -40).isActive = true
        }
        window.contentView = content
        window.center()
        window.setFrameAutosaveName("Settings")
        return window
    }

    /// Never visible, but its key equivalents work while the settings window is in front.
    private func makeMenu() -> NSMenu {
        let app = NSMenu()
        app.addItem(withTitle: "閉じる", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        app.addItem(withTitle: "コピー", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        app.addItem(withTitle: "\(name)を終了", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let main = NSMenu()
        main.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = app
        return main
    }
}
