use serde::{Deserialize, Serialize};

/// A library as listed in the app registry (`app.db`).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct LibrarySummary {
    pub id: String,
    pub name: String,
    pub created_at: i64,
    pub last_opened_at: Option<i64>,
    pub file_count: i64,
    pub tag_count: i64,
}

/// A folder (root) that belongs to a library.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct RootInfo {
    pub id: i64,
    pub name: String,
    /// Best-known absolute path (last mount point + relative path).
    pub path: String,
    /// online | offline | missing
    pub status: String,
    pub file_count: i64,
    pub volume_label: Option<String>,
    pub is_removable: bool,
    pub last_scanned_at: Option<i64>,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct LibraryStats {
    pub total: i64,
    pub untagged: i64,
    pub missing: i64,
    pub by_kind: std::collections::BTreeMap<String, i64>,
    pub roots: Vec<RootInfo>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct FileRow {
    pub id: i64,
    pub root_id: i64,
    pub name: String,
    pub ext: String,
    pub kind: String,
    pub path: String,
    pub size: i64,
    pub mtime: i64,
    pub added_at: i64,
    pub width: Option<i64>,
    pub height: Option<i64>,
    pub duration_ms: Option<i64>,
    pub rating: i64,
    pub status: String,
    pub tag_ids: Vec<i64>,
}

/// Where to look. Mirrors the UI's `Source` type.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(tag = "type", rename_all = "camelCase")]
pub enum Source {
    All,
    Recent,
    Untagged,
    Missing,
    Kind { kind: String },
    Root { id: i64 },
    Tag { id: i64 },
    Collection { id: i64 },
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum SortKey {
    Name,
    Mtime,
    AddedAt,
    Size,
    Kind,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FileQuery {
    pub source: Source,
    #[serde(default)]
    pub text: String,
    pub sort: SortKey,
    pub ascending: bool,
    pub offset: i64,
    pub limit: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FilePage {
    pub total: i64,
    pub offset: i64,
    pub items: Vec<FileRow>,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum ScanPhase {
    Walking,
    Saving,
    Done,
    Offline,
    Cancelled,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ScanProgress {
    pub root_id: i64,
    pub phase: ScanPhase,
    pub scanned: u64,
    pub added: u64,
    pub updated: u64,
    pub relinked: u64,
    pub missing: u64,
    pub errors: u64,
    pub elapsed_ms: u64,
}
