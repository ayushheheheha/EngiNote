import Foundation
import PDFKit

/// The library on disk: Documents/Notebooks/index.json, and one folder per notebook holding
/// pages.pdf (the paper or the imported PDF) and ink.plist (one PencilKit drawing per page).
@MainActor
final class Store: ObservableObject {
    @Published private(set) var folders: [Folder] = []
    @Published private(set) var notebooks: [NotebookInfo] = []
    let root: URL

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        root = docs.appendingPathComponent("Notebooks", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: root.appendingPathComponent("index.json")) {
            let dec = JSONDecoder()
            dec.dateDecodingStrategy = .iso8601
            if let idx = try? dec.decode(LibraryIndex.self, from: data) {
                folders = idx.folders
                notebooks = idx.notebooks
            }
        }
        // what has waited its time in Recently Deleted goes for good
        for old in notebooks where old.deleted.map({ Date().timeIntervalSince($0) > Store.keepDays * 86_400 }) == true { delete(old.id) }
    }

    static let keepDays = 30.0
    /// The notebooks of the library, and those waiting in Recently Deleted.
    var kept: [NotebookInfo] { notebooks.filter { $0.deleted == nil } }
    var binned: [NotebookInfo] { notebooks.filter { $0.deleted != nil }.sorted { ($0.deleted ?? .distantPast) > ($1.deleted ?? .distantPast) } }

    func trash(_ id: String) {
        guard let i = notebooks.firstIndex(where: { $0.id == id }) else { return }
        notebooks[i].deleted = Date()
        save()
    }

    func recover(_ id: String) {
        guard let i = notebooks.firstIndex(where: { $0.id == id }) else { return }
        notebooks[i].deleted = nil
        if let f = notebooks[i].folderID, !hasFolder(f) { notebooks[i].folderID = nil }
        save()
    }

    private var indexURL: URL { root.appendingPathComponent("index.json") }
    func dir(_ id: String) -> URL { root.appendingPathComponent(id, isDirectory: true) }
    func pdfURL(_ id: String) -> URL { dir(id).appendingPathComponent("pages.pdf") }
    func inkURL(_ id: String) -> URL { dir(id).appendingPathComponent("ink.plist") }

    private func save() {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        guard let data = try? enc.encode(LibraryIndex(folders: folders, notebooks: notebooks)) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }

    /// A directory name made from an id that came from outside (a backup): letters, digits, - and _ only.
    private func safeID(_ wanted: String?) -> String {
        let clean = String((wanted ?? "").filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }.prefix(80))
        if clean.isEmpty || notebooks.contains(where: { $0.id == clean }) { return UUID().uuidString }
        return clean
    }

    // MARK: folders

    @discardableResult
    func addFolder(name: String, id: String = UUID().uuidString) -> Folder {
        let f = Folder(id: id, name: name, updatedAt: Date())
        folders.append(f)
        save()
        return f
    }

    func renameFolder(_ id: String, to name: String) {
        guard let i = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[i].name = name
        folders[i].updatedAt = Date()
        save()
    }

    /// The notebooks inside are kept, and go back to the main list.
    func deleteFolder(_ id: String) {
        for i in notebooks.indices where notebooks[i].folderID == id { notebooks[i].folderID = nil }
        folders.removeAll { $0.id == id }
        save()
    }

    // MARK: notebooks

    func create(name: String, paper: Paper, pages: Int, folder: String?) -> NotebookInfo? {
        let doc = PaperPDF.document(paper: paper, pages: max(1, pages))
        return add(id: nil, name: name, paper: paper, folderID: folder, updatedAt: Date(), document: doc, drawings: [])
    }

    @discardableResult
    func add(id: String?, name: String, paper: Paper, folderID: String?, updatedAt: Date, document: PDFDocument, drawings: [Data], imported: Bool = false) -> NotebookInfo? {
        let nid = safeID(id)
        try? FileManager.default.createDirectory(at: dir(nid), withIntermediateDirectories: true)
        guard document.write(to: pdfURL(nid)) else { return nil }
        if !drawings.isEmpty { writeDrawings(nid, drawings) }
        let info = NotebookInfo(id: nid, name: name, folderID: folderID, updatedAt: updatedAt, paper: paper, imported: imported ? true : nil)
        notebooks.append(info)
        save()
        return info
    }

    /// An imported PDF file becomes a notebook with that file as its pages. Nil: not a PDF that can be read
    /// (damaged, empty, or locked with a password).
    func importPDF(at url: URL, folder: String?, keepTurns: Bool = false) -> NotebookInfo? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let doc = PDFDocument(url: url), !doc.isLocked, doc.pageCount > 0 else { return nil }
        let nid = safeID(nil)
        try? FileManager.default.createDirectory(at: dir(nid), withIntermediateDirectories: true)
        // Pages saved turned (as scans often are) are drawn upright into a new file, so that text boxes and pictures
        // sit the right way on them. A PDF with a table of contents is left as it is: the new file would lose it.
        let turned = !keepTurns && doc.outlineRoot == nil && (0..<doc.pageCount).contains { (doc.page(at: $0)?.rotation ?? 0) % 360 != 0 }
        if !(turned && Store.upright(doc, to: pdfURL(nid))) {
            try? FileManager.default.removeItem(at: pdfURL(nid))
            do { try FileManager.default.copyItem(at: url, to: pdfURL(nid)) } catch { return nil }
        }
        var paper = Paper()
        paper.template = "plain"
        let info = NotebookInfo(id: nid, name: url.deletingPathExtension().lastPathComponent, folderID: folder, updatedAt: Date(), paper: paper, imported: true)
        notebooks.append(info)
        save()
        return info
    }

    /// The document with every page as it is shown, none turned (text stays text).
    private static func upright(_ doc: PDFDocument, to url: URL) -> Bool {
        guard let c = CGContext(url as CFURL, mediaBox: nil, nil) else { return false }
        for i in 0..<doc.pageCount {
            guard let page = doc.page(at: i) else { return false }
            var rect = CGRect(origin: .zero, size: page.shownSize)
            let box = Data(bytes: &rect, count: MemoryLayout<CGRect>.size)
            autoreleasepool {
                c.beginPDFPage([kCGPDFContextMediaBox as String: box] as CFDictionary)
                page.draw(with: .cropBox, to: c)
                c.endPDFPage()
            }
        }
        c.closePDF()
        return true
    }

    func rename(_ id: String, to name: String) {
        guard let i = notebooks.firstIndex(where: { $0.id == id }) else { return }
        notebooks[i].name = name
        notebooks[i].updatedAt = Date()
        save()
    }

    func move(_ id: String, to folder: String?) {
        guard let i = notebooks.firstIndex(where: { $0.id == id }), notebooks[i].folderID != folder else { return }
        notebooks[i].folderID = folder
        save()
    }

    func touch(_ id: String) {
        guard let i = notebooks.firstIndex(where: { $0.id == id }) else { return }
        notebooks[i].updatedAt = Date()
        save()
    }

    func duplicate(_ id: String) {
        guard let src = notebooks.first(where: { $0.id == id }) else { return }
        let nid = safeID(nil)
        do { try FileManager.default.copyItem(at: dir(id), to: dir(nid)) } catch { return }
        var copy = src
        copy.id = nid
        copy.name = src.name + " copy"
        copy.updatedAt = Date()
        copy.deleted = nil
        notebooks.append(copy)
        save()
    }

    func delete(_ id: String) {
        try? FileManager.default.removeItem(at: dir(id))
        notebooks.removeAll { $0.id == id }
        save()
    }

    // MARK: backup: every notebook and folder in one file, and back

    /// ponytail: the whole library is held in memory while the file is made or read; a library of several GB
    /// of PDFs needs a streamed archive instead.
    func backupFile() -> URL? {
        var all: [String: Data] = [:]
        let fm = FileManager.default
        guard let walk = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else { return nil }
        for case let file as URL in walk where (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
            let parts = file.pathComponents.suffix(file.deletingLastPathComponent().lastPathComponent == root.lastPathComponent ? 1 : 2)
            if let d = try? Data(contentsOf: file) { all[parts.joined(separator: "/")] = d }
        }
        let enc = PropertyListEncoder()
        enc.outputFormat = .binary
        let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withFullDate])
        let url = fm.temporaryDirectory.appendingPathComponent("EngiNote backup \(stamp).enginote")
        guard let data = try? enc.encode(all), (try? data.write(to: url)) != nil else { return nil }
        return url
    }

    /// Adds what the backup holds and this library does not. Nothing here is overwritten or deleted.
    func restore(from url: URL) -> String {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let all = try? PropertyListDecoder().decode([String: Data].self, from: data),
              let idx = all["index.json"].flatMap({ try? dec.decode(LibraryIndex.self, from: $0) }) else { return "That file is not an EngiNote backup." }
        var made = 0
        for f in idx.folders where !hasFolder(f.id) { folders.append(f) }
        for n in idx.notebooks where !hasNotebook(n.id) && n.id == safeID(n.id) {
            try? FileManager.default.createDirectory(at: dir(n.id), withIntermediateDirectories: true)
            for (path, d) in all where path.hasPrefix(n.id + "/") {
                try? d.write(to: dir(n.id).appendingPathComponent((path as NSString).lastPathComponent))
            }
            notebooks.append(n)
            made += 1
        }
        save()
        return "Restored \(made) notebook\(made == 1 ? "" : "s"). \(idx.notebooks.count - made) were already here."
    }

    func hasNotebook(_ id: String) -> Bool { notebooks.contains { $0.id == id } }
    func hasFolder(_ id: String) -> Bool { folders.contains { $0.id == id } }

    // MARK: a notebook's files

    func readDrawings(_ id: String) -> [Data] {
        guard let d = try? Data(contentsOf: inkURL(id)) else { return [] }
        return (try? PropertyListDecoder().decode([Data].self, from: d)) ?? []
    }

    func writeDrawings(_ id: String, _ drawings: [Data]) {
        let enc = PropertyListEncoder()
        enc.outputFormat = .binary
        if let d = try? enc.encode(drawings) { try? d.write(to: inkURL(id), options: .atomic) }
    }

    func itemsURL(_ id: String) -> URL { dir(id).appendingPathComponent("items.json") }

    /// The text boxes and pictures of each page.
    func readItems(_ id: String) -> [[Item]] {
        guard let d = try? Data(contentsOf: itemsURL(id)) else { return [] }
        return (try? JSONDecoder().decode([[Item]].self, from: d)) ?? []
    }

    func writeItems(_ id: String, _ items: [[Item]]) {
        if items.allSatisfy(\.isEmpty) { try? FileManager.default.removeItem(at: itemsURL(id)); return }
        if let d = try? JSONEncoder().encode(items) { try? d.write(to: itemsURL(id), options: .atomic) }
    }

    /// Written beside the old file and swapped in, because the open document may be reading the old one.
    func writePDF(_ doc: PDFDocument, id: String) {
        let tmp = dir(id).appendingPathComponent("pages.tmp.pdf")
        guard doc.write(to: tmp) else { return }
        _ = try? FileManager.default.replaceItemAt(pdfURL(id), withItemAt: tmp)
    }
}
