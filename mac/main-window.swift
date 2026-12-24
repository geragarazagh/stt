// The main window since history (his choice 2026-11-11, stt.md «Decisions», History): Voice Memos' window on the Mac.
// The recordings on the left, newest first, the record button under them; the open one on the right, its text editable
// and its audio under it; the folders All Recordings and Recently Deleted in a sidebar (deleted ones stay there 30 days,
// his choice 2026-11-11, as Voice Memos). Today's small window became the Settings window (⌘,). One logic with the iPhone app: the same
// shelf, the same actions (copy, share, transcribe again, show in Finder, delete), the same words.
// - Selection is the system's own, as in Finder and Voice Memos: ⌘A, Shift for a range, ⌘-click one by one; ⌫ moves
//   to Recently Deleted (nothing asked, nothing lost yet), there it deletes forever after one question; ⌘C copies the selected texts; right-click acts on the selection.
// - Search filters by the text, and shows where it was found: the row begins there, the open text is brought to it, each place marked.
// - While the window is open STT is a normal app (Dock icon, menu bar: Settings under ⌘,), as a window one works in should
//   be (rules.md, section 3); closed, it goes back to the background with the hot key, as before.
// - SwiftUI as macOS 13 has it (NavigationSplitView, List selection, searchable, contextMenu(forSelectionType:)); nothing
//   newer, since STT runs on 13.
import AppKit
import AVFoundation
import CoreData
import SwiftUI

// Loudness of every 50 ms of the recording so far, 0...1. Apart from the shelf: it changes 20 times a second, and whoever
// watched the shelf (the whole window, a search through a thousand texts with it) was built anew as often.
@MainActor final class Meter: ObservableObject {
    static let shared = Meter()
    @Published var wave: [Float] = []
}

// What the window shows and what it asks the app to do.
@MainActor final class Shelf: ObservableObject {
    static let shared = Shelf()
    enum Phase { case idle, recording, transcribing }
    enum Folder: Hashable { case all, deleted }
    @Published var items: [Recording] = []
    @Published var trash: [Recording] = []
    @Published var folder: Folder = .all
    @Published var phase: Phase = .idle
    @Published var started = Date()
    @Published var stopped: Date?
    @Published var newest: NSManagedObjectID?    // selected and shown after a recording lands
    @Published var busy: Set<NSManagedObjectID> = []   // transcribing again
    @Published var keep: Keep = History.shared.keep
    @Published var demoSearch = ""
    @Published var demoSelection = 0   // the test copy's shots only (app-menu.swift, demo())
    @Published var windowWidth: CGFloat = 0   // the window's own width (MainWindow), which decides a narrow window
    var demoAsk = false

    var record: () -> Void = {}
    var cancel: () -> Void = {}
    var again: (Recording, ASRModel) -> Void = { _, _ in }
    var settings: () -> Void = {}
    var hotKey: () -> String = { "" }

    var shown: [Recording] { folder == .all ? items : trash }
    func reload() { items = History.shared.all(); trash = History.shared.trash(); keep = History.shared.keep }

    // A new recording is opened when it lands, but not over something else being done here: a search, several rows picked,
    // Recently Deleted, a text being corrected. One ended in this window always is.
    // A closed window has nothing being done in it: the newest is what it opens with.
    var expected = false, byButton = false, searching = false, picked = 0
    var writing: () -> Bool = { false }, visible: () -> Bool = { false }
    func added(_ r: Recording) {
        defer { expected = false }
        guard expected || !visible() || folder == .all && !searching && picked < 2 && !writing() else { reload(); return }
        folder = .all; reload(); newest = r.objectID
    }

    // Transcribe Again: the text that was there, perhaps corrected by hand, comes back with ⌘Z.
    func reread(_ r: Recording, _ text: String?, _ model: String?) {
        let old = r.text, was = r.model
        guard r.managedObjectContext != nil, !r.isDeleted, History.shared.reread(r, text: text, model: model), old != nil, let undo else { return }
        undo.registerUndo(withTarget: self) { s in MainActor.assumeIsolated { s.reread(r, old, was) } }
        undo.setActionName(L("Transcribe Again"))
    }

    func pick(_ ids: Set<NSManagedObjectID>) -> [Recording] { (items + trash).filter { ids.contains($0.objectID) } }
    // Edit ▸ Undo in the window: ⌘Z takes a Delete back and a Recover too, ⇧⌘Z does it again, as in Notes; what came back is
    // selected in the list it came to. What was erased since is not there to come back, and is passed by.
    weak var undo: UndoManager?
    @Published var returned: Set<NSManagedObjectID> = []
    private func step(_ ids: Set<NSManagedObjectID>, deleted: Bool, _ name: String) {
        guard !ids.isEmpty, let undo else { return }
        undo.registerUndo(withTarget: self) { s in
            MainActor.assumeIsolated {
                let there = Set(s.pick(ids).map(\.objectID))
                if deleted { s.bringBack(there) } else { History.shared.delete(s.pick(there)); s.reload() }
                if deleted == (s.folder == .all) { s.returned = there }
                s.step(there, deleted: !deleted, name)
            }
        }
        undo.setActionName(L(name))
    }
    func delete(_ ids: Set<NSManagedObjectID>) {
        let there = Set(pick(ids).map(\.objectID))
        History.shared.delete(pick(there)); reload()
        step(there, deleted: true, there.count == 1 ? "Delete Recording" : "Delete Recordings")
    }
    // A cancelled recording has no text until it is wanted back: then it is transcribed, with the model in use.
    func recover(_ ids: Set<NSManagedObjectID>) {
        let there = Set(pick(ids).map(\.objectID))
        bringBack(there)
        step(there, deleted: false, there.count == 1 ? "Recover Recording" : "Recover Recordings")
    }
    private func bringBack(_ ids: Set<NSManagedObjectID>) {
        let rs = pick(ids)
        History.shared.recover(rs); reload()
        guard let m = models.first(where: { $0.id == UserDefaults.standard.string(forKey: "model") && $0.isHere }) else { return }
        for r in rs where r.notTranscribed { again(r, m) }
    }
    func erase(_ ids: Set<NSManagedObjectID>) { History.shared.erase(pick(ids)); reload() }

