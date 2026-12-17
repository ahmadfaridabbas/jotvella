import XCTest
import SwiftUI
import AppKit
@testable import Jotvella

/// Notes must never be lost because a file is damaged, a save fails, or the user is quick.
@MainActor
final class DataSafetyTests: XCTestCase {
    private let manager = FileManager.default
    private var sandbox: URL!
    private var library: URL { sandbox.appendingPathComponent("Library", isDirectory: true) }

    override func setUpWithError() throws {
        sandbox = manager.temporaryDirectory.appendingPathComponent("jotvella-safety-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: library, withIntermediateDirectories: true)
        setenv("JOTVELLA_DATA_DIRECTORY", library.path, 1)
    }

    override func tearDownWithError() throws {
        unsetenv("JOTVELLA_DATA_DIRECTORY")
        try? manager.removeItem(at: sandbox)
    }

    private func emptyStore() -> NotebookStore {
        let store = NotebookStore()
        for notebook in store.notebooks { store.deleteNotebook(notebook.id) }
        return store
    }
    private func makeStore() -> NotebookStore {
        let store = emptyStore()
        store.notebooks = [
            Notebook(name: "Work", sections: [
                NoteSection(name: "Plans", pages: [NotePage(title: "P", body: "plans")]),
                NoteSection(name: "Thesis", pages: [NotePage(title: "T", body: "years of work")]),
            ]),
            Notebook(name: "Home", sections: [NoteSection(name: "Diary", pages: [NotePage(title: "D", body: "diary")])]),
        ]
        store.selectedNotebook = nil; store.selectedSection = nil; store.selectedPage = nil
        store.selectFirstPage()
        store.saveNow()
        return store
    }
    private func package(_ notebook: Notebook) -> URL { library.appendingPathComponent("Notebooks/\(notebook.id.uuidString).jotpkg", isDirectory: true) }
    private func file(_ section: NoteSection, in notebook: Notebook) -> URL { package(notebook).appendingPathComponent("Sections/\(section.id.uuidString).jotdoc") }

    // MARK: Unreadable files

    func testDamagedSectionAndItsPicturesAreKeptAndReported() throws {
        let store = makeStore()
        let notebook = store.notebooks[0], thesis = notebook.sections[1]
        store.addImage(data: Data([1, 2, 3]), forPageID: thesis.pages[0].id, at: .zero)
        store.saveNow()
        let picture = store.imageURL(try XCTUnwrap(store.notebooks[0].sections[1].pages[0].images.first))
        let url = file(thesis, in: notebook)
        let good = try Data(contentsOf: url)
        let damaged = Data(good.dropLast(5))
        try damaged.write(to: url)

        let reopened = NotebookStore()
        reopened.updatePage { $0.body = "edited" }
        reopened.saveNow()
        XCTAssertEqual(try Data(contentsOf: url), damaged)
        XCTAssertTrue(manager.fileExists(atPath: picture.path))
        XCTAssertEqual(reopened.unreadableFiles.map(\.lastPathComponent), [url.lastPathComponent])
        XCTAssertEqual(reopened.notebooks.first { $0.id == notebook.id }?.sections.map(\.name), ["Plans"])

        // Once the file is repaired, the section comes back.
        try good.write(to: url)
        let repaired = NotebookStore()
        XCTAssertTrue(repaired.unreadableFiles.isEmpty)
        XCTAssertEqual(repaired.notebooks.first { $0.id == notebook.id }?.sections.map(\.name), ["Plans", "Thesis"])
    }

    func testDamagedIndexIsRebuiltFromSections() throws {
        let store = makeStore()
        let notebook = store.notebooks[0]
        try Data("{".utf8).write(to: package(notebook).appendingPathComponent("Notebook.jottoc"))
        let recovered = try XCTUnwrap(NotebookStore().notebooks.first { $0.id == notebook.id })
        XCTAssertEqual(Set(recovered.sections.map(\.name)), ["Plans", "Thesis"])
    }

    func testNewerFormatIsLeftAloneAndNoSampleLibraryIsCreated() async throws {
        let store = makeStore()
        let originals = store.notebooks
        for notebook in originals {
            let toc = package(notebook).appendingPathComponent("Notebook.jottoc")
            try String(contentsOf: toc, encoding: .utf8).replacingOccurrences(of: "\"formatVersion\" : 1", with: "\"formatVersion\" : 2")
                .write(to: toc, atomically: true, encoding: .utf8)
        }
        let reopened = NotebookStore()
        XCTAssertTrue(reopened.notebooks.isEmpty)
        XCTAssertEqual(reopened.unreadableFiles.count, 2)
        reopened.addNotebook()
        reopened.saveNow()
        for notebook in originals { XCTAssertTrue(manager.fileExists(atPath: file(notebook.sections[0], in: notebook).path)) }
    }

    func testRestoreKeepsACopyOfUnreadableNotes() async throws {
        let store = makeStore()
        let zip = sandbox.appendingPathComponent("b.zip")
        try await store.createBackup(to: zip)
        for notebook in store.notebooks { try Data("{\"formatVersion\":2}".utf8).write(to: package(notebook).appendingPathComponent("Notebook.jottoc")) }
        let reopened = NotebookStore()
        XCTAssertTrue(reopened.notebooks.isEmpty)
        try await reopened.restoreLibrary(from: try await NotebookStore.prepareBackup(at: zip))
        XCTAssertEqual(reopened.notebooks.map(\.name), ["Work", "Home"])
        let kept = try manager.contentsOfDirectory(atPath: reopened.backupsFolder.path)
        XCTAssertTrue(kept.contains { $0.hasPrefix("Jotvella Before Restore") })
    }

    func testDeletedItemsStayDeletedUntilRestored() async throws {
        let store = makeStore()
        let work = store.notebooks[0], home = store.notebooks[1]
        let zip = sandbox.appendingPathComponent("b.zip")
        try await store.createBackup(to: zip)
        store.deleteSection(work.sections[1].id, from: work.id)
        store.deleteNotebook(home.id)
        store.saveNow()
        XCTAssertFalse(manager.fileExists(atPath: file(work.sections[1], in: work).path))
        XCTAssertFalse(manager.fileExists(atPath: package(home).path))
        XCTAssertEqual(NotebookStore().notebooks.flatMap(\.sections).map(\.name), ["Plans"])

        try await store.restoreLibrary(from: try await NotebookStore.prepareBackup(at: zip))
        store.saveNow()
        XCTAssertEqual(NotebookStore().notebooks.flatMap(\.sections).map(\.name), ["Plans", "Thesis", "Diary"])
    }

    // MARK: Failed saves

    func testFailedSaveIsReportedAndBlocksBackup() async throws {
        let store = makeStore()
        XCTAssertNil(store.saveError)
        let sections = package(store.notebooks[0]).appendingPathComponent("Sections")
        try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: sections.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sections.path) }
        store.updatePage { $0.body = "new text" }
        store.saveNow()
        XCTAssertNotNil(store.saveError)
        do {
            try await store.createBackup(to: sandbox.appendingPathComponent("b.zip"))
            XCTFail("a backup without the latest changes must not look successful")
        } catch { XCTAssertTrue(error is BackupError) }

        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sections.path)
        store.saveNow()
        XCTAssertNil(store.saveError)
        XCTAssertEqual(NotebookStore().notebooks[0].sections[0].pages[0].body, "new text")
    }

    // MARK: Quick page switches and saves

    private struct Host: View {
        @ObservedObject var store: NotebookStore
        var body: some View { Group { if let page = store.currentPage { FreeformPage(page: page) } }.environmentObject(store) }
    }
    private func textViews(in view: NSView) -> [JotvellaTextView] { ((view as? JotvellaTextView).map { [$0] } ?? []) + view.subviews.flatMap(textViews) }
    private func spin(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
    private func rich(_ page: NotePage) -> NSAttributedString? {
        (page.contentBlocks.first?.richTextData ?? page.richTextData).flatMap { try? NSAttributedString(data: $0, options: [:], documentAttributes: nil) }
    }
    private func boldText(_ text: NSAttributedString?) -> String {
        var result = ""
        guard let text else { return result }
        text.enumerateAttribute(.font, in: NSRange(location: 0, length: text.length)) { font, range, _ in
            if (font as? NSFont)?.fontDescriptor.symbolicTraits.contains(.bold) == true { result += (text.string as NSString).substring(with: range) }
        }
        return result
    }

    /// Opens page A (bold word), types, then runs `leave` before the editor's typing pause has passed.
    private func typeThen(aHasBlocks: Bool, bHasBlocks: Bool, _ leave: (NotebookStore, NotePage) -> Void) throws -> (NotebookStore, NSWindow) {
        let source = NSMutableAttributedString(string: "plain BOLD", attributes: [.font: NSFont.systemFont(ofSize: 15)])
        source.addAttribute(.font, value: NSFont.boldSystemFont(ofSize: 15), range: NSRange(location: 6, length: 4))
        let data = try source.data(from: NSRange(location: 0, length: source.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
        let table = PageContentBlock.tableBlock(PageTable(cells: [["1"]]))
        let a = aHasBlocks ? NotePage(title: "A", contentBlocks: [.textBlock(source.string, richTextData: data), table]) : NotePage(title: "A", body: source.string, richTextData: data)
        let b = bHasBlocks ? NotePage(title: "B", contentBlocks: [.textBlock("B text"), table]) : NotePage(title: "B", body: "B text")
        let store = emptyStore()
        store.notebooks = [Notebook(name: "N", sections: [NoteSection(name: "S", pages: [a, b])])]
        store.selectedNotebook = store.notebooks[0].id; store.selectedSection = store.notebooks[0].sections[0].id; store.selectedPage = a.id
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Host(store: store))
        window.orderFront(nil)
        spin(0.5)
        let editor = try XCTUnwrap(textViews(in: window.contentView!).first)
        window.makeFirstResponder(editor)
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        editor.insertText("typed ", replacementRange: NSRange(location: NSNotFound, length: 0))
        leave(store, b)
        return (store, window)
    }

    func testSwitchingPagesRightAfterTypingKeepsFormattingOnItsOwnPage() throws {
        for (aHasBlocks, bHasBlocks) in [(false, false), (false, true), (true, false), (true, true)] {
            let label = "a blocks \(aHasBlocks), b blocks \(bHasBlocks)"
            let (store, window) = try typeThen(aHasBlocks: aHasBlocks, bHasBlocks: bHasBlocks) { store, b in store.selectedPage = b.id }
            spin(0.6)
            let pages = store.notebooks[0].sections[0].pages
            XCTAssertEqual(rich(pages[0])?.string, "typed plain BOLD", label)
            XCTAssertEqual(boldText(rich(pages[0])), "BOLD", label)
            XCTAssertTrue(rich(pages[1]) == nil || rich(pages[1])?.string == "B text", label)
            store.selectedPage = pages[0].id
            spin(0.5)
            XCTAssertEqual(boldText(textViews(in: window.contentView!).first?.textStorage), "BOLD", label)
            window.orderOut(nil)
        }
    }

    func testNewPageRightAfterTypingStartsEmpty() throws {
        let (store, window) = try typeThen(aHasBlocks: true, bHasBlocks: false) { store, _ in store.addPage() }
        spin(0.6)
        XCTAssertEqual(rich(try XCTUnwrap(store.currentPage))?.string ?? "", "")
        window.orderOut(nil)
    }

    func testSavingRightAfterTypingIncludesFormatting() throws {
        let (_, window) = try typeThen(aHasBlocks: false, bHasBlocks: false) { store, _ in store.saveNow() }
        let saved = try XCTUnwrap(NotebookStore().notebooks.first?.sections.first?.pages.first)
        XCTAssertEqual(saved.body, "typed plain BOLD")
        XCTAssertEqual(rich(saved)?.string, "typed plain BOLD")
        XCTAssertEqual(boldText(rich(saved)), "BOLD")
        window.orderOut(nil)
    }

    func testRichTextSavedForOtherTextIsNotCopied() throws {
        let other = try NSAttributedString(string: "secret").data(from: NSRange(location: 0, length: 6), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
        XCTAssertEqual(PageClipboard.attributedString(for: NotePage(title: "B", body: "B text", richTextData: other)).string, "B text")
    }

    // MARK: Loading does not rewrite text

    func testOpeningTheLibraryLeavesTextAndCodeBlocksAlone() throws {
        let store = makeStore()
        var code = PageContentBlock.textBlock("let x = 1")
        code.isCode = true
        let typed = "Word uses HYPERLINK \"address\" fields, or HYPERLINK \"unclosed and more"
        store.updatePage { $0.contentBlocks = [.textBlock(typed), code] }
        store.saveNow()
        let blocks = try XCTUnwrap(NotebookStore().notebooks.first?.sections.first?.pages.first?.contentBlocks)
        XCTAssertEqual(blocks.map(\.text), [typed, "let x = 1"])
        XCTAssertEqual(blocks.map(\.isCode), [nil, true])
    }
}
