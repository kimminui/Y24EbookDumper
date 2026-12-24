import AppKit
import SwiftUI
import UniformTypeIdentifiers
import Y24Kit

@MainActor final class Delegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation {
    private let defaults = UserDefaults.standard
    private lazy var project = URL(filePath: defaults.string(forKey: "project")
        ?? Bundle.main.object(forInfoDictionaryKey: "Y24Project") as? String ?? FileManager.default.currentDirectoryPath)
    // An app starts in "/", so every folder handed to the core is absolute.
    private lazy var model = AppModel(
        output: defaults.string(forKey: "output").map { URL(filePath: $0) } ?? project.appending(path: "decrypted"),
        captures: defaults.string(forKey: "captures").map { URL(filePath: $0) } ?? project.appending(path: "captures"),
        pdf: defaults.object(forKey: "pdf") as? Bool ?? true, epub: defaults.object(forKey: "epub") as? Bool ?? true)
    private lazy var shelf = Shelf(model: model, sort: defaults.string(forKey: "sort").flatMap(Shelf.Sort.init) ?? .date, isReversed: defaults.bool(forKey: "sortReversed"))
    private lazy var notifier = Notifier(act: { [weak self] in self?.act($0) }, report: { [weak self] on in
        guard let model = self?.model, model.noticesOff == on else { return }
        model.noticesOff = !on
        on ? model.note("알림 켜짐") : model.note("맥 설정에서 알림이 꺼져 있습니다", level: "WARNING")
        if !on { self?.watchNotices() }
    })
    private var core: CoreProcess?
    private var item: NSStatusItem!
    private let popover = NSPopover()
    private var window: NSWindow?
    private var quitting = false
    private var tools: [ObjectIdentifier: CoreProcess] = [:]
    private var noticeWatch: Task<Void, Never>?
    private var sharing: NSSharingServicePicker?