    // As they were said, the oldest first: the list shows the newest on top, and thoughts copied from it came out backwards.
    static func inOrder(_ rs: [Recording]) -> [String] {
        rs.sorted { ($0.created ?? .distantPast) < ($1.created ?? .distantPast) }.compactMap(\.text).filter { !$0.isEmpty }
    }

    func copy(_ ids: Set<NSManagedObjectID>) {
        let texts = Shelf.inOrder(pick(ids))
        guard !texts.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(texts.joined(separator: "\n\n"), forType: .string)
    }
}

/// AppKit trims a window that reaches past the screen's usable area each time it is ordered in, and a tiled half does
/// reach a few points past visibleFrame (into the Dock's margin). Leave any frame inside the screen alone so tiling,
/// Fill, Center, and Return to Previous Size behave cleanly; still constrain frames that leave the screen.
final class STTWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        if let s = screen ?? self.screen, s.frame.contains(frameRect) { return frameRect }
        return super.constrainFrameRect(frameRect, to: screen)
    }
}

@MainActor final class MainWindow: NSObject, NSWindowDelegate {
    let window: NSWindow
    var closed: () -> Void = {}
    // Audio or video dropped anywhere on the window is transcribed to a .txt beside it, as a drop on Settings does.
    let drop = WindowDrop(frame: .zero)
    // The minimum this class enforces. window.minSize alone does not hold: NSHostingController resets it (and
    // contentMinSize) to zero once the window is shown, even with sizingOptions = [] (measured 2026-12-02: 660 x 440
    // set, 0 x 0 after orderFront; the window could be dragged down to its traffic lights). windowWillResize clamps.
    var minimum = MainWindow.baseMinSize
    var resizeObserver: NSObjectProtocol?   // the window lives as long as the app; kept so it is owned

    // Content minimum: content list (240) + detail (340) + enough width over detail so Share, Delete and the toolbar
    // search field stay unfolded at minimum, while still fitting a half-screen tile on a 13" MacBook Air (1440 pt).
    // Height fits the expanded RecordBar + list rows and the Detail editor + PlayerBar with no extra scroll bars.
    static let baseMinSize = NSSize(width: 660, height: 440)
    // From this width the folders stand beside the list without folding the toolbar (the three columns' minimums, 200 + 240 + 340); below it they lay over the list
    // (ShelfView, «A narrow window»). Measured on the test copy 2026-12-02. macOS 13 (no toolbar, folders always
    // beside) takes it as its minimum.
    static let tileWidth: CGFloat = 780
    static let maxDefaultSize = NSSize(width: 1120, height: 760)

    override init() {
        window = STTWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 520),
                           styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        super.init()
        window.title = "STT"
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.toolbarStyle = .unified
        let host = NSHostingController(rootView: ShelfView().environmentObject(Shelf.shared))
        // Window sizing and minimum are owned here (clamped to the active screen's visibleFrame) so SwiftUI never
        // overrides window.minSize or fights macOS tiling, Center, Fill, or Return to Previous Size.
        host.sizingOptions = []
        window.contentViewController = host
        drop.frame = host.view.bounds
        drop.autoresizingMask = [.width, .height]
        host.view.addSubview(drop)
        window.delegate = self
        Shelf.shared.undo = window.undoManager
        Shelf.shared.visible = { [weak window] in window?.isVisible == true }
        Shelf.shared.writing = { [weak window] in NSApp.isActive && window?.isKeyWindow == true && (window?.firstResponder as? NSTextView)?.isEditable == true }
        // The width that decides a narrow window (ShelfView). A notification, not windowDidResize: that delegate call never
        // came (measured 2026-12-02, an Accessibility resize and a drag alike), while windowWillResize does.
        resizeObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let w = self?.window.frame.width { Shelf.shared.windowWidth = w } }
        }
        applyMinimum()
        if !window.setFrameUsingName("STT") {
            window.setFrame(Self.firstFrame(on: window.screen ?? NSScreen.main, minimum: minimum), display: false)
        }
        fitOnScreen()
        window.setFrameAutosaveName("STT")
    }

    func show() {
        Shelf.shared.reload()
        applyMinimum()
        fitOnScreen()
        Shelf.shared.windowWidth = window.frame.width
        NSApp.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ n: Notification) { closed() }
    func windowDidChangeScreen(_ n: Notification) { applyMinimum() }
    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        NSSize(width: max(frameSize.width, minimum.width), height: max(frameSize.height, minimum.height))
    }

    /// Minimum size derived from content + toolbar needs, clamped to the active screen's visible area so smaller
    /// displays (13" Air, 1024x768) never get a minimum larger than the screen.
    func applyMinimum() {
        let v = (window.screen ?? NSScreen.main)?.visibleFrame.size
            ?? NSSize(width: Self.baseMinSize.width, height: Self.baseMinSize.height)
        var base = Self.baseMinSize.width
        if #unavailable(macOS 14) { base = Self.tileWidth }
        let next = NSSize(
            width: max(320, min(base, v.width.rounded(.down))),
            height: max(240, min(Self.baseMinSize.height, v.height.rounded(.down)))
        )
        minimum = next
        if window.minSize != next { window.minSize = next }
        if window.frame.width < next.width - 0.5 || window.frame.height < next.height - 0.5 { fitOnScreen() }
    }

    /// Keep the frame on-screen and at least minSize without touching valid frames inside screen.frame (e.g. tiles).
    func fitOnScreen() {
        guard let screen = window.screen ?? NSScreen.main else { return }
        if screen.frame.contains(window.frame)
            && window.frame.width >= minimum.width - 0.5
            && window.frame.height >= minimum.height - 0.5 { return }
        let v = screen.visibleFrame
        var f = window.frame
        f.size.width = min(max(f.width, minimum.width), max(v.width, minimum.width))
        f.size.height = min(max(f.height, minimum.height), max(v.height, minimum.height))
        f.origin.x = min(max(f.minX, v.minX), max(v.maxX - f.width, v.minX))
        f.origin.y = min(max(f.minY, v.minY), max(v.maxY - f.height, v.minY))
        if f != window.frame { window.setFrame(f, display: window.isVisible) }
    }

    /// First-open frame: proportional to the screen's visible area, clamped between minimum and maxDefaultSize (with an
    /// 8 pt screen margin), centred horizontally and a third of the way down as NSWindow.center() places it.
    static func firstFrame(on screen: NSScreen?, minimum: NSSize) -> NSRect {
        let v = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let margin: CGFloat = 8
        let maxW = max(minimum.width, min(maxDefaultSize.width, v.width - 2 * margin))
        let maxH = max(minimum.height, min(maxDefaultSize.height, v.height - 2 * margin))
        let w = max(minimum.width, min((v.width * 0.58).rounded(), maxW))
        let h = max(minimum.height, min((v.height * 0.62).rounded(), maxH))
        let x = (v.midX - w / 2).rounded()
        let y = (v.minY + (v.height - h) * 2 / 3).rounded()
        return NSRect(x: x, y: y, width: w, height: h)
    }
}

