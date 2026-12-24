import Foundation

/// The files to hand over when books are shared. A PDF the core named with a bare number goes out under the book's title,
/// as a copy (which on APFS takes no extra room); the file on the shelf keeps its name.
@MainActor public func shareFiles(_ books: [Book], in folder: URL = shareFolder) throws -> [URL] {
    let place = folder.appending(path: UUID().uuidString)
    return try books.compactMap { b in
        guard let u = b.url else { return nil }
        guard b.kind == .pdf, isNameless(u.lastPathComponent), b.title != pdfTitle(u.lastPathComponent) else { return u }
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        guard let name = fileName(for: b.title) else { return u }
        var to = place.appending(path: name + ".pdf"), n = 2
        while FileManager.default.fileExists(atPath: to.path) { to = place.appending(path: "\(name) (\(n)).pdf"); n += 1 }
        try FileManager.default.copyItem(at: u, to: to)
        return to
    }
}
/// Copies made for sharing. Another app may still be reading them, so they are removed only at the next start.
public let shareFolder = FileManager.default.temporaryDirectory.appending(path: "local.y24.seoga.share")
