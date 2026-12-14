import AppKit
import CratesCore
import SwiftUI
import UniformTypeIdentifiers

// How core values are shown. Kept out of CratesCore, which knows nothing about presentation.

extension FileKind {
    /// Plural, for totals ("Images").
    var displayName: String {
        switch self {
        case .image: String(localized: "Images")
        case .video: String(localized: "Videos")
        case .audio: String(localized: "Audio")
        case .pdf: String(localized: "PDFs")
        case .document: String(localized: "Documents")
        case .spreadsheet: String(localized: "Spreadsheets")
        case .presentation: String(localized: "Presentations")
        case .code: String(localized: "Code")
        case .font: String(localized: "Fonts")
        case .archive: String(localized: "Archives")
        case .model: String(localized: "3D Models")
        case .package: String(localized: "Packages")
        case .other: String(localized: "Other")
        }
    }

    /// Singular, for one file's kind ("Image").
    var singularName: String {
        switch self {
        case .image: String(localized: "Image")
        case .video: String(localized: "Video")
        case .audio: String(localized: "Audio")
        case .pdf: String(localized: "PDF Document")
        case .document: String(localized: "Document")
        case .spreadsheet: String(localized: "Spreadsheet")
        case .presentation: String(localized: "Presentation")
        case .code: String(localized: "Source Code")
        case .font: String(localized: "Font")
        case .archive: String(localized: "Archive")
        case .model: String(localized: "3D Model")
        case .package: String(localized: "Package")
        case .other: String(localized: "Other")
        }
    }

    var symbol: String {
        switch self {
        case .image: "photo"
        case .video: "film"
        case .audio: "waveform"
        case .pdf: "doc.richtext"
        case .document: "doc.text"
        case .spreadsheet: "tablecells"
        case .presentation: "rectangle.on.rectangle.angled"
        case .code: "chevron.left.forwardslash.chevron.right"
        case .font: "textformat"
        case .archive: "archivebox"
        case .model: "cube"
        case .package: "shippingbox"
        case .other: "doc"
        }
    }

    /// One hue per kind, used for the overview's kinds bar and the kind dots.
    var tint: Color {
        switch self {
        case .image: .blue
        case .video: .purple
        case .audio: .pink
        case .pdf: .red
        case .document: .indigo
        case .spreadsheet: .green
        case .presentation: .orange
        case .code: .teal
        case .font: .brown
        case .archive: .yellow
        case .model: .mint
        case .package: .cyan
        case .other: .gray
        }
    }
}

extension LibraryRoot {
    var symbol: String {
        switch status {
        case .online: isRemovable ? "externaldrive" : "folder"
        case .offline: "externaldrive.badge.xmark"
        case .missing: "questionmark.folder"
        }
    }

    var statusDescription: String {
        switch status {
        case .online: String(localized: "Available")
        case .offline: String(localized: "Drive not connected")
        case .missing: String(localized: "Folder not found")
        }
    }
}

extension ScanProgress {
    /// While a scan runs.
    var progressDescription: String {
        switch phase {
        case .locating: String(localized: "Looking for the folder…")
        case .walking: String(localized: "Reading folders… \(filesSeen.formatted()) files")
        case .saving: String(localized: "Saving \(filesSeen.formatted()) files…")
        default: resultDescription
        }
    }

    /// When a scan has ended.
    var resultDescription: String {
        switch phase {
        case .cancelled: return String(localized: "Scan stopped")
        case .volumeUnavailable: return String(localized: "Drive not connected")
        case .folderMissing: return String(localized: "Folder not found")
        default:
            let changes = [
                (added, String(localized: "added")), (updated, String(localized: "updated")),
                (relinked, String(localized: "moved or renamed")), (missing, String(localized: "missing")),
            ].filter { $0.0 > 0 }.map { "\($0.0.formatted()) \($0.1)" }
            var text = changes.isEmpty ? String(localized: "Up to date") : changes.joined(separator: ", ")
            if unreadableFolders > 0 { text += " · " + inflected("^[\(unreadableFolders) folder](inflect: true) unreadable") }
            return text
        }
    }
}

extension LibrarySummary {
    var isAvailable: Bool {
        if case .available = status { true } else { false }
    }

    /// Why a library can't be opened, if it can't.
    var unavailableReason: String? {
        switch status {
        case .available: nil
        case .missing: String(localized: "Library database is missing")
        case .newerSchema: String(localized: "Created by a newer version of Crates")
        case .unreadable: String(localized: "Can’t be read")
        }
    }
}

/// Finder icons, one lookup per type: `NSWorkspace` returns the icon the system shows for a type,
/// including those that installed apps declare.
@MainActor
enum FileIcon {
    private static var cache: [String: NSImage] = [:]
    /// Keyed by the stored UTI, or by the extension when there is none, so a row never asks
    /// Launch Services for a type it already resolved.
    private static var fileCache: [String: NSImage] = [:]

    static func image(for file: FileItem) -> NSImage {
        let key = file.typeIdentifier ?? "." + file.fileExtension.lowercased()
        if let cached = fileCache[key] { return cached }
        let type = file.typeIdentifier.flatMap(UTType.init) ?? UTType(filenameExtension: file.fileExtension) ?? .data
        let icon = image(for: type)
        fileCache[key] = icon
        return icon
    }

    static var folder: NSImage { image(for: .folder) }

    static func image(for type: UTType) -> NSImage {
        if let cached = cache[type.identifier] { return cached }
        let icon = NSWorkspace.shared.icon(for: type)
        cache[type.identifier] = icon
        return icon
    }
}

/// Crates' mark: the app icon's blue, as a rounded tile. Identifies the library in the sidebar,
/// the overview and the picker.
struct LibraryMark: View {
    var size: CGFloat = 28

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
            .fill(LinearGradient(colors: [Color(red: 0.37, green: 0.55, blue: 1), Color(red: 0.23, green: 0.31, blue: 0.85)],
                                 startPoint: .top, endPoint: .bottom))
            .overlay {
                Image(systemName: "photo.stack.fill")
                    .font(.system(size: size * 0.5, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

extension Int64 {
    var fileSize: String { formatted(.byteCount(style: .file)) }
}

/// A localized string with automatic grammar agreement applied: `^[\(count) file](inflect: true)`
/// becomes "1 file" or "2 files". Only `AttributedString` runs the inflection; `String(localized:)`
/// would return the markup unchanged.
func inflected(_ value: String.LocalizationValue) -> String {
    String(AttributedString(localized: value).characters)
}
