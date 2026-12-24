import AuditLog
import IMAP
import Policy

/// The one place where a folder's name goes from one module's type to another's. The text is passed on
/// byte for byte, so a role is always asked about the folder that is opened.
enum FolderNames {
    /// `nil` for a name that isn't readable text or that no role could hold. Such a folder is never
    /// visible, not even to a role with every folder.
    static func forPolicy(_ name: IMAP.FolderName) -> Policy.FolderName? {
        name.text.flatMap { try? Policy.FolderName($0) }
    }

    /// `nil` if IMAP can't express the name, so there is no such folder.
    static func forMailbox(_ name: Policy.FolderName) -> IMAP.FolderName? {
        try? IMAP.FolderName(name.description, encoding: .modifiedUTF7)
    }

    static func forLog(_ name: Policy.FolderName) throws(AuditLogError) -> AuditRecord.FolderName {
        try AuditRecord.FolderName(name.description)
    }
}
