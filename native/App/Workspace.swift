import PDFKit
import SwiftUI

/// The notes that are open, as tabs (up to five), and which is in front. Remembered between launches.
@MainActor
final class Workspace: ObservableObject {
    static let most = 5
    @Published var open: [EditorModel] = []
    @Published var frontID: String?
    @Published var showing = false
    var store: Store!

    var front: EditorModel? { open.first { $0.id == frontID } ?? open.last }

    func show(_ info: NotebookInfo) {
        if !open.contains(where: { $0.id == info.id }) {
            if open.count >= Workspace.most, let oldest = open.first(where: { $0.id != frontID }) {
                Notice.shared.say("Five notes are open: “\(oldest.info.name)” was closed.")
                close(oldest.id)
            }
            open.append(EditorModel(info: info, store: store))
        }
        frontID = info.id
        showing = true
        remember()
    }

    func bring(_ id: String) {
        let was = front
        was?.saveNow()
        frontID = id
        // the same tool stays in the hand from one note to the next
        if let was, let now = front, was !== now {
            now.tool = was.tool
            now.refreshTools()
        }
        remember()
    }

    func close(_ id: String) {
        guard let i = open.firstIndex(where: { $0.id == id }) else { return }
        open[i].saveNow()
        open.remove(at: i)
        if frontID == id { frontID = open.last?.id }
        if open.isEmpty { showing = false }
        remember()
    }

    /// Back to the library; the tabs wait there.
    func toLibrary() {
        open.forEach { $0.saveNow() }
        showing = false
        remember()
    }

    func remember() {
        UserDefaults.standard.set(["ids": open.map(\.id), "front": frontID ?? "", "showing": showing], forKey: "session")
    }

    /// Opening the app goes back to where it was left: the open tabs, and the note in front if one was.
    func restore(_ store: Store) {
        guard self.store == nil else { return }
        self.store = store
        guard let s = UserDefaults.standard.dictionary(forKey: "session"), let ids = s["ids"] as? [String] else { return }
        open = ids.prefix(Workspace.most).compactMap { id in store.kept.first { $0.id == id }.map { EditorModel(info: $0, store: store) } }
        frontID = (s["front"] as? String).flatMap { f in open.contains { $0.id == f } ? f : nil } ?? open.last?.id
        showing = (s["showing"] as? Bool ?? false) && !open.isEmpty
    }
}

/// Holds an open note's own PDF view, which lives as long as its tab: the place, the zoom and undo stay with it.
struct PDFHost: UIViewRepresentable {
    let model: EditorModel

    func makeUIView(context: Context) -> UIView {
        let box = UIView()
        let v = model.view
        v.removeFromSuperview()
        v.frame = box.bounds
        v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        box.addSubview(v)
        return box
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}

/// The in-app browser over the note (the web-based app's BrowserPane). It is kept, so closing and opening finds the site where it was left.
struct BrowserHost: UIViewRepresentable {
    static let pane = BrowserPane(frame: .zero)
    let close: () -> Void

    final class Box: UIView {
        override func layoutSubviews() {
            super.layoutSubviews()
            BrowserHost.pane.open(at: bounds, held: false)
        }
    }

    func makeUIView(context: Context) -> Box {
        let box = Box()
        let pane = BrowserHost.pane
        pane.removeFromSuperview()
        pane.onClose = close
        pane.presenter = UIApplication.top
        box.addSubview(pane)
        return box
    }

    func updateUIView(_ uiView: Box, context: Context) {}
    static func dismantleUIView(_ uiView: Box, coordinator: ()) { pane.close() }
}

/// The editor: the open note with the tray, the tabs, the panes that float over it, and the recording bar.
struct WorkspaceView: View {
    @ObservedObject var work: Workspace
    @StateObject private var chrome = Chrome()
    @ObservedObject private var rec = Recording.shared
    @ObservedObject private var notice = Notice.shared
    @AppStorage("recMin") private var recSmall = false
    @Environment(\.scenePhase) private var phase

