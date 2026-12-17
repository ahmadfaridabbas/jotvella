import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// The app's central observable state: the notebook library, the current
/// selection, search query, and all mutation + file-package persistence logic.
///
/// The on-disk `.jotpkg` packages are the source of truth; this store loads them
/// on launch, debounces writes, and prunes orphaned files on save.
@MainActor
final class NotebookStore: ObservableObject {
    @Published var notebooks: [Notebook] = [] { didSet { schedulePersist() } }
    @Published var selectedNotebook: UUID?
    @Published var selectedSection: UUID?
    @Published var selectedPage: UUID? {
        // Hand over the old page's pending edits while its editors still exist.
        willSet { if newValue != selectedPage { flushEditors() } }
    }
    @Published var query = ""
    let root: URL
    let persistenceQueue = DispatchQueue(label: "com.jotvella.notebooks.persistence", qos: .utility)
    /// Why the last save failed, or nil when everything is saved.
    @Published private(set) var saveError: String?
    /// Files that could not be read when the library was loaded. They are never changed or deleted.
    @Published private(set) var unreadableFiles: [URL] = []
    private var pendingPersist: DispatchWorkItem?
    private var saveRetry: DispatchWorkItem?
    private var saveGeneration = 0
    private var finishedSaveGeneration = 0
    private var deletedNotebookIDs = Set<UUID>()
    private var deletedSectionIDs = Set<UUID>()
    var automaticBackupInProgress = false

