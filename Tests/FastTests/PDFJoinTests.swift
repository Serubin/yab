import Foundation
import PDFKit
import Testing
@testable import Fast

/// Pages set in a Type 3 font, as Chromium prints the system font: PDFKit's
/// own joining draws such text as outlines.
struct PDFJoinTests {
    /// One page saying "AB" in a font of two drawn boxes, `width` wide.
    private func page(_ width: Int, link: Bool = false) -> Data {
        let words = "BT /F1 24 Tf 40 100 Td (AB) Tj ET"
        let box = "1000 0 0 0 750 750 d1 0 0 750 750 re f"
        let unicode = """
        /CIDInit /ProcSet findresource begin 12 dict begin begincmap
        /CMapName /T def /CMapType 2 def
        1 begincodespacerange <00> <FF> endcodespacerange
        2 beginbfchar <41> <0041> <42> <0042> endbfchar
        endcmap end end
        """
        func stream(_ body: String) -> String { "<< /Length \(body.utf8.count) >>\nstream\n\(body)\nendstream" }
        let objects = [
            "<< /Type /Catalog /Pages 2 0 R /Dests << /top [3 0 R /XYZ 0 200 null] >> >>",
            // The size is the tree's, not the page's.
            "<< /Type /Pages /Count 1 /Kids [3 0 R] /MediaBox [0 0 \(width) 200] >>",
            "<< /Type /Page /Parent 2 0 R /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >>"
                + (link ? " /Annots [8 0 R]" : "") + " >>",
            stream(words),
            "<< /Type /Font /Subtype /Type3 /FontBBox [0 0 750 750] /FontMatrix [0.001 0 0 0.001 0 0]"
                + " /CharProcs << /A 6 0 R /B 6 0 R >> /Encoding << /Type /Encoding /Differences [65 /A /B] >>"
                + " /FirstChar 65 /LastChar 66 /Widths [1000 1000] /Resources << >> /ToUnicode 7 0 R"
                // Without one PDFKit reads no text from the font, joined or not.
                + " /FontDescriptor << /Type /FontDescriptor /FontName /Boxes /Flags 4 /ItalicAngle 0 >> >>",
            stream(box),
            stream(unicode),
            "<< /Type /Annot /Subtype /Link /Rect [40 90 90 130] /Border [0 0 0] /Dest /top /P 3 0 R >>",
        ]
        var out = "%PDF-1.4\n", offsets: [Int] = []
        for (index, object) in objects.enumerated() {
            offsets.append(out.utf8.count)
            out += "\(index + 1) 0 obj\n\(object)\nendobj\n"
        }
        let table = out.utf8.count
        out += "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"
        for offset in offsets { out += String(format: "%010d 00000 n \n", offset) }
        out += "trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(table)\n%%EOF\n"
        return Data(out.utf8)
    }

    private func joined(_ parts: [(String, Data)]) throws -> PDFDocument {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("yab-join-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var files: [(title: String, file: URL)] = []
        for (index, part) in parts.enumerated() {
            let file = folder.appendingPathComponent("\(index).pdf")
            try part.1.write(to: file)
            files.append((part.0, file))
        }
        let book = folder.appendingPathComponent("book.pdf")
        // The copying itself, not PageSave.join, which would fall back.
        try PDFJoin.write(files, to: book)
        return try #require(PDFDocument(data: Data(contentsOf: book)))
    }

    @Test func textInAType3FontSurvivesInOrderAndSize() throws {
        let source = try #require(PDFDocument(data: page(300)))
        try #require(source.page(at: 0)?.string?.contains("AB") == true, "The page has text before it is joined")
        let book = try joined([("First", page(300)), ("Zweites Stück 🙂", page(400))])
        #expect(book.pageCount == 2)
        for (index, width) in [300, 400].enumerated() {
            let page = try #require(book.page(at: index))
            #expect(page.string?.contains("AB") == true, "Text, not outlines")
            #expect(page.bounds(for: .mediaBox).size == CGSize(width: width, height: 200), "The size its page tree gave it")
        }
        let outline = try #require(book.outlineRoot)
        #expect(outline.numberOfChildren == 2)
        #expect(outline.child(at: 0)?.label == "First")
        #expect(outline.child(at: 1)?.label == "Zweites Stück 🙂")
        #expect(outline.child(at: 1)?.destination?.page === book.page(at: 1))
    }

    @Test func aLinkByNameStaysInItsOwnPart() throws {
        let book = try joined([("One", page(300, link: true)), ("Two", page(300, link: true))])
        for index in 0..<2 {
            let page = try #require(book.page(at: index))
            #expect(page.annotations.count == 1)
            let link = try #require(page.annotations.first)
            let place = link.destination ?? (link.action as? PDFActionGoTo)?.destination
            #expect(place?.page === page, "Both parts call their place top")
        }
    }

    @Test func onePartHasNoOutline() throws {
        let book = try joined([("Alone", page(300))])
        #expect(book.pageCount == 1 && book.outlineRoot == nil)
    }
}