    var body: some View {
        GeometryReader { geo in
            let band = max(0, (geo.size.height - geo.size.width * 9 / 16) / 2)   // the black band above and below the 16:9 window
            ZStack {
                (chrome.wide ? Color.black : Color(uiColor: .systemGray6)).ignoresSafeArea()
                if let model = work.front {
                    NoteScreen(model: model, work: work, chrome: chrome, top: chrome.wide ? 0 : geo.safeAreaInsets.top, narrow: geo.size.width < 1000)
                        .frame(width: geo.size.width, height: chrome.wide ? min(geo.size.height, geo.size.width * 9 / 16) : geo.size.height)
                        .clipped()
                }
                VStack {
                    Spacer()
                    RecBar().padding(.bottom, chrome.wide ? max(6, (band - 52) / 2) : 14)
                }
                .padding(.horizontal, 14)
                .frame(maxWidth: .infinity, alignment: recSmall ? .leading : .center)
                if rec.state == .counting {
                    Text("\(rec.count)").font(.system(size: 180, weight: .bold, design: .rounded)).foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.6), radius: 20).allowsHitTesting(false)
                }
                if rec.asking { Precheck().transition(.scale(scale: 0.92).combined(with: .opacity)) }
                if let model = work.front { PaletteLayer(model: model) }
                if let busy = chrome.busy {
                    ZStack {
                        Color.black.opacity(0.35)
                        VStack(spacing: 12) { ProgressView(); Text(busy).font(.callout).monospacedDigit() }
                            .padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
                    }
                    .transition(.opacity)
                }
                if let text = notice.text {
                    VStack {
                        Spacer()
                        Text(text).font(.callout).multilineTextAlignment(.center)
                            .padding(.horizontal, 18).padding(.vertical, 11)
                            .glass()
                            .padding(.bottom, 80).padding(.horizontal, 40)
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: notice.text)
            .animation(.spring(duration: 0.3, bounce: 0.2), value: rec.asking)
            .animation(.easeInOut(duration: 0.2), value: chrome.busy == nil)
        }
        .ignoresSafeArea()
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .onChange(of: phase) { _, p in
            if p != .active { work.open.forEach { $0.saveNow() } }
            rec.away(p != .active)
        }
        .onChange(of: work.frontID, initial: true) { _, _ in
            rec.title = work.front?.info.name ?? ""
            chrome.search = false
        }
        .onDisappear { if chrome.wide { chrome.setWide(false) } }
        .task { await SelfTest.run(work, chrome) }
    }
}

/// The note in front with everything round it. A view of its own, watching the note: the lasso's bar, the page
/// number and the undo buttons follow what happens in it.
private struct NoteScreen: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var work: Workspace
    @ObservedObject var chrome: Chrome
    let top: CGFloat
    let narrow: Bool
    @AppStorage("noteTabs") private var tabsOn = true
    @AppStorage("quickBar") private var quickBar = true

    var body: some View {
        VStack(spacing: 6) {
            if !chrome.full, !chrome.toolsOff {
                TopBar(model: model, chrome: chrome, narrow: narrow, back: work.toLibrary)
                    .padding(.horizontal, 10).padding(.top, top + 8)
            }
            if tabsOn, !chrome.wide, !chrome.toolsOff, !work.open.isEmpty {
                TabStrip(work: work).padding(.horizontal, 10).padding(.top, chrome.full ? top + 8 : 0)
            }
            // under the tabs: the words being looked for; else (upright) the zoom, and the pen's sizes and colours
            if chrome.search {
                FindBar(model: model) { chrome.search = false; model.endSearch() }
                    .padding(.top, chrome.toolsOff || chrome.full ? top + 8 : 0)
                    .transition(.move(edge: .top).combined(with: .opacity))
            } else if !chrome.wide, !chrome.toolsOff, !chrome.full, !chrome.browser, quickBar || narrow {
                HStack(spacing: 8) {
                    if narrow { ZoomStrip(model: model).scaleEffect(0.8).frame(width: 210, height: 44) }
                    Spacer(minLength: 0)
                    if quickBar { QuickBar(model: model) }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
            ZStack {
                PDFHost(model: model).id(model.id).transition(.opacity)
                if chrome.browser { BrowserHost { chrome.browser = false }.transition(.move(edge: .bottom).combined(with: .opacity)) }
                if chrome.pages {
                    PagesPanel(model: model).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                        .transition(.move(edge: .leading).combined(with: .opacity))
                }
                if !chrome.wide, !chrome.pages, model.pageCount > 1 {
                    Button { withAnimation(.spring(duration: 0.3)) { chrome.pages = true } } label: {
                        Text("\(model.pageIndex + 1) / \(model.pageCount)").font(.caption.weight(.semibold).monospacedDigit())
                            .padding(.horizontal, 12).frame(height: 30).glass()
                    }
                    .tint(.primary)
                    .padding(.leading, 14).padding(.bottom, 76)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .accessibilityLabel("Page \(model.pageIndex + 1) of \(model.pageCount). Shows the pages")
                }
                if chrome.full, !chrome.toolsOff {
                    Tray(model: model, chrome: chrome, vertical: true)
                        .frame(width: 56).glass(RoundedRectangle(cornerRadius: 28))
                        .padding(.vertical, 50).padding(.trailing, 10)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
                if model.hasSelection {
                    LassoBar(model: model).padding(.bottom, 84).frame(maxHeight: .infinity, alignment: .bottom)
                        .transition(.scale(scale: 0.85).combined(with: .opacity))
                }
                if chrome.calc { CalcPane(open: $chrome.calc) }
                // the small arrow that puts the tools away, and brings them back
                Button { withAnimation(.spring(duration: 0.3)) { chrome.toolsOff.toggle() } } label: {
                    Image(systemName: chrome.toolsOff ? "chevron.down" : "chevron.up").font(.system(size: 13, weight: .bold))
                        .frame(width: 34, height: 22).glass()
                }
                .tint(.primary)
                .padding(.trailing, chrome.full && !chrome.toolsOff ? 80 : 12).padding(.top, chrome.toolsOff ? top + 6 : 2)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .accessibilityLabel(chrome.toolsOff ? "Show the tools" : "Put the tools away")
            }
            .animation(.spring(duration: 0.32, bounce: 0.18), value: [chrome.search, chrome.browser, chrome.pages, model.hasSelection, chrome.full])
        }
        .animation(.spring(duration: 0.35, bounce: 0.1), value: [chrome.full, chrome.toolsOff, chrome.wide])
        .background(Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.04, green: 0.05, blue: 0.09, alpha: 1) : .systemGray5 }))
    }
}

