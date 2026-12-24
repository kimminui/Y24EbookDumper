import Foundation
import PDFKit

/// The title and author a PDF states about itself: in its information fields, or else in its XMP metadata.
/// Nothing is guessed from the pages.
func pdfMetadata(_ d: PDFDocument) -> (title: String, author: String) {
    let a = d.documentAttributes ?? [:]
    func field(_ k: PDFDocumentAttribute) -> String { (a[k] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
    var title = field(.titleAttribute), author = field(.authorAttribute)
    if title.isEmpty || author.isEmpty, let x = xmp(d) {
        func value(_ name: String) -> String {
            // Foundation's XPath cannot test a namespace, so that is done here.
            let holders = ((try? x.nodes(forXPath: "//*[local-name()='\(name)']")) ?? []).filter { $0.uri == "http://purl.org/dc/elements/1.1/" || $0.name == "dc:" + name }
            let n = holders.first.flatMap { try? $0.nodes(forXPath: ".//*[local-name()='li']") } ?? []
            let all = n.compactMap { $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            return name == "title" ? all.first ?? "" : all.joined(separator: ", ")
        }
        if title.isEmpty { title = value("title") }
        if author.isEmpty { author = value("creator") }
    }
    // Some files only carry the name of the document they were made from, or of the computer's account.
    if title.firstMatch(of: /(?i)\.(indd|pdf|hwpx?|docx?|qxp|ai)$|^untitled|^제목 ?없음|^Microsoft Word/) != nil { title = "" }
    if author.wholeMatch(of: /(?i)user|admin|administrator|owner|사용자/) != nil { author = "" }
    return (title, author)
}

/// The metadata of the document as a whole; pictures inside may carry their own, which says nothing about the book.
private func xmp(_ d: PDFDocument) -> XMLDocument? {
    var s: CGPDFStreamRef?, format = CGPDFDataFormat.raw
    guard let c = d.documentRef?.catalog, CGPDFDictionaryGetStream(c, "Metadata", &s), let s, let data = CGPDFStreamCopyData(s, &format) else { return nil }
    return try? XMLDocument(data: data as Data, options: .nodeLoadExternalEntitiesNever)
}
