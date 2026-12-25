import CoreGraphics
import Foundation

/// PDFs one after another in a new file, each page's own objects copied as
/// they are.
///
/// PDFKit writes a document its pages were inserted into by drawing them
/// again, and draws a Type 3 font, which is how Chromium embeds the system
/// font, as outlines: the pages look right and hold no text to find, select
/// or copy. Here nothing is drawn, so the fonts and the text go along. Left
/// behind are the parts' tags, bookmarks and form dictionaries, which belong
/// to a whole document.
final class PDFJoin {
    /// A part this can't copy: encrypted, or packed in a way Core Graphics
    /// doesn't open.
    struct Unsupported: Error {}

    private enum Waiting {
        case dictionary(CGPDFDictionaryRef)
        case stream(CGPDFStreamRef)
    }

    private var out = Data("%PDF-1.7\n%\u{E2}\u{E3}\n".utf8)
    /// Where each object begins, the first one's number being 1.
    private var offsets: [Int] = []
    private var pages: [Int] = []

    // The part being copied: what has a number already, by the object Core
    // Graphics keeps for it, and what is still to be written.
    private var numbers: [OpaquePointer: Int] = [:]
    private var waiting: [(number: Int, object: Waiting)] = []
    private var destinations: CGPDFDictionaryRef?

    static func write(_ parts: [(title: String, file: URL)], to file: URL) throws {
        try PDFJoin().joined(parts).write(to: file, options: .atomic)
    }

    private func joined(_ parts: [(title: String, file: URL)]) throws -> Data {
        let catalog = reserve(), tree = reserve()
        var entries: [(title: String, page: Int, top: CGFloat)] = []
        for part in parts {
            guard let document = CGPDFDocument(part.file as CFURL), document.numberOfPages > 0, !document.isEncrypted,
                  let first = document.page(at: 1) else { throw Unsupported() }
            let start = pages.count
            try copy(document, under: tree)
            entries.append((part.title, pages[start], first.getBoxRect(.mediaBox).maxY))
        }
        put(tree, "<< /Type /Pages /Count \(pages.count) /Kids [\(pages.map { "\($0) 0 R" }.joined(separator: " "))] >>")
        var root = "<< /Type /Catalog /Pages \(tree) 0 R"
        if parts.count > 1 { root += " /Outlines \(outline(entries)) 0 R" }
        put(catalog, root + " >>")
        return finished(catalog)
    }

    private func copy(_ document: CGPDFDocument, under tree: Int) throws {
        numbers = [:]
        waiting = []
        destinations = nil
        if let catalog = document.catalog {
            var found: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(catalog, "Dests", &found) { destinations = found }
        }
        // Every page has its number before any is written: a link may point
        // forward.
        var own: [(number: Int, page: CGPDFDictionaryRef)] = []
        for index in 1...document.numberOfPages {
            guard let page = document.page(at: index)?.dictionary, numbers[page.rawValue] == nil else { throw Unsupported() }
            let number = reserve()
            numbers[page.rawValue] = number
            own.append((number, page))
        }
        pages += own.map(\.number)
        // Kept until all of it is written: the pointers are the document's.
        try withExtendedLifetime(document) {
            for (number, page) in own {
                let said = try self.page(page, under: tree)
                put(number, said)
            }
            while let next = waiting.popLast() {
                switch next.object {
                case .dictionary(let dictionary):
                    let said = try body(dictionary)
                    put(next.number, said)
                case .stream(let stream): try put(next.number, stream)
                }
            }
        }
    }

    // MARK: - what is copied

    /// What a page takes from the pages above it when it has none itself.
    private static let inherited = ["Resources", "MediaBox", "CropBox", "Rotate"]