// MARK: views

// Voice Memos' three columns: the folders (All Recordings, Recently Deleted), the recordings, the open one. The folders
// are hidden at first, as in Voice Memos, except on macOS 13, which has no toolbar here to show them again.
struct ShelfView: View {
    @EnvironmentObject var shelf: Shelf
    @State private var selection: Set<NSManagedObjectID> = []
    @State private var search = ""
    @State private var erasing: Set<NSManagedObjectID> = []   // asked once: Delete Forever
    @State private var columns: NavigationSplitViewVisibility = {
        if #available(macOS 14, *) { return .doubleColumn } else { return .all }
    }()
    @FocusState private var listFocused: Bool   // the list takes the keys first: ⌘A selects recordings, not text

    var inTrash: Bool { shelf.folder == .deleted }
    private var query: String { search.trimmingCharacters(in: .whitespaces) }
    var shown: [Recording] {
        let q = query
        return q.isEmpty ? shelf.shown : shelf.shown.filter { ($0.text ?? "").localizedStandardContains(q) }
    }
    /// Counts the edits of any recording (its text typed on the right, a file transcribed again), so that its row says them too.
    @State private var edits = 0
    private var items: [Row.Item] { _ = edits; return shown.map { Row.Item($0, trash: inTrash, busy: shelf.busy.contains($0.objectID)) } }
    // A row goes by its own id (Row.Item), not by the record's.
    private func scroll(_ proxy: ScrollViewProxy, to ids: Set<NSManagedObjectID>) {
        if let s = items.first(where: { ids.contains($0.object) }) { proxy.scrollTo(s.id) }
    }
    var picked: [Recording] { shelf.shown.filter { selection.contains($0.objectID) } }

    // ⌫, the trash button and Delete: to Recently Deleted at once; there, for ever after one question.
    // Only what the list shows: a selection made before a search keeps the rows the search hides, and Delete erased them.
    func remove(_ selected: Set<NSManagedObjectID>) {
        let ids = selected.intersection(shown.map(\.objectID))
        guard !ids.isEmpty else { return }
        if inTrash { erasing = ids; return }
        // The row that takes the place of the deleted ones is the open one, so ⌫ goes on down the list.
        let rows = shown.map(\.objectID), at = rows.firstIndex(where: ids.contains) ?? 0, rest = rows.filter { !ids.contains($0) }
        shelf.delete(ids)
        selection = rest.isEmpty ? [] : [rest[min(at, rest.count - 1)]]
    }

    // A swipe on the trackpad, that row alone whatever is selected: from the left Copy (Recover in Recently Deleted), from
    // the right Delete, which asks there as everywhere. The icon alone, as Mail's: a word beside it covered half the row.
    @ViewBuilder private func leading(_ r: Row.Item) -> some View {
        if inTrash {
            Button { withAnimation { shelf.recover([r.object]); selection.remove(r.object) } } label: { Image(systemName: "arrow.uturn.backward").accessibilityLabel(L("Recover")) }.tint(.blue)
        } else if !(r.text ?? "").isEmpty {
            Button { shelf.copy([r.object]) } label: { Image(systemName: "doc.on.doc.fill").accessibilityLabel(L("Copy Text")) }.tint(.blue)
        }
    }
    private func swipedAway(_ id: NSManagedObjectID) {
        // The open one alone goes as ⌫ takes it, the next one opening; any other leaves what is open as it is.
        guard !inTrash else { remove([id]); return }
        // Animated: AppKit holds the swiped row, its red stretched over it, and carries it off with the change.
        withAnimation { if selection == [id] { remove([id]) } else { shelf.delete([id]); selection.remove(id) } }
    }