/// Along the top: back and the note's name, zoom, and the tools in one line that slides sideways.
struct TopBar: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var chrome: Chrome
    let narrow: Bool   // the iPad upright: the name and the zoom give their room to the tools
    let back: () -> Void
    @State private var name = ""

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 2) {
                IconButton(symbol: "chevron.left", label: "Back to library", action: back)
                TextField("Name", text: $name)
                    .font(.callout.weight(.semibold)).frame(width: narrow ? 96 : 190).submitLabel(.done)
                    .onSubmit { model.rename(name); name = model.info.name }
            }
            .tint(.primary)
            .padding(.leading, 6).padding(.trailing, 14).frame(height: 52)
            .glass()
            if !narrow { ZoomStrip(model: model) }
            Tray(model: model, chrome: chrome, vertical: false)
                .frame(height: 52)
                .clipShape(Capsule())
                .glass()
        }
        .onAppear { name = model.info.name }
        .onChange(of: model.id) { _, _ in name = model.info.name }
    }
}

/// The open notes: a bar the tabs share between them, each with a round cross at its left and its name in the middle.
struct TabStrip: View {
    @ObservedObject var work: Workspace

    var body: some View {
        HStack(spacing: 6) {
            ForEach(work.open) { m in
                let front = m.id == work.front?.id
                HStack(spacing: 4) {
                    Button { work.close(m.id) } label: {
                        Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).frame(width: 22, height: 22)
                            .background(Color.primary.opacity(0.12), in: Circle())
                    }
                    .accessibilityLabel("Close \(m.info.name)")
                    Text(m.info.name).font(.callout.weight(front ? .semibold : .regular)).lineLimit(1).frame(maxWidth: .infinity)
                    if Recording.shared.state != .idle, front { Circle().fill(.red).frame(width: 8, height: 8) }
                }
                .padding(.horizontal, 8).frame(height: 34)
                .background(front ? Color.primary.opacity(0.14) : .clear, in: Capsule())
                .contentShape(Capsule())
                .onTapGesture { work.bring(m.id) }
                .contextMenu {
                    Button("Close the other tabs") { work.open.map(\.id).filter { $0 != m.id }.forEach(work.close) }
                }
            }
        }
        .tint(.primary)
        .padding(4)
        .glass()
    }
}

/// The quick palette, where the Pencil was squeezed (kept on the screen). A touch elsewhere puts it away.
struct PaletteLayer: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if let at = model.palette {
                    Color.black.opacity(0.001).onTapGesture { model.palette = nil }
                    let r = Palette.radius + 36
                    Palette(model: model)
                        .position(x: min(max(at.x, r), max(r, geo.size.width - r)), y: min(max(at.y, r), max(r, geo.size.height - r)))
                        .transition(.scale(scale: 0.5).combined(with: .opacity))
                }
            }
            .animation(.spring(duration: 0.3, bounce: 0.3), value: model.palette)
        }
    }
}

