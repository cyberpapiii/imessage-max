import Foundation
import MCP

/// The blocks for one attachment type, plus the fields that type adds to the
/// metadata block.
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