    // A narrow window, as Voice Memos (a Catalyst split view) does it, measured 2026-12-02 on his Mac: below the width
    // where the folders fit beside the list and the open recording, the sidebar button lays the folders over the list
    // instead (220 pt, the rest dimmed, a click on it closes them), and the toolbar never folds; narrowing a window with
    // the folders beside the list hides them. Before, the folders squeezed the columns, the toolbar folded into «»» and
    // the sidebar button itself went into it, so the folders could not be hidden again (his screen recording that day).
    // macOS 13 has no toolbar here: the folders always stand beside the list and the window's minimum keeps room for them.
    @State private var overlay = false
    static let overlayWidth: CGFloat = 220
    var narrow: Bool {
        guard #available(macOS 14, *) else { return false }
        // The window's width, not the view's: a GeometryReader over the split view read under 780 in a 780 window.
        return shelf.windowWidth > 0 && shelf.windowWidth < MainWindow.tileWidth
    }
    var columnsBinding: Binding<NavigationSplitViewVisibility> {
        Binding(get: { columns }, set: { v in
            // The sidebar button asks for all three columns; in a narrow window it opens or closes the layer instead.
            if narrow && v != .doubleColumn && v != .detailOnly { setOverlay(!overlay) } else { columns = v }
        })
    }
    func setOverlay(_ on: Bool) {
        withAnimation(.easeInOut(duration: 0.25)) { overlay = on }
        foldersFocused = on; listFocused = !on   // the arrows and ⌫ went on to the recordings behind it
    }
    @FocusState private var foldersFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var still

    var folders: some View {
        List(selection: Binding(get: { shelf.folder }, set: { if let f = $0 { if f != shelf.folder { shelf.folder = f; selection = [] }; if overlay { setOverlay(false) } } })) {
            Label { HStack { Text(L("All Recordings")); Spacer(); Text("\(shelf.items.count)").foregroundStyle(.secondary) } }
                icon: { Image(systemName: "waveform") }.tag(Shelf.Folder.all)
            Label { HStack { Text(L("Recently Deleted")); Spacer(); Text("\(shelf.trash.count)").foregroundStyle(.secondary) } }
                icon: { Image(systemName: "trash") }.tag(Shelf.Folder.deleted)
        }
        .listStyle(.sidebar)
    }