    func applicationDidFinishLaunching(_ n: Notification) {
        model.send = { [weak self] in self?.send($0) }
        model.notify = { [weak self] in self?.notifier.post($0) }
        model.remember = { [defaults] in defaults.set($0, forKey: "pdf"); defaults.set($1, forKey: "epub") }

        model.rememberFolders = { [defaults] in defaults.set($0.path, forKey: "output"); defaults.set($1.path, forKey: "captures") }
        shelf.rememberSort = { [defaults] in defaults.set($0.rawValue, forKey: "sort"); defaults.set($1, forKey: "sortReversed") }
        model.runTool = { [weak self] in self?.runTool($0, $1) }

        if let path = defaults.string(forKey: "logfile") {
            FileManager.default.createFile(atPath: path, contents: nil)
            let file = FileHandle(forWritingAtPath: path)
            notifier.delivered = { [weak self] in self?.model.written("(알림 표시 확인: \($0))") }
            model.written = { try? file?.write(contentsOf: Data(($0 + "\n").utf8)) }
        }
        // macOS adds new items at the far left, where a full menu bar hides them behind "«".
        // Start near the clock instead; after that the user's own ⌘-drag position is kept.
        let place = "NSStatusItem Preferred Position seoga"
        if defaults.object(forKey: place) == nil { defaults.set(400, forKey: place) }
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.autosaveName = "seoga"
        item.button?.target = self; item.button?.action = #selector(toggle)
        item.button?.imagePosition = .imageLeading
        item.button?.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        popover.behavior = .transient
        let panel = NSHostingController(rootView: PanelView(model: model,
            open: { [weak self] in self?.popover.performClose(nil); self?.showWindow() }, show: { [weak self] id in self?.popover.performClose(nil); self?.shelf.reveal(id); self?.showWindow() }, quit: { NSApp.terminate(nil) }))
        panel.sizingOptions = .preferredContentSize   // otherwise it is placed for a larger first size and hangs too low
        popover.contentViewController = panel
        watch()
        showWindow()
        notifier.ask()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(launched), name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            nonisolated(unsafe) let e = e
            return MainActor.assumeIsolated { self?.handles(e) ?? false } ? nil : e
        }
        try? FileManager.default.removeItem(at: shareFolder)       // our own copies from the last run
        if defaults.bool(forKey: "autoconnect") { model.connect() }
    }

    /// Arrow keys, space and esc work the shelf unless the user is typing or a sheet or popover is in front.
    private func handles(_ e: NSEvent) -> Bool {
        guard let window, e.window === window, window.isKeyWindow, window.attachedSheet == nil, !(window.firstResponder is NSText),
              e.modifierFlags.intersection([.command, .option, .control]).isEmpty else { return false }
        return shelf.key(e.keyCode)
    }

    /// While the app says notices are off, look again every moment, so the line goes away as soon as they are allowed.
    private func watchNotices() {
        guard noticeWatch == nil else { return }
        noticeWatch = Task { [weak self] in
            while let self, model.noticesOff {
                try? await Task.sleep(for: .seconds(2))
                if window?.isVisible == true || popover.isShown { await notifier.check() }
            }
            self?.noticeWatch = nil
        }
    }
    func applicationDidBecomeActive(_ n: Notification) { Task { await notifier.check() }; model.reload() }

    /// Redraw the menu bar item whenever something it shows changes.
    private func watch() {
        withObservationTracking {
            let image = NSImage(systemSymbolName: model.isListening ? "book.fill" : "book", accessibilityDescription: "서가")
            image?.isTemplate = true
            item.button?.image = image
            item.button?.title = model.barText.isEmpty ? "" : " " + model.barText
            item.button?.setAccessibilityLabel("서가, \(model.linkText) \(model.barText)")
        } onChange: { DispatchQueue.main.async { MainActor.assumeIsolated { [weak self] in self?.watch() } } }
    }

    /// The viewer came back after a lost or failed connection: connect again, allowing it time to load.
    @objc private func launched(_ n: Notification) {
        guard (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier == "com.yes24.macEBook" else { return }
        Task { @MainActor in
            for _ in 1...4 {
                try? await Task.sleep(for: .seconds(2))
                guard model.wantsLink, model.link != .on else { return }
                if model.isFailed { model.note("뷰어가 다시 켜져 연결합니다"); model.connect() }
            }
        }
    }

    @objc private func toggle() {
        guard let b = item.button else { return }
        if popover.isShown { popover.performClose(nil); return }
        popover.contentViewController?.view.layoutSubtreeIfNeeded()
        Task { await notifier.check() }     // the setting may have changed meanwhile
        popover.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    private func showWindow() {
        model.reload()
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1160, height: 760),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            w.titlebarAppearsTransparent = true; w.titleVisibility = .hidden; w.isMovableByWindowBackground = true
            w.title = "서가"; w.isReleasedWhenClosed = false; w.delegate = self
            w.contentViewController = NSHostingController(rootView: MainView(model: model, shelf: shelf, act: Actions(
                open: { NSWorkspace.shared.open($0) }, reveal: { NSWorkspace.shared.activateFileViewerSelecting([$0]) },
                openEpub: { [weak self] in self?.openEpub() }, openCapture: { [weak self] in self?.openCapture() },
                changeOutput: { [weak self] in self?.choose("책을 저장할 폴더를 고르세요", from: self?.model.output) { self?.model.setFolders(output: $0) } },
                changeCaptures: { [weak self] in self?.choose("수집한 데이터를 둘 폴더를 고르세요", from: self?.model.captures) { self?.model.setFolders(captures: $0) } },
                share: { [weak self] in self?.share($0) }, drop: { [weak self] in self?.application(NSApp, open: $0) },
                remove: { [weak self] in self?.remove($0) })))
            w.contentMinSize = NSSize(width: 820, height: 560)
            w.setContentSize(NSSize(width: 1160, height: 760)); w.center(); w.setFrameAutosaveName("shelf")
            window = w
        }
        NSApp.setActivationPolicy(.regular)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
    /// The system's own share menu, at the pointer.
    private func share(_ books: [Book]) {
        guard let view = window?.contentView, let window else { return }
        let files: [URL]
        do { files = try shareFiles(books) } catch { model.problem = "공유할 파일을 준비하지 못했습니다: \(error.localizedDescription)"; return }
        guard !files.isEmpty else { return }
        let picker = NSSharingServicePicker(items: files), at = view.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        sharing = picker
        let corner = NSPoint(x: view.bounds.maxX - 60, y: view.isFlipped ? 40 : view.bounds.maxY - 40)          // pressed without the pointer
        picker.show(relativeTo: NSRect(origin: view.bounds.contains(at) ? at : corner, size: NSSize(width: 1, height: 1)), of: view, preferredEdge: view.isFlipped ? .maxY : .minY)
    }
    // With the window closed the app lives only in the menu bar and keeps listening.
    func windowWillClose(_ n: Notification) { NSApp.setActivationPolicy(.accessory) }
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ s: NSApplication, hasVisibleWindows v: Bool) -> Bool { showWindow(); return true }

    private func act(_ a: NoticeAction) {
        switch a {
        case .show(let p): if let p { model.reload(); shelf.reveal(p) }; showWindow()
        case .open(let p): NSWorkspace.shared.open(URL(filePath: p))
        case .reveal(let p): NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: p)])
        }
    }

    // MARK: deleting

    private func remove(_ books: [Book]) {
        let gone = model.remove(books)
        guard !gone.isEmpty else { return }
        shelf.removed(gone.books)
        window?.undoManager?.registerUndo(withTarget: self) { d in
            d.model.restore(gone); d.shelf.restored(gone.books)
            d.window?.undoManager?.registerUndo(withTarget: d) { d in d.remove(d.shelf.books(gone.books)) }        // redo
        }
    }
    private var isTyping: Bool { window?.firstResponder is NSText }
    /// While the user types in a search field, ⌘⌫ belongs to the text.
    @objc func removeBooks(_ sender: NSMenuItem) {
        if isTyping { if sender.keyEquivalent == "\u{8}" { NSApp.sendAction(#selector(NSResponder.deleteToBeginningOfLine(_:)), to: nil, from: sender) } }
        else { remove(shelf.removable) }
    }
    func validateMenuItem(_ i: NSMenuItem) -> Bool {
        guard i.action == #selector(removeBooks) else { return true }
        guard let window, window.isKeyWindow, window.attachedSheet == nil else { return false }
        return isTyping || !shelf.isLarge && !shelf.removable.isEmpty
    }

    // MARK: files

    /// Files dropped on the window or the Dock icon, or opened with this app from Finder.
    func application(_ s: NSApplication, open urls: [URL]) {
        for u in urls {
            if isFolder(u) { model.open(capture: u) { [weak self] in self?.shelf.reveal($0) } }
            else if u.pathExtension.lowercased() == "epub" { shelf.reveal(model.open(epub: u)) }
        }
        showWindow()
    }

    @objc func openEpub() {
        showWindow()
        let p = NSOpenPanel(); p.allowedContentTypes = [.epub]; p.prompt = "열기"
        p.begin { [weak self] r in if r == .OK, let u = p.url, let self { shelf.reveal(model.open(epub: u)) } }
    }
    @objc func openCapture() {
        showWindow()
        choose("수집 폴더에서 책 하나의 폴더를 고르세요", from: model.captures) { [weak self] u in self?.model.open(capture: u) { self?.shelf.reveal($0) } }
    }
    private func choose(_ message: String, from: URL?, _ done: @escaping @MainActor (URL) -> Void) {
        let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
        p.message = message; p.prompt = "선택"; p.directoryURL = from
        p.begin { r in if r == .OK, let u = p.url { done(u) } }
    }

    // MARK: core

    /// One command in its own core process, which is closed as soon as the answer is there.
    private func runTool(_ command: [String: any Sendable], _ answer: @escaping @MainActor @Sendable (CoreEvent) -> Void) {
        let c = CoreProcess(), id = ObjectIdentifier(c)
        do {
            try c.launch(.init(project: project), onEvent: { [weak self] e in
                guard let self, tools[id] != nil else { return }
                switch e {
                case .structure, .export, .merged, .log(_, "ERROR", _, _): tools[id] = nil; c.close(); answer(e)
                default: break
                }
            }, onExit: { [weak self] _, _ in if self?.tools.removeValue(forKey: id) != nil { answer(.bye(clean: false)) } })
            tools[id] = c
            try c.send(command)
        } catch { tools[id] = nil; c.close(); answer(.unreadable(error.localizedDescription)) }
    }

    private func send(_ command: [String: any Sendable]) {
        do {
            if core?.isRunning != true {
                let c = CoreProcess()
                try c.launch(.init(project: project, bridge: defaults.string(forKey: "bridge").map { URL(filePath: $0) }), onEvent: { [weak self] in self?.model.apply($0) },
                             onExit: { [weak self, weak c] status, errors in
                    guard let self, let c, self.core === c else { return }
                    self.core = nil
                    if self.quitting { NSApp.reply(toApplicationShouldTerminate: true) } else { self.model.coreDied("(\(status)) \(errors)") }
                })
                core = c
            }
            try core?.send(command)
        } catch { model.coreDied(error.localizedDescription) }
    }

    func applicationShouldTerminate(_ s: NSApplication) -> NSApplication.TerminateReply {
        guard let core, core.isRunning, !quitting else { return .terminateNow }
        quitting = true
        core.close()       // detach from the viewer and finish the file first
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { NSApp.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
}

signal(SIGPIPE, SIG_IGN)   // a dead core must be an error, not the end of the app
let app = NSApplication.shared
let delegate = Delegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
let menu = NSMenu(), appItem = NSMenuItem(), appMenu = NSMenu()
appMenu.addItem(withTitle: "서가 종료", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
appItem.submenu = appMenu; menu.addItem(appItem)
@MainActor func addMenu(_ title: String, _ items: [(String, Selector, String)]) {
    let m = NSMenu(title: title), i = NSMenuItem()
    for (name, action, key) in items { m.addItem(withTitle: name, action: action, keyEquivalent: key) }
    i.submenu = m; menu.addItem(i)
}
addMenu("파일", [("EPUB 파일 열기…", #selector(Delegate.openEpub), "o"), ("수집 폴더 열기…", #selector(Delegate.openCapture), "O"),
               ("휴지통으로 이동", #selector(Delegate.removeBooks), "\u{8}"), ("휴지통으로 이동", #selector(Delegate.removeBooks), "d"),
               ("창 닫기", #selector(NSWindow.performClose(_:)), "w")])
// ⌘D does the same as Finder's ⌘⌫, without a second line in the menu.
if let second = menu.items.last?.submenu?.items.first(where: { $0.keyEquivalent == "d" }) { second.isHidden = true; second.allowsKeyEquivalentWhenHidden = true }
addMenu("편집", [("실행 취소", Selector(("undo:")), "z"), ("다시 실행", Selector(("redo:")), "Z"), ("오려두기", #selector(NSText.cut(_:)), "x"), ("복사하기", #selector(NSText.copy(_:)), "c"),
               ("붙여넣기", #selector(NSText.paste(_:)), "v"), ("모두 선택", #selector(NSText.selectAll(_:)), "a")])
addMenu("윈도우", [("최소화", #selector(NSWindow.performMiniaturize(_:)), "m"), ("확대/축소", #selector(NSWindow.performZoom(_:)), ""),
                ("전체 화면", #selector(NSWindow.toggleFullScreen(_:)), "f")])
menu.items.last?.submenu?.items.last?.keyEquivalentModifierMask = [.command, .control]
app.mainMenu = menu
app.run()
