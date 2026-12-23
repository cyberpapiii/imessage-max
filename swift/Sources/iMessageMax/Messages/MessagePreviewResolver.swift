import Foundation

enum MessagePreviewResolver {
    static let unsent = "[Unsent]"

    static func messageSummary(text: String?, maxLength: Int, attachmentTypes: [AttachmentType]) -> String {
        if let formatted = SummaryPreviewFormatter.formattedTextPreview(text: text, maxLength: maxLength) {
            return formatted
        }

        return SummaryPreviewFormatter.attachmentPlaceholder(for: attachmentTypes)
    }

    static func attachmentTypesByMessage(
        db: Database,
        messageIds: [Int64]
    ) throws -> [Int64: [AttachmentType]] {
        try MessageAnnotations.attachmentsByMessage(db: db, messageIds: messageIds).mapValues { attachments in
            attachments.map { AttachmentType.from(mimeType: $0.mimeType, uti: $0.uti) }
        }
    }
}
