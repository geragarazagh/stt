// The app's side of history and of the main window: the menu bar it has while the window is open, the keep setting,
// the recording shown under the list, transcribing again. The window itself: main-window.swift; the store:
// shared/history.swift.
import AppKit
import AVFoundation

extension App {
    func setUpShelf() {
        let shelf = Shelf.shared
        shelf.record = { [weak self] in Shelf.shared.byButton = true; self?.pressed() }
        shelf.cancel = { [weak self] in self?.cancel() }
        shelf.settings = { [weak self] in self?.window?.show() }
        shelf.again = { [weak self] r, m in self?.again(r, with: m) }
        shelf.hotKey = { [weak self] in self?.window?.keyButton.title ?? "" }
        buildMenu()
        // Settings closed after the main window: the Dock icon goes with the last of the two.
        window?.closed = { [weak self] in
            DispatchQueue.main.async { if self?.main?.window.isVisible != true, self?.main?.window.isMiniaturized != true, self?.window?.panel.isVisible != true { NSApp.setActivationPolicy(.accessory) } }
        }
    }

    @objc func showMain() {
        if main == nil {
            let m = MainWindow()
            // Closed: back to the background, as STT was before, unless the Settings window is still open.
            m.closed = { [weak self] in
                DispatchQueue.main.async { if self?.window?.panel.isVisible != true { NSApp.setActivationPolicy(.accessory) } }
            }
            m.drop.accepts = { [weak self] in self?.current != nil }
            m.drop.dropped = { [weak self] in self?.transcribeFiles($0) }
            main = m
        }
        main?.show()
    }

    @objc func showSettings() { window?.show() }