    init() {
        let base = ProcessInfo.processInfo.environment["JOTVELLA_DATA_DIRECTORY"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Jotvella", isDirectory: true)
        root = base
        try? FileManager.default.createDirectory(at: packagesRoot, withIntermediateDirectories: true)
        if let packaged = loadNotebookPackages(), !packaged.isEmpty {
            notebooks = packaged
            saveNow() // Upgrade older package metadata and retain explicit notebook order.
        } else if !unreadableFiles.isEmpty {
            notebooks = [] // There are notes on disk, just none this version can read. Do not start a sample library.
        } else if FileManager.default.fileExists(atPath: packagesRoot.appendingPathComponent(".empty-library").path) {
            notebooks = []
        } else if let data = try? Data(contentsOf: base.appendingPathComponent("notebooks.json")),
                  let decoded = try? JSONDecoder().decode([Notebook].self, from: data) {
            notebooks = Self.joiningAdjacentPlainTextBlocks(in: decoded)
            saveNow() // One-time migration; the legacy JSON remains as a backup.
        } else {
            let page = NotePage(title: "Jotvella — Product Vision", body: "A personal knowledge space should feel less like managing a system and more like returning to a familiar desk. Jotvella brings the reassurance of notebooks together with the freedom to shape a page as ideas take form.\n\nWhat we’re making\nA quiet place to collect, organize, write, and revisit the knowledge that matters to one person. The structure should be there when you need it, then recede while you think.\n\nProduct goals\n• Make capture immediate, and make returning to an idea feel effortless.\n• Give every thought a natural home: notebook, section, page, or a freeform space.\n• Keep writing comfortable across a quick note and a long-form session.\n\nPrinciples\nLocal-first by intention. Calm by default. Flexible without asking people to learn a new way to think.")
            notebooks = [Notebook(name: "Personal", sections: [NoteSection(name: "Journal", pages: []), NoteSection(name: "Reading", pages: []), NoteSection(name: "Ideas", pages: [])]), Notebook(name: "Software Projects", sections: [NoteSection(name: "Jotvella", pages: [page, NotePage(title: "UX Research"), NotePage(title: "Development Notes")]), NoteSection(name: "KegPilot", pages: [])]), Notebook(name: "Professional", sections: [])]
            selectedNotebook = notebooks[1].id
            selectedSection = notebooks[1].sections[0].id
            selectedPage = page.id
            saveNow()
        }
        if selectedNotebook == nil { selectFirstPage() }
        moveSectionIconsToBook()
    }

    /// One time: every section switches to the closed-book icon. After that, icons picked
    /// from the section icon picker are left alone.
    private func moveSectionIconsToBook() {
        let key = "didMoveAllSectionIconsToBookClosed"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        if Self.setAllSectionIcons(in: &notebooks) { saveNow() }
    }

    /// Returns true if any section changed.
    static func setAllSectionIcons(in notebooks: inout [Notebook], to symbol: String = NoteSection.defaultIcon) -> Bool {
        var changed = false
        for n in notebooks.indices {
            for s in notebooks[n].sections.indices where notebooks[n].sections[s].iconSymbol != symbol {
                notebooks[n].sections[s].iconSymbol = symbol
                changed = true
            }
        }
        return changed
    }

    var packagesRoot: URL { root.appendingPathComponent("Notebooks", isDirectory: true) }
    /// OneNote exposes each paragraph as a separate block. Keep adjacent plain
    /// paragraphs in one editor so the editor's minimum block height does not
    /// create a large blank area between every paragraph.
    private static func joinAdjacentPlainTextBlocks(_ blocks: [PageContentBlock]) -> [PageContentBlock] {
        var result: [PageContentBlock] = []
        var pending: [PageContentBlock] = []

        func flushPending() {
            guard !pending.isEmpty else { return }
            if pending.count == 1 {
                result.append(pending[0])
            } else {
                result.append(.textBlock(pending.compactMap(\.text).joined(separator: "\n"), id: pending[0].id))
            }
            pending.removeAll(keepingCapacity: true)
        }

        for block in blocks {
            if block.text != nil && block.richTextData == nil && block.isCode != true {
                pending.append(block)
            } else {
                flushPending()
                result.append(block)
            }
        }
        flushPending()
        return result
    }

    /// OneNote serializes each hyperlink as a hidden HYPERLINK field followed by
    /// its visible text. The parser's plain-text value includes that hidden
    /// field, so remove it before the text reaches the editor.
    private static func cleanOneNoteHyperlinkMarkers(_ source: String) -> String {
        var value = source
        let markers = ["\u{fffd}HYPERLINK \"", "HYPERLINK \""]
        for marker in markers {
            while let range = value.range(of: marker) {
                // Without a closing quote this is ordinary text, not a link field.
                guard let closingQuote = value[range.upperBound...].firstIndex(of: "\"") else { break }
                let prefixScalars = value.unicodeScalars[..<range.lowerBound]
                let start = prefixScalars.last?.value == 0xFDDf ? value.index(before: range.lowerBound) : range.lowerBound
                value.removeSubrange(start...closingQuote)
            }
        }
        return value
    }

    /// Repairs pages from the original single-file library, once, when it is migrated to packages.
    /// Not for everyday loading: it would edit text the user typed.
    static func joiningAdjacentPlainTextBlocks(in notebooks: [Notebook]) -> [Notebook] {
        notebooks.map { original in
            var notebook = original
            notebook.sections = notebook.sections.map { originalSection in
                var section = originalSection
                section.pages = section.pages.map { originalPage in
                    var page = originalPage
                    page.body = cleanOneNoteHyperlinkMarkers(page.body)
                    guard !page.contentBlocks.isEmpty else { return page }
                    for index in page.contentBlocks.indices {
                        guard let text = page.contentBlocks[index].text else { continue }
                        let cleaned = cleanOneNoteHyperlinkMarkers(text)
                        if cleaned != text {
                            page.contentBlocks[index].text = cleaned
                            page.contentBlocks[index].richTextData = nil
                        }
                    }
                    page.contentBlocks = joinAdjacentPlainTextBlocks(page.contentBlocks)
                    page.body = page.contentBlocks.compactMap(\.text).joined()
                    return page
                }
                return section
            }
            return notebook
        }
    }

    private func packageURL(for notebookID: UUID) -> URL {
        packagesRoot.appendingPathComponent("\(notebookID.uuidString).jotpkg", isDirectory: true)
    }
    func openNotebookInFinder(_ notebookID: UUID) {
        saveNow()
        let package = packageURL(for: notebookID)
        let target = FileManager.default.fileExists(atPath: package.path) ? package : packagesRoot
        NSWorkspace.shared.activateFileViewerSelecting([target])
    }
    /// Only used to find out whether an index was written by a newer version of the app.
    private struct FormatProbe: Decodable { var formatVersion: Int? }

    private func loadPackage(at packageURL: URL, decoder: JSONDecoder) -> (Notebook, Int)? {
        let manager = FileManager.default
        let tocURL = packageURL.appendingPathComponent("Notebook.jottoc")
        let sectionsURL = packageURL.appendingPathComponent("Sections", isDirectory: true)
        let sectionFileIDs = ((try? manager.contentsOfDirectory(at: sectionsURL, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "jotdoc" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { UUID(uuidString: $0.deletingPathExtension().lastPathComponent) }

        var toc: NotebookPackageTOC
        if manager.fileExists(atPath: tocURL.path) {
            guard let data = try? Data(contentsOf: tocURL) else { unreadableFiles.append(tocURL); return nil }
            if let version = (try? decoder.decode(FormatProbe.self, from: data))?.formatVersion, version != 1 {
                unreadableFiles.append(packageURL)
                return nil
            }
            if let decoded = try? decoder.decode(NotebookPackageTOC.self, from: data) {
                toc = decoded
            } else if let recovered = recoveredTOC(for: packageURL, sectionIDs: sectionFileIDs) {
                toc = recovered
            } else {
                unreadableFiles.append(tocURL)
                return nil
            }
        } else {
            // Read the first package format written during development.
            if let data = try? Data(contentsOf: packageURL.appendingPathComponent("manifest.json")),
               let manifest = try? decoder.decode(NotebookPackageManifest.self, from: data),
               manifest.formatVersion == 1 { return (manifest.notebook, 0) }
            guard let recovered = recoveredTOC(for: packageURL, sectionIDs: sectionFileIDs) else { return nil }
            toc = recovered
        }

        // Section files the index does not mention (an interrupted save, or a repaired file) are added at the end.
        let listed = Set(toc.sectionIDs)
        let sections = (toc.sectionIDs + sectionFileIDs.filter { !listed.contains($0) }).compactMap { sectionID -> NoteSection? in
            let url = sectionsURL.appendingPathComponent("\(sectionID.uuidString).jotdoc")
            guard let data = try? Data(contentsOf: url), var section = try? decoder.decode(NoteSection.self, from: data) else {
                unreadableFiles.append(url)
                return nil
            }
            section.id = sectionID
            return section
        }
        return (Notebook(id: toc.notebookID, name: toc.notebookName, sections: sections, isStarred: toc.isStarred), toc.orderNum)
    }

    /// Rebuilds a damaged or missing index from the section files, which hold the actual notes.
    private func recoveredTOC(for packageURL: URL, sectionIDs: [UUID]) -> NotebookPackageTOC? {
        guard !sectionIDs.isEmpty, let id = UUID(uuidString: packageURL.deletingPathExtension().lastPathComponent) else { return nil }
        return NotebookPackageTOC(notebookID: id, notebookName: "Recovered Notebook", sectionIDs: sectionIDs, orderNum: Int.max)
    }

    /// Reads every notebook package. Anything that cannot be read is left untouched on disk and
    /// listed in `unreadableFiles`, so the user can be told and nothing is lost.
    func loadNotebookPackages() -> [Notebook]? {
        unreadableFiles = []
        let urls: [URL]
        do {
            urls = try FileManager.default.contentsOfDirectory(at: packagesRoot, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "jotpkg" }
        } catch {
            unreadableFiles = [packagesRoot]
            return nil
        }
        let decoder = JSONDecoder()
        var loadedIDs = Set<UUID>()
        let notebooks = urls.compactMap { packageURL -> (Notebook, Int)? in
            guard let loaded = loadPackage(at: packageURL, decoder: decoder) else { return nil }
            // A copied package carries the original's id. Only the package saves go to is opened; the copy stays on disk.
            let canonical = self.packageURL(for: loaded.0.id)
            if packageURL.lastPathComponent != canonical.lastPathComponent, FileManager.default.fileExists(atPath: canonical.path) { return nil }
            return loadedIDs.insert(loaded.0.id).inserted ? loaded : nil
        }
        guard !notebooks.isEmpty else { return nil }
        if notebooks.allSatisfy({ $0.1 == 0 }),
           let legacyData = try? Data(contentsOf: root.appendingPathComponent("notebooks.json")),
           let legacy = try? decoder.decode([Notebook].self, from: legacyData) {
            let legacyOrder = Dictionary(uniqueKeysWithValues: legacy.enumerated().map { ($0.element.id, $0.offset) })
            return notebooks.sorted { legacyOrder[$0.0.id, default: Int.max] < legacyOrder[$1.0.id, default: Int.max] }.map(\.0)
        }
        return notebooks.sorted { $0.1 < $1.1 }.map(\.0)
    }

    /// Called when the library on disk has been replaced by a backup, which may contain items deleted earlier.
    func forgetDeletions() {
        deletedNotebookIDs = []
        deletedSectionIDs = []
    }

    var currentPage: NotePage? {
        guard let n = currentNotebook, let s = n.sections.first(where: { $0.id == selectedSection }) ?? n.sections.first(where: { $0.pages.contains(where: { $0.id == selectedPage }) }) else { return nil }
        return s.pages.first(where: { $0.id == selectedPage })
    }
    var currentNotebook: Notebook? {
        if let selectedNotebook, let notebook = notebooks.first(where: { $0.id == selectedNotebook }) { return notebook }
        if let selectedSection, let notebook = notebooks.first(where: { $0.sections.contains(where: { $0.id == selectedSection }) }) { return notebook }
        if let selectedPage, let notebook = notebooks.first(where: { $0.sections.contains(where: { $0.pages.contains(where: { $0.id == selectedPage }) }) }) { return notebook }
        return nil
    }
    var currentSection: NoteSection? {
        guard let notebook = currentNotebook else { return nil }
        return notebook.sections.first(where: { $0.id == selectedSection }) ?? notebook.sections.first(where: { $0.pages.contains(where: { $0.id == selectedPage }) })
    }

    func selectFirstPage() {
        for notebook in notebooks {
            for section in notebook.sections {
                if let page = section.pages.first {
                    selectedNotebook = notebook.id; selectedSection = section.id; selectedPage = page.id
                    return
                }
            }
        }
        guard let notebook = notebooks.first else { return }
        selectedNotebook = notebook.id
        selectedSection = notebook.sections.first?.id
        selectedPage = nil
    }
    func select(_ page: NotePage, section: NoteSection, notebook: Notebook) {
        if selectedNotebook != nil && query.isEmpty { selectedNotebook = notebook.id } else { selectedNotebook = nil }
        selectedSection = section.id; selectedPage = page.id
    }
    /// Changes a specific page, whatever is selected. Editors use this so a late edit reaches its own page.
    func updatePage(_ pageID: UUID, _ change: (inout NotePage) -> Void) {
        guard let at = locatePage(pageID) else { return }
        change(&notebooks[at.notebook].sections[at.section].pages[at.page])
        notebooks[at.notebook].sections[at.section].pages[at.page].modified = .now
    }
    func updatePage(_ change: (inout NotePage) -> Void) {
        guard let notebookID = currentNotebook?.id, let ni = notebooks.firstIndex(where: { $0.id == notebookID }), let si = notebooks[ni].sections.firstIndex(where: { $0.id == selectedSection }) ?? notebooks[ni].sections.firstIndex(where: { $0.pages.contains(where: { $0.id == selectedPage }) }), let pi = notebooks[ni].sections[si].pages.firstIndex(where: { $0.id == selectedPage }) else { return }
        change(&notebooks[ni].sections[si].pages[pi]); notebooks[ni].sections[si].pages[pi].modified = .now
    }
    /// Everything Select All + Delete removes from a page, including the picture files, so it can be undone.
    struct PageContentSnapshot {
        let pageID: UUID
        let keepBlockID: UUID
        let contentBlocks: [PageContentBlock]
        let body: String
        let richTextData: Data?
        let tables: [PageTable]
        let images: [PageImage]
        let imageFiles: [String: Data]
    }

    private func locatePage(_ pageID: UUID) -> (notebook: Int, section: Int, page: Int)? {
        for (n, notebook) in notebooks.enumerated() {
            for (s, section) in notebook.sections.enumerated() {
                if let p = section.pages.firstIndex(where: { $0.id == pageID }) { return (n, s, p) }
            }
        }
        return nil
    }

    /// Removes the body, tables and pictures of a page, leaving one empty text block (`keepBlockID`).
    /// The title and tags stay. Registers an undo (and, from that, a redo) with `undoManager`.
    func clearPageContent(pageID: UUID, keeping keepBlockID: UUID, undoManager: UndoManager?) {
        flushEditors()
        guard let at = locatePage(pageID) else { return }
        let page = notebooks[at.notebook].sections[at.section].pages[at.page]
        var files: [String: Data] = [:]
        for image in page.images {
            if let data = try? Data(contentsOf: imageURL(image)) { files[image.filename] = data }
        }
        let snapshot = PageContentSnapshot(pageID: pageID, keepBlockID: keepBlockID, contentBlocks: page.contentBlocks, body: page.body,
                                           richTextData: page.richTextData, tables: page.tables, images: page.images, imageFiles: files)
        for image in page.images { deleteImage(image.id, fromPageID: pageID) }
        notebooks[at.notebook].sections[at.section].pages[at.page].contentBlocks = [.textBlock("", id: keepBlockID)]
        notebooks[at.notebook].sections[at.section].pages[at.page].body = ""
        notebooks[at.notebook].sections[at.section].pages[at.page].richTextData = nil
        notebooks[at.notebook].sections[at.section].pages[at.page].tables = []
        notebooks[at.notebook].sections[at.section].pages[at.page].modified = .now
        undoManager?.registerUndo(withTarget: self) { store in store.restorePageContent(snapshot, undoManager: undoManager) }
        undoManager?.setActionName("Delete Page Content")
    }

    func restorePageContent(_ snapshot: PageContentSnapshot, undoManager: UndoManager?) {
        guard let at = locatePage(snapshot.pageID) else { return }
        let resources = packageURL(for: notebooks[at.notebook].id).appendingPathComponent("Resources", isDirectory: true)
        try? FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        for (name, data) in snapshot.imageFiles { try? data.write(to: resources.appendingPathComponent(name)) }
        notebooks[at.notebook].sections[at.section].pages[at.page].contentBlocks = snapshot.contentBlocks
        notebooks[at.notebook].sections[at.section].pages[at.page].body = snapshot.body
        notebooks[at.notebook].sections[at.section].pages[at.page].richTextData = snapshot.richTextData
        notebooks[at.notebook].sections[at.section].pages[at.page].tables = snapshot.tables
        notebooks[at.notebook].sections[at.section].pages[at.page].images = snapshot.images
        notebooks[at.notebook].sections[at.section].pages[at.page].modified = .now
        undoManager?.registerUndo(withTarget: self) { store in
            store.clearPageContent(pageID: snapshot.pageID, keeping: snapshot.keepBlockID, undoManager: undoManager)
        }
        undoManager?.setActionName("Delete Page Content")
    }

    /// Selects the page with the given id, wherever it lives in the library. Used by page links.
    func openPage(_ pageID: UUID) {
        for notebook in notebooks {
            for section in notebook.sections {
                if let page = section.pages.first(where: { $0.id == pageID }) {
                    select(page, section: section, notebook: notebook)
                    return
                }
            }
        }
    }
    func addNotebook() {
        let section = NoteSection(name: "General", pages: [])
        let notebook = Notebook(name: "New Notebook", sections: [section])
        notebooks.append(notebook); selectedNotebook = notebook.id; selectedSection = section.id; addPage()
    }
    func renameNotebook(_ id: UUID, to name: String) {
        guard let index = notebooks.firstIndex(where: { $0.id == id }) else { return }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return }
        notebooks[index].name = trimmedName
    }
    func renameSection(_ sectionID: UUID, in notebookID: UUID, to name: String) {
        guard let notebookIndex = notebooks.firstIndex(where: { $0.id == notebookID }),
              let sectionIndex = notebooks[notebookIndex].sections.firstIndex(where: { $0.id == sectionID }) else { return }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return }
        notebooks[notebookIndex].sections[sectionIndex].name = trimmedName
    }
    func setSectionIcon(_ sectionID: UUID, in notebookID: UUID, to symbol: String) {
        guard let notebookIndex = notebooks.firstIndex(where: { $0.id == notebookID }),
              let sectionIndex = notebooks[notebookIndex].sections.firstIndex(where: { $0.id == sectionID }) else { return }
        notebooks[notebookIndex].sections[sectionIndex].iconSymbol = symbol
    }
    func moveSection(_ sectionID: UUID, in notebookID: UUID, relativeTo targetID: UUID) {
        guard let notebookIndex = notebooks.firstIndex(where: { $0.id == notebookID }) else { return }
        guard let sourceIndex = notebooks[notebookIndex].sections.firstIndex(where: { $0.id == sectionID }),
              let targetIndex = notebooks[notebookIndex].sections.firstIndex(where: { $0.id == targetID }),
              sourceIndex != targetIndex else { return }
        let section = notebooks[notebookIndex].sections.remove(at: sourceIndex)
        let adjustedTargetIndex = notebooks[notebookIndex].sections.firstIndex(where: { $0.id == targetID }) ?? targetIndex
        let insertionIndex = sourceIndex < targetIndex ? adjustedTargetIndex + 1 : adjustedTargetIndex
        notebooks[notebookIndex].sections.insert(section, at: insertionIndex)
    }
    func toggleNotebookStar(_ id: UUID) {
        guard let index = notebooks.firstIndex(where: { $0.id == id }) else { return }
        notebooks[index].isStarred.toggle()
    }
    func deleteNotebook(_ id: UUID) {
        guard let index = notebooks.firstIndex(where: { $0.id == id }) else { return }
        let notebook = notebooks[index]
        let selectionWasDeleted = selectedNotebook == id
            || notebook.sections.contains(where: { $0.id == selectedSection })
            || notebook.sections.contains(where: { $0.pages.contains(where: { $0.id == selectedPage }) })
        deletedNotebookIDs.insert(id)
        notebooks.remove(at: index)
        try? FileManager.default.removeItem(at: packageURL(for: id))
        if selectionWasDeleted {
            selectedNotebook = nil
            selectedSection = nil
            selectedPage = nil
            if !notebooks.isEmpty { selectFirstPage() }
        }
    }
    func deleteSection(_ sectionID: UUID, from notebookID: UUID) {
        guard let ni = notebooks.firstIndex(where: { $0.id == notebookID }),
              let si = notebooks[ni].sections.firstIndex(where: { $0.id == sectionID }) else { return }
        let section = notebooks[ni].sections[si]
        let selectedContentWasDeleted = selectedSection == sectionID
            || section.pages.contains(where: { $0.id == selectedPage })
        for image in section.pages.flatMap(\.images) {
            let url = packageURL(for: notebookID).appendingPathComponent("Resources", isDirectory: true).appendingPathComponent(image.filename)
            try? FileManager.default.removeItem(at: url)
        }
        deletedSectionIDs.insert(sectionID)
        notebooks[ni].sections.remove(at: si)
        if selectedContentWasDeleted {
            selectedNotebook = nil
            selectedSection = nil
            selectedPage = nil
            selectFirstPage()
        }
    }
    func deletePage(_ pageID: UUID, from sectionID: UUID, in notebookID: UUID) {
        guard let ni = notebooks.firstIndex(where: { $0.id == notebookID }),
              let si = notebooks[ni].sections.firstIndex(where: { $0.id == sectionID }),
              let pi = notebooks[ni].sections[si].pages.firstIndex(where: { $0.id == pageID }) else { return }
        let page = notebooks[ni].sections[si].pages[pi]
        for image in page.images {
            let url = packageURL(for: notebookID).appendingPathComponent("Resources", isDirectory: true).appendingPathComponent(image.filename)
            try? FileManager.default.removeItem(at: url)
        }
        notebooks[ni].sections[si].pages.remove(at: pi)
        if selectedPage == pageID {
            selectedNotebook = notebookID
            selectedSection = sectionID
            selectedPage = notebooks[ni].sections[si].pages.first?.id
        }
    }
    func importOneNoteSection(at sourceURL: URL) throws {
        guard let helperURL = Bundle.module.url(forResource: "jotvella-one-importer", withExtension: nil) else {
            throw OneNoteImportError.parserMissing
        }
        let process = Process()
        let output = Pipe()
        let errorOutput = Pipe()
        process.executableURL = helperURL
        process.arguments = [sourceURL.path]
        process.standardOutput = output
        process.standardError = errorOutput
        do { try process.run() } catch { throw OneNoteImportError.parserFailed(error.localizedDescription) }
        let json = output.fileHandleForReading.readDataToEndOfFile()
        let diagnostic = errorOutput.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = String(data: diagnostic, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw OneNoteImportError.parserFailed(message.isEmpty ? "The file format was not recognized." : message)
        }
        let imported = try JSONDecoder().decode(ImportedOneNoteSection.self, from: json)
        guard !imported.pages.isEmpty else { throw OneNoteImportError.noPages }

        let existingNotebookIndex = notebooks.firstIndex(where: { $0.id == selectedNotebook })
        let notebookID = existingNotebookIndex.map { notebooks[$0].id } ?? UUID()
        let resources = packageURL(for: notebookID).appendingPathComponent("Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let pages = imported.pages.map { importedPage -> NotePage in
            let pageID = UUID()
            var pageImages: [PageImage] = []
            for importedImage in importedPage.images {
                guard let bytes = Data(base64Encoded: importedImage.data),
                      let png = Self.pngData(from: bytes) else { continue }
                let filename = "\(pageID.uuidString)-\(UUID().uuidString).png"
                let destination = resources.appendingPathComponent(filename)
                guard (try? png.write(to: destination, options: .atomic)) != nil else { continue }
                pageImages.append(PageImage(filename: filename, x: max(18, importedImage.x), y: max(180, importedImage.y + 180), width: 260))
            }
            let body = Self.cleanOneNoteHyperlinkMarkers(importedPage.body).trimmingCharacters(in: .newlines)
            let parsedBlocks = (importedPage.blocks ?? []).compactMap { block -> PageContentBlock? in
                if let text = block.text { return .textBlock(Self.cleanOneNoteHyperlinkMarkers(text)) }
                guard let sourceRows = block.table, !sourceRows.isEmpty else { return nil }
                let columns = max(1, sourceRows.map(\.count).max() ?? 1)
                let cells = sourceRows.map { row in row + Array(repeating: "", count: max(0, columns - row.count)) }
                return .tableBlock(PageTable(cells: cells))
            }
            let contentBlocks = Self.joinAdjacentPlainTextBlocks(parsedBlocks)
            let finalBlocks = contentBlocks.isEmpty && !body.isEmpty ? [PageContentBlock.textBlock(body)] : contentBlocks
            return NotePage(id: pageID, title: importedPage.title.isEmpty ? "Untitled" : importedPage.title, body: body, images: pageImages, tables: finalBlocks.compactMap(\.table), contentBlocks: finalBlocks)
        }
        let section = NoteSection(name: imported.name.isEmpty ? sourceURL.deletingPathExtension().lastPathComponent : imported.name, pages: pages)
        if let existingNotebookIndex {
            notebooks[existingNotebookIndex].sections.insert(section, at: 0)
            selectedNotebook = notebooks[existingNotebookIndex].id
        } else {
            let notebook = Notebook(id: notebookID, name: imported.name.isEmpty ? "OneNote Import" : imported.name, sections: [section])
            notebooks.append(notebook)
            selectedNotebook = notebook.id
        }
        selectedSection = section.id
        selectedPage = pages.first?.id
    }
    func addSection() {
        if selectedNotebook == nil { selectedNotebook = currentNotebook?.id }
        guard let ni = notebooks.firstIndex(where: { $0.id == selectedNotebook }) else { return }
        let section = NoteSection(name: "New Section", pages: [])
        notebooks[ni].sections.append(section); selectedSection = section.id; selectedPage = nil
    }
    func addPage() {
        if selectedNotebook == nil { selectedNotebook = currentNotebook?.id }
        guard let ni = notebooks.firstIndex(where: { $0.id == selectedNotebook }) else { addNotebook(); return }
        if notebooks[ni].sections.isEmpty { let s = NoteSection(name: "General", pages: []); notebooks[ni].sections.append(s); selectedSection = s.id }
        guard let si = notebooks[ni].sections.firstIndex(where: { $0.id == selectedSection }) ?? notebooks[ni].sections.indices.first else { return }
        let page = NotePage(title: "", body: "")
        notebooks[ni].sections[si].pages.append(page); selectedSection = notebooks[ni].sections[si].id; selectedPage = page.id
    }
    func addImage(from url: URL, at point: CGPoint) {
        addImage(from: url, forPageID: selectedPage, at: point)
    }
    func addImage(from url: URL, forPageID pageID: UUID?, at point: CGPoint) {
        guard url.startAccessingSecurityScopedResource() || url.isFileURL else { return }
        defer { url.stopAccessingSecurityScopedResource() }
        guard let data = try? Data(contentsOf: url) else { return }
        addImage(data: data, fileExtension: url.pathExtension.isEmpty ? "png" : url.pathExtension, forPageID: pageID, at: point)
    }
    func addImage(data: Data, fileExtension: String = "png", at point: CGPoint) {
        addImage(data: data, fileExtension: fileExtension, forPageID: selectedPage, at: point)
    }
    func addImage(data: Data, fileExtension: String = "png", forPageID pageID: UUID?, at point: CGPoint) {
        guard let pageID,
              let notebookIndex = notebooks.firstIndex(where: { notebook in notebook.sections.contains { section in section.pages.contains { $0.id == pageID } } }),
              let sectionIndex = notebooks[notebookIndex].sections.firstIndex(where: { $0.pages.contains { $0.id == pageID } }),
              let pageIndex = notebooks[notebookIndex].sections[sectionIndex].pages.firstIndex(where: { $0.id == pageID }) else { return }

        let name = "\(pageID.uuidString)-\(UUID().uuidString).\(fileExtension)"
        let resources = packageURL(for: notebooks[notebookIndex].id).appendingPathComponent("Resources", isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)) != nil else { return }
        let dest = resources.appendingPathComponent(name)
        guard (try? data.write(to: dest)) != nil else { return }
        let image = PageImage(filename: name, x: max(18, point.x), y: max(180, point.y), width: 260)
        notebooks[notebookIndex].sections[sectionIndex].pages[pageIndex].images.append(image)
        notebooks[notebookIndex].sections[sectionIndex].pages[pageIndex].modified = .now
    }
    static func clipboardImageData() -> Data? {
        let pasteboard = NSPasteboard.general
        for type in pasteboard.types ?? [] where UTType(type.rawValue)?.conforms(to: .image) == true {
            if let data = pasteboard.data(forType: type), let png = pngData(from: data) { return png }
        }
        if let image = (pasteboard.readObjects(forClasses: [NSImage.self], options: nil) as? [NSImage])?.first,
           let png = pngData(from: image) { return png }
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           let url = urls.first, let data = try? Data(contentsOf: url) {
            return pngData(from: data)
        }
        return nil
    }
    static func pngData(from data: Data) -> Data? {
        if let bitmap = NSBitmapImageRep(data: data) { return bitmap.representation(using: .png, properties: [:]) }
        guard let image = NSImage(data: data) else { return nil }
        return pngData(from: image)
    }
    static func pngData(from image: NSImage) -> Data? {
        guard let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff) else { return nil }
        return bitmap.representation(using: .png, properties: [:])
    }
    func imageURL(_ image: PageImage) -> URL {
        for notebook in notebooks where notebook.sections.contains(where: { section in
            section.pages.contains(where: { image.filename.hasPrefix($0.id.uuidString + "-") })
        }) {
            let packagedImage = packageURL(for: notebook.id).appendingPathComponent("Resources", isDirectory: true).appendingPathComponent(image.filename)
            if FileManager.default.fileExists(atPath: packagedImage.path) { return packagedImage }
        }
        return root.appendingPathComponent("Images", isDirectory: true).appendingPathComponent(image.filename)
    }
    func moveImage(_ id: UUID, to point: CGPoint) {
        updatePage { page in if let i = page.images.firstIndex(where: { $0.id == id }) { page.images[i].x = max(0, point.x); page.images[i].y = max(180, point.y) } }
    }
    func deleteImage(_ imageID: UUID, fromPageID pageID: UUID) {
        guard let notebookIndex = notebooks.firstIndex(where: { $0.sections.contains { $0.pages.contains(where: { $0.id == pageID }) } }),
              let sectionIndex = notebooks[notebookIndex].sections.firstIndex(where: { $0.pages.contains(where: { $0.id == pageID }) }),
              let pageIndex = notebooks[notebookIndex].sections[sectionIndex].pages.firstIndex(where: { $0.id == pageID }),
              let imageIndex = notebooks[notebookIndex].sections[sectionIndex].pages[pageIndex].images.firstIndex(where: { $0.id == imageID }) else { return }
        let image = notebooks[notebookIndex].sections[sectionIndex].pages[pageIndex].images[imageIndex]
        let resourceURL = packageURL(for: notebooks[notebookIndex].id)
            .appendingPathComponent("Resources", isDirectory: true)
            .appendingPathComponent(image.filename)
        notebooks[notebookIndex].sections[sectionIndex].pages[pageIndex].images.remove(at: imageIndex)
        notebooks[notebookIndex].sections[sectionIndex].pages[pageIndex].modified = .now
        try? FileManager.default.removeItem(at: resourceURL)
    }
    /// Saves everything right away, including formatting an editor has not handed over yet.
    func saveNow() {
        flushEditors()
        pendingPersist?.cancel()
        pendingPersist = nil
        let job = nextSaveJob()
        let error = persistenceQueue.sync { Self.persist(job) }
        finishSave(error, generation: job.generation)
    }