    private func page(_ page: CGPDFDictionaryRef, under tree: Int) throws -> String {
        var extra = " /Parent \(tree) 0 R"
        for key in Self.inherited {
            var above: CGPDFDictionaryRef? = page
            // A broken file's pages may go round: no real tree is this deep.
            for _ in 0..<64 {
                guard let here = above else { break }
                var object: CGPDFObjectRef?
                if CGPDFDictionaryGetObject(here, key, &object), let object {
                    let value = try text(object)
                    extra += " /\(key) \(value)"
                    break
                }
                var up: CGPDFDictionaryRef?
                above = CGPDFDictionaryGetDictionary(here, "Parent", &up) ? up : nil
            }
        }
        return try body(page, without: Set(Self.inherited + ["Parent", "B"]), extra: extra)
    }

    private func body(_ dictionary: CGPDFDictionaryRef, without skipped: Set<String> = [], extra: String = "") throws -> String {
        var said = "<<"
        let jumps = name(dictionary, "S") == "GoTo"
        for (key, object) in Self.entries(dictionary) where !skipped.contains(key) {
            // Numbers into the part's tag tree, which stays behind.
            if key == "StructParents" || key == "StructParent" { continue }
            let named = key == "Dest" || (key == "D" && jumps)
            let value = try text(named ? destination(object) : object)
            said += " " + Self.name(key) + " " + value
        }
        return said + extra + " >>"
    }

    private static func entries(_ dictionary: CGPDFDictionaryRef) -> [(String, CGPDFObjectRef)] {
        var found: [(String, CGPDFObjectRef)] = []
        CGPDFDictionaryApplyBlock(dictionary, { key, object, _ in
            found.append((String(cString: key), object))
            return true
        }, nil)
        return found
    }

    /// A link's place by name, as the place itself: two parts may use one name.
    private func destination(_ object: CGPDFObjectRef) -> CGPDFObjectRef {
        guard let destinations else { return object }
        var key: String?
        switch CGPDFObjectGetType(object) {
        case .name:
            var name: UnsafePointer<CChar>?
            if CGPDFObjectGetValue(object, .name, &name), let name { key = String(cString: name) }
        case .string:
            key = Self.bytes(object).map { String(decoding: $0, as: UTF8.self) }
        default: break
        }
        guard let key else { return object }
        var place: CGPDFObjectRef?
        guard CGPDFDictionaryGetObject(destinations, key, &place), let place else { return object }
        var wrapped: CGPDFDictionaryRef?
        if CGPDFObjectGetType(place) == .dictionary, CGPDFObjectGetValue(place, .dictionary, &wrapped), let wrapped {
            var inner: CGPDFObjectRef?
            if CGPDFDictionaryGetObject(wrapped, "D", &inner), let inner { return inner }
        }
        return place
    }

    private func text(_ object: CGPDFObjectRef, depth: Int = 0) throws -> String {
        guard depth < 64 else { throw Unsupported() }
        switch CGPDFObjectGetType(object) {
        case .null:
            return "null"
        case .boolean:
            var value: CGPDFBoolean = 0
            guard CGPDFObjectGetValue(object, .boolean, &value) else { throw Unsupported() }
            return value == 0 ? "false" : "true"
        case .integer:
            var value: CGPDFInteger = 0
            guard CGPDFObjectGetValue(object, .integer, &value) else { throw Unsupported() }
            return "\(value)"
        case .real:
            var value: CGPDFReal = 0
            guard CGPDFObjectGetValue(object, .real, &value), value.isFinite else { throw Unsupported() }
            return Self.number(value)
        case .name:
            var value: UnsafePointer<CChar>?
            guard CGPDFObjectGetValue(object, .name, &value), let value else { throw Unsupported() }
            return Self.name(String(cString: value))
        case .string:
            guard let bytes = Self.bytes(object) else { throw Unsupported() }
            return Self.hex(bytes)
        case .array:
            var value: CGPDFArrayRef?
            guard CGPDFObjectGetValue(object, .array, &value), let value else { throw Unsupported() }
            var said = "["
            for index in 0..<CGPDFArrayGetCount(value) {
                var item: CGPDFObjectRef?
                guard CGPDFArrayGetObject(value, index, &item), let item else { said += " null"; continue }
                let next = try text(item, depth: depth + 1)
                said += " " + next
            }
            return said + " ]"
        case .dictionary:
            var value: CGPDFDictionaryRef?
            guard CGPDFObjectGetValue(object, .dictionary, &value), let value else { throw Unsupported() }
            if let number = numbers[value.rawValue] { return "\(number) 0 R" }
            // The part's own page tree, reached by a way round its pages:
            // none of it is in the new file.
            if let type = name(value, "Type"), type == "Page" || type == "Pages" { return "null" }
            let number = try self.number(for: value.rawValue, .dictionary(value))
            return "\(number) 0 R"
        case .stream:
            var value: CGPDFStreamRef?
            guard CGPDFObjectGetValue(object, .stream, &value), let value else { throw Unsupported() }
            if let number = numbers[value.rawValue] { return "\(number) 0 R" }
            let number = try self.number(for: value.rawValue, .stream(value))
            return "\(number) 0 R"
        @unknown default:
            throw Unsupported()
        }
    }

