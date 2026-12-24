// The dictionary's window on the Mac (the words and pairs themselves: shared/dictionary.swift).

import AppKit

// The dictionary's own small window, opened from the main window's «Dictionary» row. Words as tags (Return or a comma
// makes one, Delete removes it), «Restore» brings back removed preset words; under them the replacements as two columns,
// heard and written, with + and −, as macOS's own Text Replacements.
@MainActor final class DictionaryWindow: NSObject, NSTokenFieldDelegate, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate {
    let panel: NSPanel
    let field = NSTokenField()
    let restore = NSButton(title: "", target: nil, action: nil)
    let note = NSTextField(wrappingLabelWithString: "")
    let table = PairsTable()
    let plusMinus = NSSegmentedControl()
    let restorePairs = NSButton(title: "", target: nil, action: nil)
    var rows: [[String]] = []
    // What the window last showed of the stored lists (2026-11-15, for stt-cli --add-word / --add-pair): the window writes
    // its whole state when an edit ends or it closes, and while a person types here a change made elsewhere is not shown
    // yet (reload, below). So a write keeps what was added elsewhere meanwhile: stored now, never shown here, and not typed
    // here either. What the person removed here was shown, so it stays removed.
    var shownWords: [String] = [], shownHeard: Set<String> = [], shownRows: [[String]] = []
    var beside: (() -> NSWindow?)?
    var takesWords: (() -> Bool)?   // false for a model that ignores the list (Parakeet)

    override init() {
        let W: CGFloat = 420, H: CGFloat = 470, M: CGFloat = 20
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: W, height: H), styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        panel.title = L("Dictionary")
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.delegate = self
        let v = panel.contentView!

        func label(_ s: String, _ y: CGFloat, bold: Bool = false) -> NSTextField {
            let l = NSTextField(wrappingLabelWithString: s)
            l.font = bold ? .boldSystemFont(ofSize: 13) : .systemFont(ofSize: 11)
            l.textColor = bold ? .labelColor : .secondaryLabelColor
            l.frame = NSRect(x: M, y: y, width: W - 2 * M, height: bold ? 18 : 28)
            v.addSubview(l)
            return l
        }
        _ = label(L("Words"), H - 38, bold: true)
        _ = label(L("Names and terms written exactly as here. Return adds a word."), H - 70)
        let scroll = NSScrollView(frame: NSRect(x: M, y: H - 196, width: W - 2 * M, height: 120))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        field.frame = NSRect(x: 0, y: 0, width: scroll.contentSize.width, height: 120)
        field.autoresizingMask = [.width]
        field.tokenizingCharacterSet = CharacterSet(charactersIn: ",\n")
        field.tokenStyle = .rounded
        field.isBordered = false
        field.delegate = self
        field.target = self; field.action = #selector(wordsEdited)
        (field.cell as? NSTokenFieldCell)?.wraps = true
        scroll.documentView = field
        v.addSubview(scroll)
        note.font = .systemFont(ofSize: 11)
        note.textColor = .secondaryLabelColor
        note.frame = NSRect(x: M, y: H - 236, width: W - 2 * M - 120, height: 32)
        v.addSubview(note)
        field.setAccessibilityLabel(L("Words"))
        table.setAccessibilityLabel(L("Replacements"))
        plusMinus.setAccessibilityLabel(L("Add or remove a replacement"))
        restore.setAccessibilityLabel(L("Restore Words"))
        restorePairs.setAccessibilityLabel(L("Restore Replacements"))
        restore.title = L("Restore")
        restore.bezelStyle = .rounded
        restore.controlSize = .small
        restore.target = self; restore.action = #selector(restorePreset)
        restore.sizeToFit()
        restore.frame.origin = NSPoint(x: W - M - restore.frame.width, y: H - 226)
        v.addSubview(restore)