    /// Editors hand over formatting a moment after typing stops. This asks them to do it now.
    func flushEditors() {
        NotificationCenter.default.post(name: .jotvellaFlushEditors, object: nil)
    }

    private struct SaveJob {
        let notebooks: [Notebook]
        let root: URL
        let deletedNotebooks: Set<UUID>
        let deletedSections: Set<UUID>
        let generation: Int
    }

    private func nextSaveJob() -> SaveJob {
        saveGeneration += 1
        return SaveJob(notebooks: notebooks, root: root, deletedNotebooks: deletedNotebookIDs, deletedSections: deletedSectionIDs, generation: saveGeneration)
    }

    /// Shows or clears the save warning, ignoring results older than the last one seen. Retries after a failure.
    private func finishSave(_ error: Error?, generation: Int) {
        guard generation > finishedSaveGeneration else { return }
        finishedSaveGeneration = generation
        let message = error?.localizedDescription
        if saveError != message { saveError = message }
        saveRetry?.cancel()
        saveRetry = nil
        guard error != nil else { return }
        let retry = DispatchWorkItem { [weak self] in self?.schedulePersist() }
        saveRetry = retry
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: retry)
    }

    private func schedulePersist() {
        pendingPersist?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let job = self.nextSaveJob()
            self.persistenceQueue.async { [weak self] in
                let error = Self.persist(job)
                DispatchQueue.main.async { self?.finishSave(error, generation: job.generation) }
            }
        }
        pendingPersist = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(450), execute: work)
    }

    /// Writes the library and returns the first error. Files are only ever removed for notebooks and
    /// sections the user deleted: a file the app does not recognize may hold notes it failed to read.
    nonisolated private static func persist(_ job: SaveJob) -> Error? {
        guard !job.root.path.isEmpty else { return nil }
        let notebooks = job.notebooks
        let root = job.root
        let manager = FileManager.default
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let packagesRoot = root.appendingPathComponent("Notebooks", isDirectory: true)
        let emptyLibraryMarker = packagesRoot.appendingPathComponent(".empty-library")
        var firstError: Error?

        for id in job.deletedNotebooks {
            try? manager.removeItem(at: packagesRoot.appendingPathComponent("\(id.uuidString).jotpkg", isDirectory: true))
        }
        if notebooks.isEmpty {
            do {
                try manager.createDirectory(at: packagesRoot, withIntermediateDirectories: true)
                try Data().write(to: emptyLibraryMarker, options: .atomic)
            } catch { firstError = error }
            return firstError
        }
        try? manager.removeItem(at: emptyLibraryMarker)
        for (orderNum, notebook) in notebooks.enumerated() {
            let package = packagesRoot.appendingPathComponent("\(notebook.id.uuidString).jotpkg", isDirectory: true)
            let resources = package.appendingPathComponent("Resources", isDirectory: true)
            let sectionsDirectory = package.appendingPathComponent("Sections", isDirectory: true)
            do {
                try manager.createDirectory(at: resources, withIntermediateDirectories: true)
                try manager.createDirectory(at: sectionsDirectory, withIntermediateDirectories: true)
            } catch {
                firstError = firstError ?? error
                continue
            }

            var sectionsSaved = true
            for section in notebook.sections {
                do {
                    try encoder.encode(section).write(to: sectionsDirectory.appendingPathComponent("\(section.id.uuidString).jotdoc"), options: .atomic)
                } catch {
                    sectionsSaved = false
                    firstError = firstError ?? error
                }
            }

            for image in notebook.sections.flatMap(\.pages).flatMap(\.images) {
                let destination = resources.appendingPathComponent(image.filename)
                let legacyImage = root.appendingPathComponent("Images", isDirectory: true).appendingPathComponent(image.filename)
                if !manager.fileExists(atPath: destination.path), manager.fileExists(atPath: legacyImage.path) {
                    try? manager.copyItem(at: legacyImage, to: destination)
                }
            }

            // The index must never point at sections that did not reach the disk.
            guard sectionsSaved else { continue }
            do {
                let toc = NotebookPackageTOC(notebookID: notebook.id, notebookName: notebook.name, sectionIDs: notebook.sections.map(\.id), orderNum: orderNum, isStarred: notebook.isStarred)
                try encoder.encode(toc).write(to: package.appendingPathComponent("Notebook.jottoc"), options: .atomic)
            } catch {
                firstError = firstError ?? error
                continue
            }
            for id in job.deletedSections {
                try? manager.removeItem(at: sectionsDirectory.appendingPathComponent("\(id.uuidString).jotdoc"))
            }
        }
        return firstError
    }
}

extension Notification.Name {
    /// Posted when pending editor changes must reach the store now (saving, quitting, leaving a page).
    static let jotvellaFlushEditors = Notification.Name("jotvellaFlushEditors")
}