    // The wave and the clock under the list follow the microphone, 20 times a second, as the iPhone's card.
    func showRecording() {
        let s = Shelf.shared
        s.started = Date(); s.stopped = nil; Meter.shared.wave = []; s.phase = .recording
        levelTimer?.invalidate()
        let t = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.recording else { return }
                Meter.shared.wave.append(self.recorder.level())
            }
        }
        RunLoop.main.add(t, forMode: .common)   // an open menu or a dragged edge stopped the wave
        levelTimer = t
    }

    // MARK: keep

    // One scale, short to long (KeepMenu): off, the periods, the open end, separated as macOS groups a pop-up's kinds.
    // A «Last N» set before 0.3 stays listed with its number.
    func rebuildKeep() {
        let now = History.shared.keep
        keepPicker.removeAllItems()
        func add(_ k: Keep, _ title: String) {
            keepPicker.addItem(withTitle: title)
            keepPicker.lastItem?.representedObject = k.string
            if k == now { keepPicker.select(keepPicker.lastItem) }
        }
        for (i, (k, title)) in KeepMenu.scale.enumerated() {
            if i == 1 || i == KeepMenu.scale.count - 1 { keepPicker.menu?.addItem(.separator()) }
            add(k, L(title))
        }
        if case .last(let n) = now { keepPicker.menu?.addItem(.separator()); add(now, String(format: L("Last %d"), n)) }
    }

    // A choice that would throw recordings away asks once, with the number.
    @objc func pickedKeep() {
        guard let raw = keepPicker.selectedItem?.representedObject as? String else { return }
        setKeep(Keep(raw))
    }

    private func setKeep(_ new: Keep) {
        let gone = History.shared.wouldErase(new)
        if gone > 0 {
            let a = NSAlert()
            a.messageText = gone == 1 ? L("Delete 1 recording?") : String(format: L("Delete %d recordings?"), gone)
            a.informativeText = L("These recordings will be deleted. This action cannot be undone.")
            a.addButton(withTitle: L("Delete")).hasDestructiveAction = true
            a.addButton(withTitle: L("Cancel"))
            if a.runModal() != .alertFirstButtonReturn { rebuildKeep(); return }
        }
        Store.shared.set(new.string, Keep.key)
        History.shared.purge(now: gone > 0)   // said yes to
        Shelf.shared.reload()
        rebuildKeep()
    }

    // MARK: transcribe again

    // With any downloaded model: it is loaded for this one job and the chosen one comes back after; the text is replaced
    // and the record says which model made it.
    func again(_ r: Recording, with m: ASRModel) {
        guard let u = r.audioURL, !recording, !stopping, let back = current else { return }
        let id = r.objectID, was = r.text
        Shelf.shared.busy.insert(id)
        let engine = self.engine
        // The chosen language only where this model knows it.
        let forced = UserDefaults.standard.string(forKey: "language").flatMap { m.languages.contains($0) ? $0 : nil }
        // By the model in use, a dictation goes in between two of its pieces, as with a file (engine.swift, aheadOfFiles); by another
        // one it cannot, and the reading is as long as the recording.
        let same = m.id == back.id
        engine.queue.async {
            let before = engine.forced
            if !same { engine.forced = forced }
            defer { if !same { engine.forced = before } }
            let result = Result { () -> String in
                let pcm = try readMedia(u)
                // Before the load, not after: a load that throws has already let the model in use go (Engine.load), so
                // the one in use comes back whether the other one loaded or not.
                defer { if !same { try? engine.load(path: back.path.path) } }
                if engine.path != m.path.path || !engine.loaded { try engine.load(path: m.path.path) }   // not the one in use either, when it had failed
                return try engine.transcribe(pcm) { _ in
                    if same { engine.letOthersThrough() }
                    return engine.path == m.path.path   // another one was chosen meanwhile: half a text by each is neither's
                }
            }
            DispatchQueue.main.async {
                Shelf.shared.busy.remove(id)
                switch result {
                // Corrected by hand while it was being read again: the person's words stay.
                case .success(let text) where !text.isEmpty && r.text == was:
                    Shelf.shared.reread(r, text, m.id)
                    if r.text == text { self.found(r) }
                case .success(let text) where !text.isEmpty: break
                case .success: report(L("Transcription failed"), L("No speech found"))
                case .failure(Failure.stopped): report(L("Transcription failed"), L("Another model was chosen meanwhile. The text is as it was."))
                case .failure(let e): report(L("Transcription failed"), "\(e)")
                }
            }
        }
    }

    // MARK: menu bar

    // What a person finds in the menu bar while the main window is open: Voice Memos' menus, as far as STT has things
    // to put in them.
    func buildMenu() {
        let bar = NSMenu()
        func menu(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
            let m = NSMenu(title: title); items.forEach(m.addItem)
            let host = NSMenuItem(title: title, action: nil, keyEquivalent: ""); host.submenu = m; bar.addItem(host)
            return m
        }
        func item(_ title: String, _ action: Selector?, _ key: String = "", _ mods: NSEvent.ModifierFlags = .command, _ target: AnyObject? = nil) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            i.keyEquivalentModifierMask = mods; i.target = target
            return i
        }
        let updates = item(L("Check for Updates…"), #selector(Updates.check), "", [], Updates.shared)
        _ = menu("STT", [item(L("Settings…"), #selector(showSettings), ",", .command, self),
                         item(L("Dictionary…"), #selector(showDictionary), "", [], self), updates, .separator(),
                         item(L("Hide STT"), #selector(NSApplication.hide(_:)), "h"),
                         item(L("Hide Others"), #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
                         item(L("Show All"), #selector(NSApplication.unhideAllApplications(_:))), .separator(),
                         item(L("Quit STT"), #selector(NSApplication.terminate(_:)), "q")])
        _ = menu(L("File"), [item(L("New Recording"), #selector(newRecording), "n", .command, self),
                             item(L("Transcribe File…"), #selector(chooseFiles), "o", .command, self), .separator(),
                             item(L("Close"), #selector(NSWindow.performClose(_:)), "w")])
        let find = item(L("Find"), #selector(findRecordings), "f", .command, self)
        _ = menu(L("Edit"), [item(L("Undo"), Selector(("undo:")), "z"), item(L("Redo"), Selector(("redo:")), "z", [.command, .shift]), .separator(),
                             item(L("Cut"), #selector(NSText.cut(_:)), "x"), item(L("Copy"), #selector(NSText.copy(_:)), "c"),
                             item(L("Paste"), #selector(NSText.paste(_:)), "v"), item(L("Delete"), #selector(NSText.delete(_:))),
                             item(L("Select All"), #selector(NSText.selectAll(_:)), "a"), .separator(),
                             find])
        _ = menu(L("View"), [item(L("Show Sidebar"), #selector(NSSplitViewController.toggleSidebar(_:)), "s", [.command, .control])])
        let win = menu(L("Window"), [item(L("Minimize"), #selector(NSWindow.performMiniaturize(_:)), "m"),
                                     item(L("Zoom"), #selector(NSWindow.performZoom(_:))), .separator(),
                                     item("STT", #selector(showMain), "0", .command, self)])
        NSApp.mainMenu = bar
        NSApp.windowsMenu = win
    }

    // The test copy only (bundle id …stt.test, build TEST=1): a theme and a state for the shots shown to him, from the
    // environment. The real app never reads these.
    func demo() {
        guard Bundle.main.bundleIdentifier?.hasSuffix(".test") == true else { return }
        let env = ProcessInfo.processInfo.environment
        if let a = env["STT_APPEARANCE"] { NSApp.appearance = NSAppearance(named: a == "dark" ? .darkAqua : .aqua) }
        // The main window wholly transparent and behind all others, to be drawn by STT_SNAP on a person's own Mac.
        if env["STT_UNSEEN"] != nil, main == nil {
            let m = MainWindow(); main = m
            Shelf.shared.reload()
            m.window.alphaValue = 0; m.window.ignoresMouseEvents = true; m.window.collectionBehavior = [.stationary, .ignoresCycle]
            Shelf.shared.windowWidth = m.window.frame.width
            m.window.orderBack(nil)
        }
        // A picture of every window drawn by the app itself, for test machines where screencapture sees only the
        // wallpaper over ssh (macOS 13).
        if let dir = env["STT_SNAP"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) {
                for (i, w) in NSApp.windows.filter(\.isVisible).enumerated() {
                    guard let v = w.contentView?.superview ?? w.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { continue }
                    v.cacheDisplay(in: v.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(dir)/w\(i).png"))
                    // What the toolbar holds, since a drawing of the window leaves the toolbar out on some systems.
                    let items = (w.toolbar?.items ?? []).map { "\($0.itemIdentifier.rawValue) \($0.label) visible=\(w.toolbar?.visibleItems?.contains($0) == true)" }
                    try? (["\(w.title) \(Int(w.frame.width))x\(Int(w.frame.height))"] + items).joined(separator: "\n").write(toFile: "\(dir)/w\(i).txt", atomically: true, encoding: .utf8)
                }
            }
        }
        let s = Shelf.shared
        switch env["STT_DEMO"] {
        case "recording", "transcribing":
            s.started = Date().addingTimeInterval(-4.71); s.phase = .recording
            var x: UInt64 = 7
            Meter.shared.wave = (0..<94).map { i in
                x = x &* 6364136223846793005 &+ 1442695040888963407
                let r = Float(x >> 40) / Float(1 << 24), word = sin(Float(i) / 2.3) * 0.5 + 0.5
                return min(1, (0.12 + 0.5 * word + 0.38 * r) * ((i / 17) % 5 == 4 ? 0.05 : 1))
            }
            if env["STT_DEMO"] == "transcribing" { s.stopped = Date(); s.phase = .transcribing }
            else {
                Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
                    MainActor.assumeIsolated { if s.phase == .recording { Meter.shared.wave.append(Float.random(in: 0.1...0.9)) } }
                }
            }
        case "deliver":
            // The output path without a microphone: STT_TEXT (and STT_TEXT2 half a second later) delivered as a dictation
            // 4 s after launch, time for the test to bring another app forward.
            // STT_INTO=now: the app in front 3 s after launch is the one the dictation ended in, a second for the test to change it.
            var into: pid_t?
            if env["STT_INTO"] == "now" { DispatchQueue.main.asyncAfter(deadline: .now() + 3) { into = Self.front } }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { self.deliver(env["STT_TEXT"] ?? "STT test", into: into) }
            if let t = env["STT_TEXT2"] { DispatchQueue.main.asyncAfter(deadline: .now() + 4.5) { self.deliver(t) } }
        case "settings": window?.show()
        case "keep":   // the keep menu open over the Settings window, for its shots
            window?.show(); NSApp.activate(ignoringOtherApps: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.keepPicker.performClick(nil) }
        case "dictionary": window?.show(); showDictionary()
        case "select": DispatchQueue.main.asyncAfter(deadline: .now() + 1) { s.demoSelection = 3 }
        case "search":   // STT_SEARCH looked for, the recording number STT_AT opened; STT_TEXT: the texts of the history, a line each
            for t in (env["STT_TEXT"] ?? "").split(separator: "\n") { History.shared.add(text: String(t), samples: [Float](repeating: 0, count: 48000), model: "", language: nil) }
            s.reload()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { s.demoSearch = env["STT_SEARCH"] ?? "a" }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { let at = Int(env["STT_AT"] ?? "0") ?? 0; if at < s.items.count { s.returned = [s.items[at].objectID] } }
        case "confirm": DispatchQueue.main.asyncAfter(deadline: .now() + 1) { s.folder = .deleted; s.demoAsk = true; s.demoSelection = 2 }
        case "deleted": DispatchQueue.main.asyncAfter(deadline: .now() + 1) { s.folder = .deleted; s.demoSelection = 1 }
        case "adds":
            // Dictations landing one after another while the window is open (STT_ADDS of them, a second apart), the way
            // entry.swift adds a real one: the case of the 0.7.1 list that showed the newest text on many rows.
            var n = 0
            Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { t in
                MainActor.assumeIsolated {
                    n += 1
                    if let r = History.shared.add(text: "Test dictation \(n)", samples: [Float](repeating: 0, count: 16000 * n),
                                                  model: "", language: nil) { s.added(r) }
                    if n >= Int(env["STT_ADDS"] ?? "12") ?? 12 { t.invalidate() }
                }
            }
        default: break
        }
    }

    // ⌘F: the search field of the main window. The text finder's own action, which stood here, is answered by nobody in it.
    // SwiftUI puts the field into a toolbar item of its own (14+); on 13 it stands above the list.
    @objc func findRecordings() {
        guard let w = main?.window, w.isVisible else { return }
        w.makeKeyAndOrderFront(nil)
        if let search = w.toolbar?.items.lazy.compactMap({ $0 as? NSSearchToolbarItem }).first { search.beginSearchInteraction(); return }
        func field(_ v: NSView) -> NSTextField? {
            if let f = v as? NSTextField, f.isEditable, f.placeholderString == L("Search Recordings") { return f }
            return v.subviews.lazy.compactMap(field).first
        }
        if let f = (w.contentView?.superview ?? w.contentView).flatMap(field) { w.makeFirstResponder(f) }
    }

    // ⌘N, as Voice Memos' New Recording: the same as the key.
    @objc func newRecording() { Shelf.shared.byButton = true; pressed() }
}
