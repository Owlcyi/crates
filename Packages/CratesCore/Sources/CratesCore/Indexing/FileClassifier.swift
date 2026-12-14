import UniformTypeIdentifiers

/// The coarse kind stored in `files.kind` and used for filtering and icons.
/// The raw values are the strings the legacy app writes and filters on.
public enum FileKind: String, Sendable, CaseIterable {
    case image, video, audio, pdf, document, spreadsheet, presentation, code, font, archive, model, package, other
}

/// Decides a file's kind and Uniform Type Identifier from its extension.
///
/// The extension table comes first, so a file gets the same kind whichever app indexed it. Where the
/// table has no answer, the system's type database (UTType) is asked, which knows every type an
/// installed app declares: "m4b" becomes audio, "webarchive" a document, where the legacy app said
/// "other". The UTI is stored in `files.uti`, a column the legacy app left empty.
struct FileClassifier: Sendable {
    struct Classification: Hashable, Sendable {
        let kind: FileKind
        let typeIdentifier: String?
    }

    func classify(extension ext: String) -> Classification {
        let type = ext.isEmpty ? nil : UTType(filenameExtension: ext).flatMap { $0.isDynamic ? nil : $0 }
        let kind = Self.table[ext] ?? type.map(Self.kind(conformingTo:)) ?? .other
        return Classification(kind: kind, typeIdentifier: type?.identifier)
    }

    private static func kind(conformingTo type: UTType) -> FileKind {
        let rules: [(UTType, FileKind)] = [
            (.pdf, .pdf), (.image, .image), (.movie, .video), (.audio, .audio),
            (.spreadsheet, .spreadsheet), (.presentation, .presentation), (.font, .font),
            (.sourceCode, .code), (.script, .code), (.archive, .archive), (.diskImage, .archive),
            (.threeDContent, .model), (.package, .package), (.text, .document), (.compositeContent, .document),
        ]
        return rules.first { type.conforms(to: $0.0) }?.1 ?? .other
    }

    /// The legacy app's extension table (`kinds.rs`), kept as the first source of truth.
    private static let table: [String: FileKind] = {
        var table: [String: FileKind] = [:]
        func add(_ kind: FileKind, _ extensions: String) {
            for ext in extensions.split(separator: " ") { table[String(ext)] = kind }
        }
        add(.image, "jpg jpeg jfif png gif webp heic heif avif tif tiff bmp svg ico icns psd raw dng cr2 cr3 nef arw orf rw2 raf jxl exr hdr ai eps kra xcf afphoto afdesign pxd pxm")
        add(.video, "mov mp4 m4v mkv webm avi wmv flv mpg mpeg 3gp mts m2ts hevc braw")
        add(.audio, "mp3 wav aiff aif flac m4a aac ogg opus wma mid midi caf alac")
        add(.pdf, "pdf")
        add(.document, "doc docx pages odt rtf rtfd txt md markdown tex epub mobi typ org")
        add(.spreadsheet, "xls xlsx numbers ods csv tsv")
        add(.presentation, "ppt pptx key odp")
        add(.code, "c h cpp hpp cc rs py js mjs ts tsx jsx java kt swift m go rb php cs lua sh zsh json yaml yml toml xml html css scss sql ipynb r dart vue svelte")
        add(.font, "ttf otf woff woff2 ttc dfont")
        add(.archive, "zip rar 7z tar gz tgz bz2 xz zst dmg iso pkg")
        add(.model, "obj fbx stl 3mf blend usdz usd gltf glb 3ds")
        for ext in IndexingRules.standard.packageExtensions where table[ext] == nil {
            table[ext] = .package
        }
        return table
    }()
}