    var body: some View {
        NavigationSplitView(columnVisibility: columnsBinding) {
            folders
            .navigationSplitViewColumnWidth(min: 200, ideal: 220, max: 280)   // «Недавно удаленные» and its count whole
        } content: {
            VStack(spacing: 0) {
            // macOS 13 puts no toolbar into a window AppKit made (SwiftUI's toolbar bridging is 14+): the search field
            // stands above the list there; delete and share stay on the right click, ⌫ and the buttons for several.
            if #unavailable(macOS 14) {
                TextField(L("Search Recordings"), text: $search).textFieldStyle(.roundedBorder).padding(.horizontal, 10).padding(.top, 8)
            }
            Group {
                if shelf.shown.isEmpty {
                    if inTrash {
                        Empty(symbol: "trash", title: "No Recordings", text: "")
                    } else {
                        Empty(symbol: "waveform", title: shelf.keep == .never ? "History Is Off" : "No Recordings",
                              text: shelf.keep == .never ? "Recordings are not kept. History can be turned on in Settings."
                                                         : String(format: L("Recording: %@ or the record button. Every recording lands here as text."), shelf.hotKey()))
                    }
                } else if shown.isEmpty {
                    Empty(symbol: "magnifyingglass", title: "No Results", text: "")
                } else {
                    // Rows of plain values (Row.Item), and one List for good: until 2026-12-23 it was made anew at every change to
                    // get round macOS 27 drawing one record in many rows, and so nothing in it could move.
                    ScrollViewReader { proxy in
                        List(selection: $selection) {
                            ForEach(items) { item in
                                Row(item: item, query: query).tag(item.object)
                                    .swipeActions(edge: .leading) { leading(item) }
                                    .swipeActions(edge: .trailing) {
                                        Button(role: inTrash ? nil : .destructive) { swipedAway(item.object) } label: { Image(systemName: "trash.fill").accessibilityLabel(L("Delete")) }.tint(.red)
                                    }
                            }
                        }
                        .contextMenu(forSelectionType: NSManagedObjectID.self) { ids in
                            Actions(ids: ids, trash: inTrash, remove: { remove($0) }, recover: { shelf.recover($0); selection.subtract($0) })
                        }
                        .focused($listFocused)
                        .onAppear {
                            listFocused = true
                            scroll(proxy, to: selection)
                        }
                        // Chosen here and not by a click: the open one was out of sight in a list scrolled down.
                        .onChange(of: shelf.newest) { id in if let id { DispatchQueue.main.async { scroll(proxy, to: [id]) } } }
                        .onChange(of: shelf.returned) { ids in if !ids.isEmpty { DispatchQueue.main.async { scroll(proxy, to: ids) } } }
                        .onDeleteCommand { remove(selection) }
                        .onCopyCommand {
                            Shelf.inOrder(picked).isEmpty ? [] : [NSItemProvider(object: Shelf.inOrder(picked).joined(separator: "\n\n") as NSString)]
                        }
                    }
                }
            }
            // Under the list, not over it: the list ends above the button, as in Voice Memos. In Recently Deleted its
            // two buttons instead, as there.
            if inTrash {
                HStack {
                    Button(L("Recover All")) { shelf.recover(Set(shelf.trash.map(\.objectID))); selection = [] }
                    Spacer()
                    Button(L("Delete All…")) { erasing = Set(shelf.trash.map(\.objectID)) }
                }
                .disabled(shelf.trash.isEmpty)
                .padding(12)
            } else {
                RecordBar()
            }
            }
            .navigationSplitViewColumnWidth(min: 240, ideal: 290, max: 420)
        } detail: {
            Group {
            if picked.count == 1, let r = picked.first {
                Detail(r: r, query: query, trash: inTrash, recover: { shelf.recover([r.objectID]); selection = [] }).id(r.objectID)
            } else if picked.count > 1 {
                Empty(symbol: "square.stack", title: String(format: L("%d Recordings Selected"), picked.count), text: "") {
                    HStack {
                        if inTrash {
                            Button(L("Recover")) { shelf.recover(selection); selection = [] }
                            Button(L("Delete Forever…")) { remove(selection) }
                        } else {
                            Button(L("Copy Texts")) { shelf.copy(selection) }
                            Button(L("Delete")) { remove(selection) }
                        }
                    }
                    .padding(.top, 8)
                }
            } else {
                Empty(symbol: "text.alignleft", title: "No Recording Selected", text: "")
            }
            }
            // The player's three buttons, its times and the model's name in one row need this much.
            .navigationSplitViewColumnWidth(min: 340, ideal: 480)
        }
        .overlay(alignment: .leading) {
            if overlay {
                ZStack(alignment: .leading) {
                    // Voice Memos' dimming: its #1e1e1e content goes to #101010 (black at 47 %); the toolbar stays.
                    Color.black.opacity(0.47).contentShape(Rectangle()).onTapGesture { setOverlay(false) }
                        .transition(.opacity)
                    folders
                        .focused($foldersFocused)
                        .onExitCommand { setOverlay(false) }
                        .modifier(NoListBackground())
                        .padding(.top, 8)
                        .frame(width: Self.overlayWidth)
                        .frame(maxHeight: .infinity, alignment: .top)
                        .background(SidebarMaterial().ignoresSafeArea(edges: .top))
                        .transition(still ? .opacity : .move(edge: .leading))
                }
            }
        }
        .onChange(of: narrow) { n in
            if n { if columns == .all { columns = .doubleColumn } }
            else if overlay { overlay = false; columns = .all }   // widened with the folders open: they stay, beside the list
        }
        .modifier(SearchInToolbar(text: $search))
        .toolbar {
            ToolbarItemGroup {
                if !inTrash, !picked.isEmpty {
                    Button { shelf.copy(selection) } label: { Label(L(picked.count == 1 ? "Copy Text" : "Copy Texts"), systemImage: "doc.on.doc") }
                        .help(L(picked.count == 1 ? "Copy Text" : "Copy Texts"))
                }
                if picked.count == 1, let r = picked.first, !inTrash { ShareMenu(r: r) }
                Button { remove(selection) } label: { Label(L("Delete"), systemImage: "trash") }
                    .disabled(selection.isEmpty)
                    .help(L(inTrash ? "Delete Forever…" : "Delete"))
            }
        }
        .alert(L(erasing.count == shelf.trash.count && erasing.count > 1 ? "Are you sure you want to permanently delete all recordings?" : "Delete Forever"),
               isPresented: Binding(get: { !erasing.isEmpty }, set: { if !$0 { erasing = [] } })) {
            Button(L("Delete Forever"), role: .destructive) {
                shelf.erase(erasing); selection.subtract(erasing); erasing = []
            }
            Button(L("Cancel"), role: .cancel) { erasing = [] }
        } message: {
            Text(L(erasing.count == 1 ? "This recording will be deleted. This action cannot be undone."
                                      : "These recordings will be deleted. This action cannot be undone."))
        }
        .onReceive(shelf.$demoSelection) { n in
            guard n > 0 else { return }
            selection = Set(shelf.shown.prefix(n).map(\.objectID))
            if shelf.demoAsk { erasing = selection }
        }
        .onReceive(shelf.$demoSearch) { q in if !q.isEmpty { search = q } }
        .onReceive(NotificationCenter.default.publisher(for: .NSManagedObjectContextObjectsDidChange)) { _ in edits += 1 }
        .onReceive(shelf.$newest) { id in
            guard let id else { return }
            search = ""; selection = [id]
        }
        .onReceive(shelf.$returned) { ids in if !ids.isEmpty { selection = ids.intersection(shown.map(\.objectID)) } }
        // What a search hides is not selected either: it was open, copied and counted without being seen.
        .onChange(of: search) { q in shelf.searching = !q.isEmpty; selection.formIntersection(shown.map(\.objectID)) }
        .onChange(of: selection) { ids in shelf.picked = ids.count }
        .onReceive(shelf.$folder) { f in search = ""; if f == .deleted, !narrow { columns = .all } }   // where one is stays in sight
        .onReceive(shelf.$items) { items in
            guard !inTrash else { return }
            let ids = Set(items.map(\.objectID)); selection.formIntersection(ids)
            if selection.isEmpty, let first = items.first, shelf.newest == nil { selection = [first.objectID] }
        }
    }
}

