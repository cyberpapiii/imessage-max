import Foundation
import MCP

struct TypedAttachmentContent {
    var detail: (any Encodable & Sendable)?
    var blocks: [Tool.Content]
}

/// A file get_attachment has found on disk and may read.
struct AttachmentFile {
    let rowId: Int
    let path: String
    let type: AttachmentType
    let uti: String?
    let mimeType: String?
    let totalBytes: Int64?
    let displayName: String
}