/// Words in the PDF: type, and step through where they are.
struct FindBar: View {
    @ObservedObject var model: EditorModel
    let close: () -> Void
    @State private var words = ""
    @FocusState private var typing: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Find in this PDF", text: $words)
                .focused($typing).frame(width: 220).submitLabel(.search).autocorrectionDisabled()
                .onSubmit { model.search(words) }
            Text(model.found.isEmpty ? "None" : "\(model.foundAt + 1) of \(model.found.count)")
                .font(.callout.monospacedDigit()).foregroundStyle(.secondary).frame(minWidth: 70)
            IconButton(symbol: "chevron.up", label: "Previous") { model.step(-1) }
            IconButton(symbol: "chevron.down", label: "Next") { model.step(1) }
            IconButton(symbol: "xmark", label: "Stop finding", action: close)
        }
        .tint(.primary)
        .padding(.leading, 16).padding(.trailing, 6).frame(height: 48)
        .glass()
        .onAppear { typing = true }
    }
}

/// The pages as a column of small pictures: tap to jump, press and drag to reorder, and a menu on each
/// (add, duplicate, its own paper, delete). A PDF with a table of contents shows that too.
struct PagesPanel: View {
    @ObservedObject var model: EditorModel
    @State private var showContents = false
    @State private var doomed: Int?
    private let colours = [("White", "#ffffff"), ("Cream", "#fbf2d8"), ("Black", "#111111")]

    var body: some View {
        VStack(spacing: 4) {
            if !model.contents.isEmpty {
                Picker("Show", selection: $showContents) {
                    Text("Pages").tag(false)
                    Text("Contents").tag(true)
                }
                .pickerStyle(.segmented).padding([.horizontal, .top], 8)
            }
            if showContents { contentsList } else { pageList }
        }
        .frame(width: showContents ? 280 : 170)
        .glass(RoundedRectangle(cornerRadius: 22))
        .padding(.leading, 10).padding(.vertical, 10)
        .confirmationDialog("Delete this page?", isPresented: Binding(get: { doomed != nil }, set: { if !$0 { doomed = nil } }), titleVisibility: .visible) {
            Button("Delete the page and what is on it", role: .destructive) { if let i = doomed { model.deletePage(i) } }
        } message: { Text("This cannot be undone.") }
    }

    private var contentsList: some View {
        List(model.contents) { h in
            Button { model.go(to: h.page) } label: {
                HStack {
                    Text(h.title).font(h.depth == 0 ? .callout.weight(.semibold) : .callout).lineLimit(2)
                    Spacer()
                    Text("\(h.page + 1)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                .padding(.leading, CGFloat(h.depth) * 12)
            }
            .tint(.primary)
            .listRowBackground(Color.clear)
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }

    private var pageList: some View {
        ScrollViewReader { scroll in
        List {
            ForEach(0..<model.pageCount, id: \.self) { i in
                VStack(spacing: 4) {
                    PageThumb(model: model, index: i)
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(i == model.pageIndex ? Color.accentColor : Color.gray.opacity(0.4), lineWidth: i == model.pageIndex ? 3 : 1))
                        .overlay(alignment: .topTrailing) { menu(i) }
                    Text("\(i + 1)").font(.caption).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
                .onTapGesture { model.go(to: i) }
                .id(i)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
            }
            .onMove { from, to in
                guard let f = from.first else { return }
                model.movePage(from: f, to: to > f ? to - 1 : to)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .onAppear { scroll.scrollTo(model.pageIndex, anchor: .center) }
        }
    }

    private func menu(_ i: Int) -> some View {
        Menu {
            Button { model.addPage(after: i) } label: { Label("Add a page after", systemImage: "plus.rectangle.portrait") }
            Button { model.duplicatePage(i) } label: { Label("Duplicate", systemImage: "plus.square.on.square") }
            if model.info.imported != true {   // on an imported PDF this would throw its page away
                Menu("Template") {
                    ForEach(Paper.templates, id: \.self) { t in Button(t.capitalized) { model.restyle(i, template: t) } }
                }
                Menu("Colour") {
                    ForEach(colours, id: \.1) { c in Button(c.0) { model.restyle(i, color: c.1) } }
                }
            }
            Button(role: .destructive) {
                if model.info.imported == true || model.written(i) { doomed = i } else { model.deletePage(i) }
            } label: { Label("Delete", systemImage: "trash") }
            .disabled(model.pageCount < 2)
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 13, weight: .bold)).frame(width: 26, height: 26)
                .background(.regularMaterial, in: Circle()).padding(4)
        }
        .tint(.primary)
    }
}

struct PageThumb: View {
    let model: EditorModel
    let index: Int
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image { Image(uiImage: image).resizable().scaledToFit() } else { Color.white.aspectRatio(0.7, contentMode: .fit) }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .task(id: "\(model.thumbnailKey(index))-\(model.pageIndex == index)") { image = model.thumbnail(index, width: 280) }
    }
}