// What the right click offers, for one or several recordings; in Recently Deleted, Recover and Delete Forever.
struct Actions: View {
    @EnvironmentObject var shelf: Shelf
    let ids: Set<NSManagedObjectID>
    let trash: Bool
    let remove: (Set<NSManagedObjectID>) -> Void
    let recover: (Set<NSManagedObjectID>) -> Void
    var recs: [Recording] { shelf.pick(ids) }
    var body: some View {
        if !recs.isEmpty {
            if trash {
                Button(L("Recover")) { recover(ids) }
                Divider()
                Button(L("Delete Forever…")) { remove(ids) }
            } else {
                Button(L(recs.count == 1 ? "Copy Text" : "Copy Texts")) { shelf.copy(ids) }
                if recs.count == 1, let r = recs.first {
                    ShareMenu(r: r)
                    AgainMenu(r: r)
                    if let u = r.audioURL { Button(L("Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([u]) } }
                }
                Divider()
                Button(L("Delete")) { remove(ids) }
            }
        }
    }
}

struct ShareMenu: View {
    @ObservedObject var r: Recording
    var body: some View {
        Menu {
            ShareLink(item: r.text ?? "") { Text(L("Text")) }
            if let u = r.audioURL { ShareLink(item: u) { Text(L("Audio")) } }
        } label: { Label(L("Share"), systemImage: "square.and.arrow.up") }
        .help(L("Share"))
    }
}

// Transcribe again with any downloaded model; the one that made the text carries a check mark.
struct AgainMenu: View {
    @EnvironmentObject var shelf: Shelf
    @ObservedObject var r: Recording
    var body: some View {
        Menu(L("Transcribe Again")) {
            ForEach(models.filter(\.isHere), id: \.id) { m in
                Button { shelf.again(r, m) } label: {
                    if m.id == r.model { Label(m.title, systemImage: "checkmark") } else { Text(m.title) }
                }
            }
        }
        .disabled(r.audioURL == nil || shelf.busy.contains(r.objectID) || shelf.phase != .idle)
    }
}

struct Row: View {
    /// What a row shows, as plain values: given the Core Data objects themselves, macOS 27's List drew one record's text and
    /// time in every row after an insertion or a deletion.
    struct Item: Identifiable, Equatable {
        let id: String
        let object: NSManagedObjectID
        let text: String?, created: Date, duration: Double, left: String?, busy: Bool
        @MainActor init(_ r: Recording, trash: Bool, busy: Bool) {
            object = r.objectID
            id = r.objectID.uriRepresentation().absoluteString
            text = r.notTranscribed ? nil : r.text ?? ""
            created = r.created ?? Date()
            duration = r.duration
            left = trash ? daysLeft(r) : nil
            self.busy = busy
        }
    }
    let item: Item
    var query = ""   // what the search looks for
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let t = item.text { (query.isEmpty ? Text(t) : Text(foundText(t, query))).lineLimit(2) } else { Text(L("Not Transcribed")).foregroundStyle(.secondary) }
            HStack {
                Text(when(item.created) + (item.left.map { " · " + String(format: L("%@ left"), $0) } ?? ""))
                Spacer()
                if item.busy { ProgressView().controlSize(.small).accessibilityLabel(L("Transcribing…")) }
                Text(length(item.duration)).monospacedDigit()
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
    }
}

/// Every place where the search finds the query, by the same rule that filters the list.
func foundPlaces(_ q: String, in t: String) -> [Range<String.Index>] {
    var all: [Range<String.Index>] = [], rest = t[...]
    while !q.isEmpty, let hit = rest.localizedStandardRange(of: q), !hit.isEmpty { all.append(hit); rest = t[hit.upperBound...] }
    return all
}

/// A row's text while a search is on: from its beginning when the word is in sight there, else from a few words before it, and
/// each place on the system's find colour with black letters, as Safari marks them, in light and dark.
func foundText(_ text: String, _ q: String) -> AttributedString {
    // Where the list is narrowest a row's two lines hold about 60 letters, or 30 Chinese signs; what follows 400 is never seen.
    let inSight = 28, lead = 14, most = 400
    guard let first = text.localizedStandardRange(of: q) else { return AttributedString(text) }
    var part = text.prefix(most), mark = ""
    if let near = text.index(text.startIndex, offsetBy: inSight, limitedBy: text.endIndex), near < first.lowerBound {
        var cut = text.index(first.lowerBound, offsetBy: -lead)
        // At the beginning of a word, unless one word fills all of it (an address).
        if let space = text[cut..<first.lowerBound].firstIndex(where: \.isWhitespace) { cut = text.index(after: space) }
        part = text[cut...].prefix(most); mark = "…"
    }
    let line = mark + String(part.map { $0.isNewline ? " " : $0 })
    var out = AttributedString(line)
    for hit in foundPlaces(q, in: line) {
        guard let from = AttributedString.Index(hit.lowerBound, within: out), let to = AttributedString.Index(hit.upperBound, within: out) else { continue }
        out[from..<to].backgroundColor = Color(nsColor: .findHighlightColor)
        out[from..<to].foregroundColor = .black
    }
    return out
}

/// The same marks in the open text, brought to the first of them. TextEditor has no way of its own to colour a part of its text, so
/// they are drawn over it (rendering attributes): the text itself is not touched, and what is copied or edited carries none.
struct FoundMarks: NSViewRepresentable {
    let query: String, text: String
    @MainActor final class Shown { var query = "", marked = false, turn = 0 }
    func makeCoordinator() -> Shown { Shown() }
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ v: NSView, context: Context) { let shown = context.coordinator; shown.turn += 1; mark(v, shown, shown.turn, tries: 10) }

    // The editor takes its text a moment after the view does.
    private func mark(_ v: NSView, _ shown: Shown, _ turn: Int, tries: Int) {
        guard shown.marked || !query.isEmpty else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + (tries == 10 ? 0 : 0.03)) {
            guard shown.turn == turn else { return }
            guard let t = v.window?.contentView.flatMap(Self.editor), t.string == text else {
                if tries > 0 { mark(v, shown, turn, tries: tries - 1) }
                return
            }
            let places = foundPlaces(query, in: text).map { NSRange($0, in: text) }, all = NSRange(location: 0, length: (text as NSString).length)
            // Asked for in this order: the older layout manager's name alone would turn the editor back to it.
            if let l = t.textLayoutManager, let c = l.textContentManager {
                func range(_ r: NSRange) -> NSTextRange? {
                    guard let from = c.location(c.documentRange.location, offsetBy: r.location) else { return nil }
                    return NSTextRange(location: from, end: c.location(from, offsetBy: r.length))
                }
                if shown.marked { l.removeRenderingAttribute(.backgroundColor, for: c.documentRange); l.removeRenderingAttribute(.foregroundColor, for: c.documentRange) }
                for r in places.compactMap(range) {
                    l.addRenderingAttribute(.backgroundColor, value: NSColor.findHighlightColor, for: r)
                    l.addRenderingAttribute(.foregroundColor, value: NSColor.black, for: r)
                }
            } else if let l = t.layoutManager {
                l.removeTemporaryAttribute(.backgroundColor, forCharacterRange: all); l.removeTemporaryAttribute(.foregroundColor, forCharacterRange: all)
                for r in places { l.addTemporaryAttributes([.backgroundColor: NSColor.findHighlightColor, .foregroundColor: NSColor.black], forCharacterRange: r) }
            }
            t.needsDisplay = true
            // Not at every letter typed into the text: only when something else is looked for.
            if shown.query != query, let first = places.first { t.scrollRangeToVisible(first) }
            if !text.isEmpty { shown.query = query }   // empty, it has not been given its text yet
            shown.marked = !places.isEmpty
        }
    }
    private static func editor(_ v: NSView) -> NSTextView? {
        if let t = v as? NSTextView, !t.isFieldEditor { return t }
        for s in v.subviews { if let t = editor(s) { return t } }
        return nil
    }
}

// The open recording: its text, which can be changed in place, and its audio.
struct Detail: View {
    @ObservedObject var r: Recording
    var query = ""
    var trash = false
    var recover: () -> Void = {}
    @EnvironmentObject var shelf: Shelf
    @State private var draft = ""
    @StateObject private var player = Player()
    var body: some View {
        VStack(spacing: 0) {
            if trash {
                // Recently Deleted: read only, as there; one button brings it back.
                HStack {
                    Text(when(r.created ?? Date()) + " · " + String(format: L("%@ left"), daysLeft(r))).font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button(L("Recover"), action: recover)
                }
                .padding(.horizontal, 18).padding(.top, 12)
            }
            TextEditor(text: $draft)
                .accessibilityLabel(L("Text"))
                .disabled(trash)
                .font(.title3)
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 14).padding(.top, 10)
                .background(FoundMarks(query: query, text: draft))
                .onAppear { draft = r.text ?? "" }
                .onChange(of: draft) { t in History.shared.edit(r, text: t) }
                .onReceive(r.objectWillChange) { _ in DispatchQueue.main.async { if (r.text ?? "") != draft { draft = r.text ?? "" } } }
            Divider()
            if let u = r.audioURL {
                PlayerBar(player: player, model: modelTitle(r.model)).onAppear { player.load(u) }
            } else {
                Text("The audio of this recording is not on this Mac.").font(.caption).foregroundStyle(.secondary).padding(14)
            }
        }
        .onDisappear { player.stop() }
        .onReceive(shelf.$phase) { if $0 == .recording { player.pause() } }   // or the old recording is heard in the new one
    }
}