    private func number(for pointer: OpaquePointer, _ object: Waiting) throws -> Int {
        // Far past any page: a file going round in new objects ends here.
        guard offsets.count < 2_000_000 else { throw Unsupported() }
        let number = reserve()
        numbers[pointer] = number
        waiting.append((number, object))
        return number
    }

    private func name(_ dictionary: CGPDFDictionaryRef, _ key: String) -> String? {
        var value: UnsafePointer<CChar>?
        guard CGPDFDictionaryGetName(dictionary, key, &value), let value else { return nil }
        return String(cString: value)
    }

    /// A stream as Core Graphics opens it: unpacked, but for a photograph,
    /// which stays the JPEG it is.
    private func put(_ number: Int, _ stream: CGPDFStreamRef) throws {
        guard let dictionary = CGPDFStreamGetDictionary(stream) else { throw Unsupported() }
        var format = CGPDFDataFormat.raw
        guard let copied = CGPDFStreamCopyData(stream, &format) else { throw Unsupported() }
        var data = copied as Data
        var extra = ""
        let filter = try last(dictionary, "Filter")
        if format == .raw {
            // Fax and JBIG2 pictures may come back still packed.
            if let filter, ["/CCITTFaxDecode", "/JBIG2Decode", "/Crypt"].contains(filter) { throw Unsupported() }
            if let packed = Self.packed(data), packed.count < data.count {
                data = packed
                extra = " /Filter /FlateDecode"
            }
        } else {
            guard let filter else { throw Unsupported() }
            extra = " /Filter \(filter)"
            if let how = try last(dictionary, "DecodeParms"), how != "null" { extra += " /DecodeParms \(how)" }
        }
        let head = try body(dictionary, without: ["Length", "Filter", "DecodeParms", "DL"], extra: extra + " /Length \(data.count)")
        offsets[number - 1] = out.count
        out.append(Data("\(number) 0 obj\n\(head)\nstream\n".utf8))
        out.append(data)
        out.append(Data("\nendstream\nendobj\n".utf8))
    }

    /// One value, or the last of a list: the filter nearest the picture.
    private func last(_ dictionary: CGPDFDictionaryRef, _ key: String) throws -> String? {
        var object: CGPDFObjectRef?
        guard CGPDFDictionaryGetObject(dictionary, key, &object), let object else { return nil }
        var list: CGPDFArrayRef?
        guard CGPDFObjectGetType(object) == .array, CGPDFObjectGetValue(object, .array, &list), let list else { return try text(object) }
        let count = CGPDFArrayGetCount(list)
        var item: CGPDFObjectRef?
        guard count > 0, CGPDFArrayGetObject(list, count - 1, &item), let item else { return nil }
        return try text(item)
    }

    // MARK: - what is written

    private func reserve() -> Int {
        offsets.append(0)
        return offsets.count
    }

    private func put(_ number: Int, _ body: String) {
        offsets[number - 1] = out.count
        out.append(Data("\(number) 0 obj\n\(body)\nendobj\n".utf8))
    }