        _ = label(L("Replacements"), H - 268, bold: true)
        _ = label(L("What a model writes, and what to write instead. For every model."), H - 300)
        for (id, title) in [("heard", L("Heard")), ("written", L("Written"))] {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            c.title = title
            c.width = (W - 2 * M - 20) / 2
            table.addTableColumn(c)
        }
        table.dataSource = self; table.delegate = self
        // As macOS's Text Replacements: several rows at once (⌘A, Shift, ⌘-click), ⌫ removes them, ⌘C copies them as
        // «heard<Tab>written» lines and ⌘V adds such lines as rows (a list from a note or another Mac in one go).
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = false   // which column is which goes by its place
        table.remove = { [weak self] in self?.removeSelected() }
        table.copyRows = { [weak self] in self?.copySelected() }
        table.pasteRows = { [weak self] in self?.pasteRows() ?? false }
        table.usesAlternatingRowBackgroundColors = true
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        let tableScroll = NSScrollView(frame: NSRect(x: M, y: 48, width: W - 2 * M, height: H - 300 - 54))
        tableScroll.hasVerticalScroller = true
        tableScroll.borderType = .bezelBorder
        tableScroll.documentView = table
        v.addSubview(tableScroll)
        plusMinus.segmentCount = 2
        plusMinus.setImage(NSImage(named: NSImage.addTemplateName), forSegment: 0)
        plusMinus.setImage(NSImage(named: NSImage.removeTemplateName), forSegment: 1)
        plusMinus.trackingMode = .momentary
        plusMinus.segmentStyle = .smallSquare
        plusMinus.target = self; plusMinus.action = #selector(plusMinusClicked)
        plusMinus.frame = NSRect(x: M, y: 24, width: 48, height: 24)
        v.addSubview(plusMinus)
        // The built-in pairs that were removed, back: the same small button as under the words, level with + and −.
        restorePairs.title = L("Restore")
        restorePairs.bezelStyle = .rounded
        restorePairs.controlSize = .small
        restorePairs.target = self; restorePairs.action = #selector(restoreBuiltInPairs)
        restorePairs.sizeToFit()
        restorePairs.frame.origin = NSPoint(x: W - M - restorePairs.frame.width, y: 24 + (24 - restorePairs.frame.height) / 2)
        v.addSubview(restorePairs)
    }

    // The field grows with its tags and the scroll view around it scrolls; a fixed field hid the words past its end.
    func fitField() {
        let w = field.frame.width
        field.preferredMaxLayoutWidth = w
        let cell = field.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: w, height: 100_000)).height ?? 0
        // Both measures came out a line or two short of the drawn tags on macOS 26 (the last row was cut): a line more.
        field.frame.size.height = max(120, ceil(max(cell, field.intrinsicContentSize.height)) + 24)
    }
    // The end of the list in view, where a new word goes.
    func scrollToEnd() {
        guard let sv = field.enclosingScrollView else { return }
        let y = field.isFlipped ? max(0, field.frame.height - sv.contentSize.height) : 0
        sv.contentView.scroll(to: NSPoint(x: 0, y: y)); sv.reflectScrolledClipView(sv.contentView)
    }
    // A paste becomes tags, a line or a comma each, as AppKit itself would make them; what is no list of words (a piece over
    // 100 characters) is refused: an article pasted here by mistake was laid out as one tag again and again and stopped the
    // app for half a minute (found by imp, 2026-12-23). So is a list that would take the field past 200 words: its layout
    // grows faster than its tags (0.1 s for 160, 0.6 s for 320, at every key). nil refuses; an empty list would hand the
    // paste back to AppKit (measured on 27.2).
    func tokenField(_ t: NSTokenField, readFrom pboard: NSPasteboard) -> [Any]? {
        guard let s = pboard.string(forType: .string) else { return nil }
        let words = s.split { $0 == "," || $0.isNewline }.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        // What the paste takes the place of is not counted: a tag is one character of the selection.
        let stay = max(0, shownWords.count - (field.currentEditor()?.selectedRange.length ?? 0))
        guard !words.isEmpty, words.count <= 20 || stay + words.count <= 200, words.allSatisfy({ $0.utf16.count <= 100 }) else { NSSound.beep(); return nil }
        return words
    }
    // Saved a second after the last key, so a word works in the next dictation without closing the window, and the person's
    // other Macs are not sent «C», «Cl», «Cla» on its way.
    func controlTextDidChange(_ n: Notification) {
        guard (n.object as? NSTokenField) === field else { return }
        fitField(); scrollToEnd()
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(wordsEdited), object: nil)
        perform(#selector(wordsEdited), with: nil, afterDelay: 1, inModes: [.common])
    }

    func show() {
        reload()
        if !panel.isVisible { position() }
        panel.orderFrontRegardless()
        panel.makeKey()
        NSApp.activate(ignoringOtherApps: true)
        // Ready to type at the end of the list, nothing selected (the field selects all its tags when it takes focus).
        panel.makeFirstResponder(field)
        if let editor = field.currentEditor() { editor.selectedRange = NSRange(location: editor.string.utf16.count, length: 0) }
        scrollToEnd()
    }

    // Beside Settings (right, else left, top edges level) when it is visible and fits; otherwise centred on screen.
    private func position() {
        guard let main = beside?(), main.isVisible, let screen = (main.screen ?? NSScreen.main)?.visibleFrame else {
            panel.center()
            return
        }
        let size = panel.frame.size, gap: CGFloat = 12
        let y = min(max(main.frame.maxY - size.height, screen.minY), max(screen.maxY - size.height, screen.minY))
        for x in [main.frame.maxX + gap, main.frame.minX - gap - size.width]
        where screen.contains(NSRect(x: x, y: y, width: size.width, height: size.height)) {
            panel.setFrameOrigin(NSPoint(x: x, y: y))
            return
        }
        panel.center()
    }

    // What is stored now: at opening, and when another device of the person's changed the dictionary (store.swift). Not in
    // the middle of a person's typing here: that would lose a row being written; it comes once the edit ends, and the edit,
    // being the later one, is what both devices keep.
    var reloadAfterEdit = false
    func reload(elsewhere: Bool = false) {
        if elsewhere, panel.isVisible, panel.firstResponder is NSTextView { reloadAfterEdit = true; return }
        reloadAfterEdit = false
        field.objectValue = Words.words
        fitField()
        rows = Words.replacements.map { [$0.heard, $0.written] }
        shownWords = Words.words; shownHeard = Set(rows.map { $0[0].lowercased() }); shownRows = rows
        table.reloadData()
        refresh()
    }

    func refresh() {
        restore.isEnabled = !Words.missingPreset.isEmpty
        restorePairs.isEnabled = !Words.missingPairs.isEmpty
        note.stringValue = takesWords?() == false ? L("Parakeet doesn’t take a word list: only replacements work with it.") : ""
    }

    @objc func wordsEdited() {
        let mine = (field.objectValue as? [String]) ?? []
        guard mine != shownWords else { return refresh() }   // nothing changed here: what was changed elsewhere meanwhile stays changed
        let known = Set((shownWords + mine).map { $0.lowercased() })
        Words.words = mine + Words.words.filter { !known.contains($0.lowercased()) }
        shownWords = mine
        refresh()
    }
    func controlTextDidEndEditing(_ n: Notification) {
        guard let f = n.object as? NSTextField, f !== field else {
            wordsEdited()
            if reloadAfterEdit { DispatchQueue.main.async { self.reload() } }
            return
        }
        let row = table.row(for: f), column = table.column(for: f)
        guard row >= 0, row < rows.count, column >= 0 else { return }
        rows[row][column] = f.stringValue
        saveRows()
        if reloadAfterEdit { DispatchQueue.main.async { self.reload() } }
    }

    // Tab in the first column goes on to the second one of the same row, as in macOS's Text Replacements.
    func control(_ c: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard c !== field, selector == #selector(NSResponder.insertTab(_:)), table.column(for: c) == 0 else { return false }
        let row = table.row(for: c)
        if let f = c as? NSTextField, row >= 0, row < rows.count { rows[row][0] = f.stringValue }
        DispatchQueue.main.async { self.table.editColumn(1, row: row, with: nil, select: true) }
        return true
    }
    func windowWillClose(_ n: Notification) { panel.makeFirstResponder(nil); wordsEdited(); saveRows() }

    @objc func restorePreset() {
        wordsEdited()
        Words.restore()
        field.objectValue = Words.words
        shownWords = Words.words
        fitField()
        refresh()
    }

    @objc func restoreBuiltInPairs() {
        panel.makeFirstResponder(nil)
        saveRows()
        Words.restorePairs()
        rows = Words.replacements.map { [$0.heard, $0.written] }
        shownRows = rows
        shownHeard = Set(rows.map { $0[0].lowercased() })
        table.reloadData()
        refresh()
    }

    @objc func plusMinusClicked() {
        if plusMinus.selectedSegment == 0 {
            panel.makeFirstResponder(nil)
            rows.append(["", ""])
            table.reloadData()
            table.editColumn(0, row: rows.count - 1, with: nil, select: true)
        } else {
            removeSelected()
        }
    }

    func removeSelected() {
        let picked = table.selectedRowIndexes.filter { $0 < rows.count }
        guard !picked.isEmpty else { return }
        panel.makeFirstResponder(nil)
        take(picked.map { ($0, rows[$0]) })
        panel.makeFirstResponder(table)
    }
    // ⌘A and ⌫ took the whole table from every Mac of the person's: ⌘Z brings the rows back where they stood.
    private func take(_ gone: [(at: Int, row: [String])]) {
        for g in gone.reversed() { if let i = rows.indices.contains(g.at) && rows[g.at] == g.row ? g.at : rows.firstIndex(of: g.row) { rows.remove(at: i) } }
        shown(gone) { $0.put(gone) }
    }
    private func put(_ back: [(at: Int, row: [String])]) {
        let have = Set(rows.map { $0[0].lowercased() })
        for b in back where b.row[0].isEmpty || !have.contains(b.row[0].lowercased()) { rows.insert(b.row, at: min(b.at, rows.count)) }
        shown(back) { $0.take(back) }
    }
    private func shown(_ changed: [(at: Int, row: [String])], undo: @escaping (DictionaryWindow) -> Void) {
        table.reloadData()
        saveRows()
        panel.undoManager?.registerUndo(withTarget: self) { w in MainActor.assumeIsolated { w.panel.makeFirstResponder(nil); undo(w); w.panel.makeFirstResponder(w.table) } }
        panel.undoManager?.setActionName(L("Delete"))
    }

    func copySelected() {
        let lines = table.selectedRowIndexes.filter { $0 < rows.count }.map { rows[$0].joined(separator: "\t") }
        guard !lines.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
    }

    // Lines «heard<Tab>written» (also «heard → written», «heard = written»); false when the text holds none, so a
    // plain word pasted over the table does nothing rather than make a half row.
    func pasteRows() -> Bool {
        guard let text = NSPasteboard.general.string(forType: .string) else { return false }
        var added: [[String]] = []
        for line in text.components(separatedBy: .newlines) {
            for sep in ["\t", " → ", " -> ", " = "] where line.contains(sep) {
                let parts = line.components(separatedBy: sep).map { $0.trimmingCharacters(in: .whitespaces) }
                if parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty { added.append(parts) }
                break
            }
        }
        guard !added.isEmpty else { return false }
        panel.makeFirstResponder(nil)
        rows += added
        table.reloadData()
        saveRows()
        table.selectRowIndexes(IndexSet((rows.count - added.count)..<rows.count), byExtendingSelection: false)
        table.scrollRowToVisible(rows.count - 1)
        panel.makeFirstResponder(table)
        return true
    }

    func saveRows() {
        guard rows != shownRows else { return refresh() }   // as with the words
        shownRows = rows
        let mine = rows.map { (Words.tidy($0[0]), Words.tidy($0[1])) }
            .filter { !$0.0.isEmpty && !$0.1.isEmpty }
        let known = shownHeard.union(mine.map { $0.0.lowercased() })
        Words.replacements = mine + Words.replacements.filter { !known.contains($0.heard.lowercased()) }
        shownHeard = Set(rows.map { Words.tidy($0[0]).lowercased() })
        refresh()
    }

    func numberOfRows(in t: NSTableView) -> Int { rows.count }
    func tableView(_ t: NSTableView, viewFor c: NSTableColumn?, row: Int) -> NSView? {
        let f = NSTextField(string: rows[row][c?.identifier.rawValue == "heard" ? 0 : 1])
        f.setAccessibilityLabel(c?.title)
        f.isBordered = false
        f.drawsBackground = false
        f.isEditable = true
        f.lineBreakMode = .byTruncatingTail
        f.delegate = self
        return f
    }
}

// The replacements table: ⌫ and Delete remove the selected rows, ⌘C and ⌘V work on whole rows (Edit menu, app-menu.swift).
final class PairsTable: NSTableView {
    var remove: () -> Void = {}
    var copyRows: () -> Void = {}
    var pasteRows: () -> Bool = { false }
    override func keyDown(with e: NSEvent) {
        if [51, 117].contains(Int(e.keyCode)), e.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.function).isEmpty { remove(); return }
        super.keyDown(with: e)
    }
    @objc func delete(_ sender: Any?) { remove() }
    @objc func copy(_ sender: Any?) { copyRows() }
    @objc func paste(_ sender: Any?) { if !pasteRows() { NSSound.beep() } }
    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(delete(_:)), #selector(copy(_:)): return selectedRow >= 0
        case #selector(paste(_:)): return NSPasteboard.general.string(forType: .string) != nil
        default: return super.validateUserInterfaceItem(item)
        }
    }
}
