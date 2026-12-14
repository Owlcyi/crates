//! Map file extensions to coarse media kinds used for filtering and icons.

/// Directories with these extensions are macOS packages: shown as a single file,
/// never descended into (e.g. a `.photoslibrary` holds 100k internal files).
const PACKAGE_EXTS: &[&str] = &[
    "app", "bundle", "framework", "plugin", "kext", "photoslibrary", "musiclibrary", "tvlibrary",
    "rtfd", "pages", "key", "numbers", "logicx", "band", "fcpbundle", "xcodeproj", "xcworkspace",
    "playground", "scriptd", "sketch", "lrlibrary", "lrdata", "imovielibrary", "dmgpart",
];

pub fn is_package_ext(ext: &str) -> bool {
    PACKAGE_EXTS.contains(&ext)
}

/// Lower-cased extension without the dot, or "" if none.
pub fn ext_of(name: &str) -> String {
    match name.rsplit_once('.') {
        Some((stem, ext)) if !stem.is_empty() && !ext.is_empty() && ext.len() <= 16 => ext.to_ascii_lowercase(),
        _ => String::new(),
    }
}

pub fn kind_for_ext(ext: &str) -> &'static str {
    match ext {
        "jpg" | "jpeg" | "jfif" | "png" | "gif" | "webp" | "heic" | "heif" | "avif" | "tif" | "tiff"
        | "bmp" | "svg" | "ico" | "icns" | "psd" | "raw" | "dng" | "cr2" | "cr3" | "nef" | "arw"
        | "orf" | "rw2" | "raf" | "jxl" | "exr" | "hdr" | "ai" | "eps" | "kra" | "xcf" | "afphoto"
        | "afdesign" | "pxd" | "pxm" => "image",
        "mov" | "mp4" | "m4v" | "mkv" | "webm" | "avi" | "wmv" | "flv" | "mpg" | "mpeg" | "3gp"
        | "mts" | "m2ts" | "hevc" | "braw" => "video",
        "mp3" | "wav" | "aiff" | "aif" | "flac" | "m4a" | "aac" | "ogg" | "opus" | "wma" | "mid"
        | "midi" | "caf" | "alac" => "audio",
        "pdf" => "pdf",
        "doc" | "docx" | "pages" | "odt" | "rtf" | "rtfd" | "txt" | "md" | "markdown" | "tex"
        | "epub" | "mobi" | "typ" | "org" => "document",
        "xls" | "xlsx" | "numbers" | "ods" | "csv" | "tsv" => "spreadsheet",
        "ppt" | "pptx" | "key" | "odp" => "presentation",
        "c" | "h" | "cpp" | "hpp" | "cc" | "rs" | "py" | "js" | "mjs" | "ts" | "tsx" | "jsx" | "java"
        | "kt" | "swift" | "m" | "go" | "rb" | "php" | "cs" | "lua" | "sh" | "zsh" | "json" | "yaml"
        | "yml" | "toml" | "xml" | "html" | "css" | "scss" | "sql" | "ipynb" | "r" | "dart" | "vue"
        | "svelte" => "code",
        "ttf" | "otf" | "woff" | "woff2" | "ttc" | "dfont" => "font",
        "zip" | "rar" | "7z" | "tar" | "gz" | "tgz" | "bz2" | "xz" | "zst" | "dmg" | "iso" | "pkg" => "archive",
        "obj" | "fbx" | "stl" | "3mf" | "blend" | "usdz" | "usd" | "gltf" | "glb" | "3ds" => "model",
        e if is_package_ext(e) => "package",
        _ => "other",
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn extensions() {
        assert_eq!(ext_of("Photo.JPG"), "jpg");
        assert_eq!(ext_of(".bashrc"), "");
        assert_eq!(ext_of("archive.tar.gz"), "gz");
        assert_eq!(ext_of("noext"), "");
        assert_eq!(kind_for_ext("heic"), "image");
        assert_eq!(kind_for_ext("key"), "presentation");
        assert_eq!(kind_for_ext("app"), "package");
        assert_eq!(kind_for_ext("zzz"), "other");
    }
}