    /// An entry a part, at the top of its first page.
    private func outline(_ entries: [(title: String, page: Int, top: CGFloat)]) -> Int {
        let root = reserve()
        let numbers = entries.map { _ in reserve() }
        for (index, entry) in entries.enumerated() {
            var title: [UInt8] = [0xFE, 0xFF]
            for unit in entry.title.utf16 {
                title.append(UInt8(unit >> 8))
                title.append(UInt8(unit & 0xFF))
            }
            var said = "<< /Title " + Self.hex(title)
            said += " /Parent \(root) 0 R /Dest [\(entry.page) 0 R /XYZ 0 \(Self.number(entry.top)) null]"
            if index > 0 { said += " /Prev \(numbers[index - 1]) 0 R" }
            if index + 1 < numbers.count { said += " /Next \(numbers[index + 1]) 0 R" }
            put(numbers[index], said + " >>")
        }
        put(root, "<< /Type /Outlines /First \(numbers[0]) 0 R /Last \(numbers[numbers.count - 1]) 0 R /Count \(numbers.count) >>")
        return root
    }

    private func finished(_ catalog: Int) -> Data {
        let table = out.count
        // Twenty bytes a line, its end included.
        var said = "xref\n0 \(offsets.count + 1)\n0000000000 65535 f \n"
        for offset in offsets {
            let digits = String(offset)
            said += String(repeating: "0", count: max(0, 10 - digits.count)) + digits + " 00000 n \n"
        }
        said += "trailer\n<< /Size \(offsets.count + 1) /Root \(catalog) 0 R >>\nstartxref\n\(table)\n%%EOF\n"
        out.append(Data(said.utf8))
        return out
    }

    /// Never with an exponent, which PDF doesn't read.
    private static func number(_ value: CGFloat) -> String {
        var said = String(format: "%.8f", locale: Locale(identifier: "en_US_POSIX"), Double(value))
        while said.hasSuffix("0") { said.removeLast() }
        if said.hasSuffix(".") { said.removeLast() }
        return said == "-0" ? "0" : said
    }

    private static func name(_ value: String) -> String {
        var said = "/"
        for byte in value.utf8 {
            let plain = byte > 0x20 && byte < 0x7F && !"#/%()<>[]{}".utf8.contains(byte)
            said += plain ? String(UnicodeScalar(byte)) : "#" + pair(byte)
        }
        return said
    }

    private static func bytes(_ object: CGPDFObjectRef) -> [UInt8]? {
        var value: CGPDFStringRef?
        guard CGPDFObjectGetValue(object, .string, &value), let value else { return nil }
        let count = CGPDFStringGetLength(value)
        guard count > 0, let start = CGPDFStringGetBytePtr(value) else { return [] }
        return Array(UnsafeBufferPointer(start: start, count: count))
    }

    private static func hex(_ bytes: [UInt8]) -> String { "<" + bytes.map(pair).joined() + ">" }

    private static func pair(_ byte: UInt8) -> String {
        let digits = String(byte, radix: 16, uppercase: true)
        return digits.count == 1 ? "0" + digits : digits
    }

    /// Zlib's wrapping round what Foundation packs, which leaves it out.
    private static func packed(_ data: Data) -> Data? {
        guard data.count > 64, let raw = try? (data as NSData).compressed(using: .zlib) else { return nil }
        var a: UInt32 = 1, b: UInt32 = 0
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var index = 0
            while index < bytes.count {
                // As many as fit before the sums could overflow.
                let end = min(index + 5552, bytes.count)
                while index < end { a &+= UInt32(bytes[index]); b &+= a; index += 1 }
                a %= 65521
                b %= 65521
            }
        }
        let sum = (b << 16) | a
        var whole = Data([0x78, 0x9C])
        whole.append(raw as Data)
        whole.append(contentsOf: [UInt8(sum >> 24), UInt8((sum >> 16) & 0xFF), UInt8((sum >> 8) & 0xFF), UInt8(sum & 0xFF)])
        return whole
    }
}
