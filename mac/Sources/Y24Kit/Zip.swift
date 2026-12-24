import Compression
import Foundation

/// Reads members of a ZIP file (an EPUB) without unpacking it to disk.
struct Zip {
    struct Failure: LocalizedError { let errorDescription: String? }
    struct Entry { let offset: Int, packed: Int, size: Int, method: Int }
    private let bytes: Data
    private(set) var names: [String] = []
    private(set) var entries: [String: Entry] = [:]

    init(_ url: URL) throws { try self.init(data: Data(contentsOf: url, options: .mappedIfSafe)) }

    init(data: Data) throws {
        bytes = data
        // The directory's position is in a record at the very end, before an optional comment.
        var end = data.count - 22
        while end >= 0, data.count - end <= 65_557, try u32(end) != 0x0605_4b50 { end -= 1 }
        guard end >= 0, data.count - end <= 65_557 else { throw Failure(errorDescription: "EPUB 파일이 아니거나 끝부분이 잘렸습니다") }
        var at = try u32(end + 16)
        for _ in 0..<(try u16(end + 10)) {
            guard try u32(at) == 0x0201_4b50 else { throw Failure(errorDescription: "EPUB 안의 파일 목록이 손상됐습니다") }
            let nameSize = try u16(at + 28)
            let name = String(decoding: try slice(at + 46, nameSize), as: UTF8.self)
            if !name.hasSuffix("/") {
                if entries[name] == nil { names.append(name) }
                entries[name] = Entry(offset: try u32(at + 42), packed: try u32(at + 20), size: try u32(at + 24), method: try u16(at + 10))
            }
            at += 46 + nameSize + (try u16(at + 30)) + (try u16(at + 32))
        }
    }

    func data(_ name: String) throws -> Data {
        guard let e = entries[name] else { throw Failure(errorDescription: "EPUB 안에 \(name) 파일이 없습니다") }
        let start = e.offset + 30 + (try u16(e.offset + 26)) + (try u16(e.offset + 28))
        let packed = try slice(start, e.packed)
        if e.method == 0 { return Data(packed) }
        guard e.method == 8, e.size <= 512 << 20 else { throw Failure(errorDescription: "\(name)의 압축 방식을 읽을 수 없습니다") }
        if e.size == 0 { return Data() }
        var out = Data(count: e.size)
        let n = out.withUnsafeMutableBytes { to in packed.withUnsafeBytes { from in
            from.isEmpty ? 0 : compression_decode_buffer(to.bindMemory(to: UInt8.self).baseAddress!, e.size,
                                                         from.bindMemory(to: UInt8.self).baseAddress!, e.packed, nil, COMPRESSION_ZLIB)
        } }
        guard n == e.size else { throw Failure(errorDescription: "\(name)이 손상됐습니다") }
        return out
    }

    private func slice(_ at: Int, _ count: Int) throws -> Data {
        guard at >= 0, count >= 0, at + count <= bytes.count else { throw Failure(errorDescription: "EPUB 파일이 잘렸습니다") }
        return bytes[(bytes.startIndex + at)..<(bytes.startIndex + at + count)]
    }
    private func u16(_ at: Int) throws -> Int { let s = try slice(at, 2), i = s.startIndex; return Int(s[i]) | Int(s[i + 1]) << 8 }
    private func u32(_ at: Int) throws -> Int { try u16(at) | (try u16(at + 2)) << 16 }
}
