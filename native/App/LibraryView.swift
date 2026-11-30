import SwiftUI
import UniformTypeIdentifiers

/// Folders down the side, notebooks as cards: the standard iPad split view.
struct LibraryView: View {
    @EnvironmentObject private var store: Store
    @State private var selection: String? = "all"          // "all", or a folder's id
    @State private var query = ""
    @StateObject private var work = Workspace()
    @ObservedObject private var notice = Notice.shared
    @AppStorage("sort") private var sort = "edited"
    @AppStorage("theme") private var theme = ""
    @Environment(\.colorScheme) private var scheme
    @State private var kind = "all"                       // all, notebook, import
    @State private var showNew = false
    @State private var importing = false
    @State private var busy: String?
    @State private var message: String?

    // rename / delete
    @State private var renameTarget: Rename?
    @State private var renameText = ""
    @State private var deleteNotebook: NotebookInfo?
    @State private var deleteFolder: Folder?
    @State private var newFolderAsk = false
    @State private var newFolderName = ""

    struct Rename: Identifiable {
        let id: String
        let isFolder: Bool
    }

    private var currentFolder: String? { ["all", "recordings", "bin"].contains(selection ?? "all") ? nil : selection }

    private var shown: [NotebookInfo] {
        (selection == "bin" ? store.binned : store.kept)
            .filter { selection == "all" || selection == "bin" || selection == nil || $0.folderID == selection }
            .filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }
            .filter { kind == "all" || ($0.imported == true) == (kind == "import") }
            .sorted { sort == "name" ? $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending : $0.updatedAt > $1.updatedAt }
    }

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            detail
        }
        .fullScreenCover(isPresented: $work.showing) {
            WorkspaceView(work: work).preferredColorScheme(theme == "dark" ? .dark : theme == "light" ? .light : nil)
        }
        .preferredColorScheme(theme == "dark" ? .dark : theme == "light" ? .light : nil)
        .onAppear { work.restore(store) }
        .onChange(of: notice.text) { _, t in if let t, !work.showing { message = t; notice.text = nil } }
        .sheet(isPresented: $showNew) {
            NewNotebookSheet { name, paper, pages in
                if let info = store.create(name: name, paper: paper, pages: pages, folder: currentFolder) { work.show(info) }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.pdf, .json, UTType(filenameExtension: "enginote") ?? .data], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { Task { for u in urls { await handle(u, open: urls.count == 1) } } }
        }
        .onOpenURL { url in Task { await handle(url) } }
        .task {
            // the simulator check starts the app with -selftest: open a fresh notebook, to prove the editor stands up
            if CommandLine.arguments.contains("-selftest"), store.notebooks.isEmpty {
                if let info = store.create(name: "Self test", paper: Paper(), pages: 2, folder: nil) { work.show(info) }
            }
        }
        .alert("Rename", isPresented: Binding(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } })) {
            TextField("Name", text: $renameText)
            Button("Cancel", role: .cancel) {}
            Button("Rename") {
                let name = renameText.trimmingCharacters(in: .whitespaces)
                if let t = renameTarget, !name.isEmpty {
                    if t.isFolder { store.renameFolder(t.id, to: name) } else { store.rename(t.id, to: name) }
                }
            }
        }
        .alert("New folder", isPresented: $newFolderAsk) {
            TextField("Name", text: $newFolderName)
            Button("Cancel", role: .cancel) {}
            Button("Create") {
                let name = newFolderName.trimmingCharacters(in: .whitespaces)
                if !name.isEmpty { selection = store.addFolder(name: name).id }
            }
        }
        .confirmationDialog("Delete this notebook for good?", isPresented: Binding(get: { deleteNotebook != nil }, set: { if !$0 { deleteNotebook = nil } }), titleVisibility: .visible) {
            Button("Delete \(deleteNotebook?.name ?? "")", role: .destructive) { if let n = deleteNotebook { work.close(n.id); store.delete(n.id) } }
        } message: { Text("This cannot be undone.") }
        .confirmationDialog("Delete this folder?", isPresented: Binding(get: { deleteFolder != nil }, set: { if !$0 { deleteFolder = nil } }), titleVisibility: .visible) {
            Button("Delete \(deleteFolder?.name ?? "")", role: .destructive) {
                if let f = deleteFolder {
                    if selection == f.id { selection = "all" }
                    store.deleteFolder(f.id)
                }
            }
        } message: { Text("The notebooks inside are kept.") }
        .alert("EngiNote", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK") {}
        } message: { Text(message ?? "") }
        .overlay {
            if let busy {
                ZStack {
                    Color.black.opacity(0.35).ignoresSafeArea()
                    VStack(spacing: 12) {
                        ProgressView()
                        Text(busy).font(.callout).multilineTextAlignment(.center)
                    }
                    .padding(24)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
            }
        }
    }

    // MARK: sidebar

    private var sidebar: some View {
        // Each row is a link carrying its place's name: that is what a tap selects.
        List(selection: $selection) {
            NavigationLink(value: "all") { Label("All notebooks", systemImage: "books.vertical") }
            NavigationLink(value: "recordings") { Label("Recordings", systemImage: "video") }
            // (the count is part of the row: .badge on the link took the row's value away, and a tap selected nothing)
            NavigationLink(value: "bin") {
                HStack {
                    Label("Recently Deleted", systemImage: "trash")
                    Spacer()
                    if !store.binned.isEmpty { Text("\(store.binned.count)").foregroundStyle(.secondary).monospacedDigit() }
                }
            }
            Section("Folders") {
                ForEach(store.folders) { f in
                    NavigationLink(value: f.id) { Label(f.name, systemImage: "folder") }
                        .contextMenu {
                            Button { renameText = f.name; renameTarget = Rename(id: f.id, isFolder: true) } label: { Label("Rename", systemImage: "pencil") }
                            Button(role: .destructive) { deleteFolder = f } label: { Label("Delete", systemImage: "trash") }
                        }
                        .dropDestination(for: String.self) { ids, _ in
                            for id in ids { store.move(id, to: f.id) }
                            return true
                        }
                }
            }
        }
        .navigationTitle("EngiNote")
        .toolbar {
            ToolbarItemGroup(placement: .bottomBar) {
                Button { newFolderName = ""; newFolderAsk = true } label: { Label("New folder", systemImage: "folder.badge.plus") }
                Menu {
                    Button("Save a backup file") {
                        if let url = store.backupFile() { UIApplication.share([url]) } else { message = "The backup could not be made." }
                    }
                    Button("Restore from a file") { importing = true }
                } label: { Label("Backup", systemImage: "externaldrive") }
                Button { theme = scheme == .dark ? "light" : "dark" } label: { Label("Light or dark", systemImage: "circle.lefthalf.filled") }
            }
        }
    }

    // MARK: notebooks

    private var detail: some View {
        let title = selection == "bin" ? "Recently Deleted" : selection == "all" || selection == nil ? "All notebooks" : (store.folders.first { $0.id == selection }?.name ?? "Folder")
        return Group {
            if selection == "recordings" {
                RecordingsView()
            } else if shown.isEmpty && !query.isEmpty {
                ContentUnavailableView("No matches", systemImage: "magnifyingglass", description: Text("Try another name."))
            } else if shown.isEmpty && selection == "bin" {
                ContentUnavailableView("Nothing here", systemImage: "trash", description: Text("A notebook you delete waits here for \(Int(Store.keepDays)) days."))
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 190, maximum: 260), spacing: 28, alignment: .top)], spacing: 32) {
                        if selection != "bin" { createTile }
                        ForEach(shown) { info in card(info).transition(.scale(scale: 0.85).combined(with: .opacity)) }
                    }
                    .padding(28)
                    .animation(.spring(duration: 0.4, bounce: 0.15), value: shown.map(\.id))
                }
            }
        }
        .navigationTitle(selection == "recordings" ? "Recordings" : title)
        .searchable(text: $query, prompt: "Search")
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if selection != "recordings" {
                    Picker("Show", selection: $kind) {
                        Text("All").tag("all")
                        Text("Notebooks").tag("notebook")
                        Text("Imported").tag("import")
                    }
                    .pickerStyle(.segmented).frame(width: 280)
                    Menu {
                        Picker("Order", selection: $sort) {
                            Text("Last edited").tag("edited")
                            Text("Name").tag("name")
                        }
                    } label: { Image(systemName: "arrow.up.arrow.down") }
                }
                Menu {
                    Button { showNew = true } label: { Label("New notebook", systemImage: "square.and.pencil") }
                    Button { importing = true } label: { Label("Import PDF or backup", systemImage: "square.and.arrow.down") }
                } label: { Image(systemName: "plus") }
            }
        }
    }

    /// The first card: a new notebook.
    private var createTile: some View {
        Button { showNew = true } label: {
            VStack(spacing: 10) {
                Image(systemName: "plus").font(.system(size: 34, weight: .light))
                Text("Create").font(.headline)
            }
            .frame(maxWidth: .infinity).frame(height: 250)
            .background(RoundedRectangle(cornerRadius: 10).strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [7, 6])).foregroundStyle(.secondary))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("New notebook")
    }

    private func card(_ info: NotebookInfo) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Thumb(info: info)
                .frame(height: 250)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.gray.opacity(0.3), lineWidth: 1))
                .shadow(color: .black.opacity(0.12), radius: 6, y: 3)
            Text(info.name).font(.headline).lineLimit(1)
            Text(info.updatedAt, style: .date).font(.caption).foregroundStyle(.secondary)
        }
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 10))
        .onTapGesture {
            if info.deleted == nil { work.show(info) } else { message = "This notebook is in Recently Deleted. Press and hold it to restore it." }
        }
        .accessibilityAddTraits(.isButton)
        .draggable(info.id)
        .contextMenu {
            if info.deleted == nil {
                Button { work.show(info) } label: { Label("Open", systemImage: "book") }
                Button { renameText = info.name; renameTarget = Rename(id: info.id, isFolder: false) } label: { Label("Rename", systemImage: "pencil") }
                Button { store.duplicate(info.id) } label: { Label("Duplicate", systemImage: "plus.square.on.square") }
                Menu {
                    Button("No folder") { store.move(info.id, to: nil) }
                    ForEach(store.folders) { f in Button(f.name) { store.move(info.id, to: f.id) } }
                } label: { Label("Move to", systemImage: "folder") }
                Button(role: .destructive) { work.close(info.id); store.trash(info.id) } label: { Label("Delete", systemImage: "trash") }
            } else {
                Button { store.recover(info.id) } label: { Label("Restore", systemImage: "arrow.uturn.backward") }
                Button(role: .destructive) { deleteNotebook = info } label: { Label("Delete for good", systemImage: "trash") }
            }
        }
    }

    // MARK: importing

    private func handle(_ url: URL, open: Bool = true) async {
        let kind = url.pathExtension.lowercased()
        if kind == "enginote" {
            busy = "Restoring…"
            await Task.yield()
            message = store.restore(from: url)
            busy = nil
            return
        }
        if kind == "pdf" {
            busy = "Importing…"
            await Task.yield()
            let info = store.importPDF(at: url, folder: currentFolder)
            busy = nil
            if let info { if open { work.show(info) } } else {
                message = "\(url.lastPathComponent) could not be opened. It may be damaged, or locked with a password."
            }
            return
        }
        guard kind == "json" else {
            message = "Only PDF files and EngiNote backups can be opened."
            return
        }
        busy = "Reading the backup…"
        defer { busy = nil }
        do {
            message = try await BackupImport.run(url: url, store: store) { busy = $0 }
        } catch {
            message = "That file could not be read: \(error.localizedDescription)"
        }
    }
}