func modelTitle(_ id: String?) -> String { models.first { $0.id == id }?.title ?? (id ?? "") }

final class Player: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published var playing = false
    @Published var time: Double = 0
    @Published var duration: Double = 0
    private var p: AVAudioPlayer?
    private var timer: Timer?

    func load(_ u: URL) {
        p = try? AVAudioPlayer(contentsOf: u); p?.delegate = self; p?.prepareToPlay()
        duration = p?.duration ?? 0; time = 0
    }
    func toggle() {
        guard let p else { return }
        if p.isPlaying { p.pause(); playing = false; timer?.invalidate() }
        else {
            guard p.play() else { return }
            playing = true
            timer?.invalidate()
            timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in self?.time = self?.p?.currentTime ?? 0 }
        }
    }
    func pause() { if playing { toggle() } }
    func seek(_ t: Double) { p?.currentTime = max(0, min(duration, t)); time = p?.currentTime ?? 0 }
    func stop() { p?.stop(); playing = false; timer?.invalidate() }
    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async { self.playing = false; self.timer?.invalidate(); self.time = 0 }
    }
}

struct PlayerBar: View {
    @ObservedObject var player: Player
    let model: String
    var body: some View {
        VStack(spacing: 6) {
            Slider(value: Binding(get: { player.time }, set: { player.seek($0) }), in: 0...max(player.duration, 0.01))
                .controlSize(.small).accessibilityLabel(L("Position")).accessibilityValue(length(player.time))
            HStack {
                Text(length(player.time)).monospacedDigit()
                Spacer()
                Text("-" + length(max(0, player.duration - player.time))).monospacedDigit()
            }
            .font(.caption).foregroundStyle(.secondary)
            ZStack {
                HStack(spacing: 26) {
                    Button { player.seek(player.time - 15) } label: { Image(systemName: "gobackward.15") }
                        .help(L("Back 15 Seconds")).accessibilityLabel(L("Back 15 Seconds"))
                    Button { player.toggle() } label: { Image(systemName: player.playing ? "pause.fill" : "play.fill").font(.title2) }
                        .keyboardShortcut(.space, modifiers: [])
                        .help(L(player.playing ? "Pause" : "Play")).accessibilityLabel(L(player.playing ? "Pause" : "Play"))
                    Button { player.seek(player.time + 15) } label: { Image(systemName: "goforward.15") }
                        .help(L("Forward 15 Seconds")).accessibilityLabel(L("Forward 15 Seconds"))
                }
                .buttonStyle(.borderless).font(.title3)
                HStack { Text(model).font(.caption).foregroundStyle(.secondary); Spacer() }
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 12)
    }
}

// Under the list: Apple's record control. While recording, the running wave, the time in hundredths and Stop; a ✕ to
// cancel (to Recently Deleted, as the Cancel Recording key); while the text is made, the wave greys and a spinner turns.
struct RecordBar: View {
    @EnvironmentObject var shelf: Shelf
    @Environment(\.accessibilityReduceMotion) private var still
    var body: some View {
        VStack(spacing: 8) {
            if shelf.phase != .idle {
                HStack {
                    Button { shelf.cancel() } label: { Image(systemName: "xmark.circle.fill").font(.title3) }
                        .buttonStyle(.borderless).foregroundStyle(.secondary)
                        .disabled(shelf.phase != .recording).help(L("Cancel Recording"))
                        .accessibilityLabel(L("Cancel Recording"))
                    Spacer()
                    Clock(started: shelf.started, stopped: shelf.stopped)
                    Spacer()
                    Image(systemName: "xmark.circle.fill").font(.title3).hidden()
                }
                Wave(started: shelf.started, stopped: shelf.stopped).frame(height: 36).accessibilityHidden(true)
            }
            Button { shelf.record() } label: { Ring(phase: shelf.phase) }
                .buttonStyle(.plain)
                .accessibilityLabel(L(shelf.phase == .recording ? "Stop Recording" : shelf.phase == .transcribing ? "Transcribing…" : "Record"))
                .disabled(shelf.phase == .transcribing)
                .help(shelf.phase == .recording ? L("Stop Recording") : L("Record") + " " + shelf.hotKey())
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .animation(still ? nil : .easeInOut(duration: 0.25), value: shelf.phase)
    }
}

struct Ring: View {
    let phase: Shelf.Phase
    var body: some View {
        ZStack {
            Circle().strokeBorder(Color(nsColor: .tertiaryLabelColor), lineWidth: 3)
            if phase == .transcribing { ProgressView().controlSize(.small) }
            else {
                RoundedRectangle(cornerRadius: phase == .recording ? 4 : 17, style: .continuous)
                    .fill(Color(nsColor: .systemRed))
                    .frame(width: phase == .recording ? 16 : 34, height: phase == .recording ? 16 : 34)
            }
        }
        .frame(width: 44, height: 44)
        .contentShape(Circle())
    }
}

struct Clock: View {
    let started: Date, stopped: Date?
    var body: some View {
        TimelineView(.animation(minimumInterval: 0.01, paused: stopped != nil)) { t in
            let cs = Int(max(0, (stopped ?? t.date).timeIntervalSince(started)) * 100)
            let sep = Locale.current.decimalSeparator ?? "."
            Text(String(format: "%02d:%02d\(sep)%02d", cs / 6000, cs / 100 % 60, cs % 100))
                .font(.system(size: 20, weight: .light).monospacedDigit())
                .accessibilityAddTraits(.updatesFrequently)
        }
    }
}

// The recording so far, newest at the right edge, 50 ms a bar; red while recording, grey once stopped.
struct Wave: View {
    @ObservedObject private var meter = Meter.shared
    let started: Date, stopped: Date?
    var body: some View {
        let levels = meter.wave
        TimelineView(.animation(minimumInterval: nil, paused: stopped != nil)) { t in
            Canvas { ctx, size in
                let elapsed = (stopped ?? t.date).timeIntervalSince(started)
                let pitch: CGFloat = 4, bar: CGFloat = 2, perSecond = pitch * 20
                let color = stopped == nil ? Color(nsColor: .systemRed) : Color(nsColor: .tertiaryLabelColor)
                let first = max(0, levels.count - Int(size.width / pitch) - 2)
                for i in first..<levels.count {
                    let x = size.width - CGFloat(elapsed - Double(i) * 0.05) * perSecond
                    guard x > -bar else { continue }
                    let h = max(bar, CGFloat(levels[i]) * size.height)
                    ctx.fill(Path(roundedRect: CGRect(x: x, y: (size.height - h) / 2, width: bar, height: h), cornerRadius: 1), with: .color(color))
                }
            }
        }
    }
}

// The folders laid over the list: the window's own sidebar material, as Voice Memos' layer.
struct SidebarMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView(); v.material = .sidebar; v.blendingMode = .withinWindow; v.state = .followsWindowActiveState
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

struct NoListBackground: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 14, *) { content.scrollContentBackground(.hidden) } else { content }
    }
}

