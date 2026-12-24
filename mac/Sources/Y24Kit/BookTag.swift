import Foundation

/// What the viewer calls a book it opened.
public struct BookName: Equatable, Sendable {
    public var title: String, author: String
    public init(title: String, author: String) {
        self.title = title.trimmingCharacters(in: .whitespacesAndNewlines); self.author = author.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// A PDF's title and author, kept with the file as extended attributes, so they survive a new start of the app
/// and a move of the file. The contents and the name of the file stay as they are.
enum BookTag {
    private static let title = "local.y24.seoga.title", author = "local.y24.seoga.author"
    static func write(_ n: BookName, to path: String) { put(title, n.title, path); put(author, n.author, path) }
    static func read(_ path: String) -> BookName { BookName(title: get(title, path), author: get(author, path)) }

    private static func put(_ key: String, _ value: String, _ path: String) {
        let d = Array(value.utf8)
        if !d.isEmpty { setxattr(path, key, d, d.count, 0, 0) }
    }
    private static func get(_ key: String, _ path: String) -> String {
        var d = [UInt8](repeating: 0, count: 4096)
        let n = getxattr(path, key, &d, d.count, 0, 0)
        return n > 0 ? String(decoding: d[..<n], as: UTF8.self) : ""
    }
}

/// A title as a file name, without the characters that file systems reserve; nil when nothing is left.
func fileName(for title: String) -> String? {
    var n = String(title.precomposedStringWithCanonicalMapping.map { "/:\\\0".contains($0) || $0.isNewline ? "-" : $0 }).trimmingCharacters(in: CharacterSet(charactersIn: ". "))
    while n.utf8.count > 200 { n.removeLast() }
    return n.isEmpty ? nil : n
}
/// Whether this is the name `rename` gives a file of that title, with or without a number behind it.
func isNamed(_ file: URL, for title: String) -> Bool {
    guard let n = fileName(for: title) else { return false }
    let stem = file.deletingPathExtension().lastPathComponent
    return stem == n || stem.hasPrefix(n) && stem.dropFirst(n.count).wholeMatch(of: /\ \(\d+\)/) != nil
}
/// Gives a saved PDF its title as file name and returns the new path. A file that is already there is never replaced.
func rename(_ path: String, to title: String) throws -> String {
    guard let name = fileName(for: title) else { return path }
    let folder = (path as NSString).deletingLastPathComponent
    for n in 1..<1000 {
        let to = "\(folder)/\(name)\(n == 1 ? "" : " (\(n))").pdf"
        if renamex_np(path, to, UInt32(RENAME_EXCL)) == 0 { return to }
        if errno != EEXIST { break }
    }
    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
}