/// Paper choices for a new notebook.
struct NewNotebookSheet: View {
    let onCreate: (String, Paper, Int) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = "Untitled"
    @State private var paper = Paper()
    @State private var pages = 1

    private let colours: [(String, String, String)] = [
        ("White", "#ffffff", "#c8ccd6"),
        ("Cream", "#fbf2d8", "#d9cfa8"),
        ("Black", "#111111", "#44444c"),
    ]

    var body: some View {
        NavigationStack {
            Form {
                Section { TextField("Name", text: $name) }
                Section("Paper") {
                    Picker("Size", selection: $paper.size) {
                        ForEach(Paper.sizes, id: \.self) { Text($0).tag($0) }
                    }
                    Picker("Direction", selection: $paper.horizontal) {
                        Text("Portrait").tag(false)
                        Text("Landscape").tag(true)
                    }
                    .pickerStyle(.segmented)
                    Picker("Template", selection: $paper.template) {
                        ForEach(Paper.templates, id: \.self) { Text($0.capitalized).tag($0) }
                    }
                    Picker("Colour", selection: Binding(get: { paper.color }, set: { c in
                        paper.color = c
                        paper.line = colours.first { $0.1 == c }?.2 ?? paper.line
                    })) {
                        ForEach(colours, id: \.1) { Text($0.0).tag($0.1) }
                    }
                    Stepper("Line spacing: \(paper.spacing)", value: $paper.spacing, in: 1...8)
                    Stepper("Pages: \(pages)", value: $pages, in: 1...100)
                }
                Section {
                    Image(uiImage: preview)
                        .resizable().scaledToFit().frame(maxHeight: 220)
                        .frame(maxWidth: .infinity)
                }
            }
            .navigationTitle("New notebook")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        let n = name.trimmingCharacters(in: .whitespaces)
                        onCreate(n.isEmpty ? "Untitled" : n, paper, pages)
                        dismiss()
                    }
                }
            }
        }
    }

    private var preview: UIImage {
        let size = CGSize(width: 300, height: 300 * paper.pageHeight / Paper.width)
        return UIGraphicsImageRenderer(size: size).image { ctx in
            // drawn at the real width and shrunk, so the line spacing looks as it will on the page
            ctx.cgContext.scaleBy(x: size.width / Paper.width, y: size.width / Paper.width)
            PaperPDF.draw(paper, template: paper.template, color: paper.color,
                          in: CGRect(x: 0, y: 0, width: Paper.width, height: paper.pageHeight), ctx.cgContext)
        }
    }
}