struct SearchInToolbar: ViewModifier {
    @Binding var text: String
    func body(content: Content) -> some View {
        if #available(macOS 14, *) { content.searchable(text: $text, placement: .toolbar, prompt: Text(L("Search Recordings"))) }
        else { content }
    }
}

// The empty states, as the system's own (ContentUnavailableView is macOS 14+).
struct Empty<Extra: View>: View {
    let symbol: String, title: String, text: String
    var extra: Extra
    init(symbol: String, title: String, text: String, @ViewBuilder extra: () -> Extra = { EmptyView() }) {
        self.symbol = symbol; self.title = title; self.text = text; self.extra = extra()
    }
    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: symbol).font(.system(size: 30)).foregroundStyle(.tertiary).padding(.bottom, 4).accessibilityHidden(true)
            Text(L(title)).font(.headline)
            if !text.isEmpty { Text(L(text)).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center) }
            extra
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// «29 дней» in Recently Deleted: the system's own words and plural forms.
@MainActor func daysLeft(_ r: Recording) -> String {
    let f = DateComponentsFormatter(); f.allowedUnits = [.day]; f.unitsStyle = .full
    return f.string(from: DateComponents(day: History.daysLeft(r))) ?? ""
}

// «0:08», as Voice Memos writes a length.
func length(_ s: Double) -> String {
    s < 3600 ? String(format: "%d:%02d", Int(s) / 60, Int(s) % 60) : String(format: "%d:%02d:%02d", Int(s) / 3600, Int(s) / 60 % 60, Int(s) % 60)
}

// «14:52» today, «Yesterday», then a date: Voice Memos' way, in the person's language.
func when(_ d: Date) -> String {
    let f = DateFormatter()
    if Calendar.current.isDateInToday(d) { f.timeStyle = .short; return f.string(from: d) }
    f.dateStyle = .medium; f.doesRelativeDateFormatting = true
    return f.string(from: d)
}
