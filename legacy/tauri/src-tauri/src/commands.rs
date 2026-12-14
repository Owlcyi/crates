//! IPC commands. Each runs its blocking SQLite work off the main thread.
//! Keep names and payloads in sync with `src/lib/api.ts`.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

use flib_core::model::{FilePage, FileQuery, LibraryStats, LibrarySummary, RootInfo, ScanProgress};
use flib_core::thumbs::{Pool, Thumbs};
use flib_core::{AppStore, Error, Library};
use tauri::ipc::Channel;
use tauri::State;

/// Shared app state: the registry, opened libraries, and running scans.
pub struct AppState {
    pub store: AppStore,
    libraries: Mutex<HashMap<String, Library>>,
    thumbs: Mutex<HashMap<String, Arc<Thumbs>>>,
    scans: Mutex<HashMap<(String, i64), Arc<AtomicBool>>>,
    /// Cache lookups: fast, so a separate pool keeps hits from waiting behind renders.
    pub thumb_io: Pool,
    /// QuickLook renders: newest first, bounded.
    pub thumb_render: Pool,
}

impl AppState {
    pub fn new(store: AppStore) -> Self {
        let cpus = std::thread::available_parallelism().map(|n| n.get()).unwrap_or(4);
        Self {
            store,
            libraries: Mutex::default(),
            thumbs: Mutex::default(),
            scans: Mutex::default(),
            thumb_io: Pool::new("thumb-io", 4, 2_000),
            thumb_render: Pool::new("thumb-render", (cpus / 2).clamp(2, 6), 240),
        }
    }

    pub fn thumbs(&self, library_id: &str) -> Result<Arc<Thumbs>, Error> {
        if let Some(t) = self.thumbs.lock().expect("lock").get(library_id) {
            return Ok(Arc::clone(t));
        }
        // Make sure migrations ran before touching the database.
        let lib = self.library(library_id)?;
        let t = Arc::new(Thumbs::new(lib.db_path())?);
        self.thumbs.lock().expect("lock").insert(library_id.to_owned(), Arc::clone(&t));
        Ok(t)
    }

    fn library(&self, id: &str) -> Result<Library, Error> {
        if let Some(lib) = self.libraries.lock().expect("lock").get(id) {
            return Ok(lib.clone());
        }
        let lib = Library::open(self.store.library_db_path(id)?)?;
        self.libraries.lock().expect("lock").insert(id.to_owned(), lib.clone());
        Ok(lib)
    }
}

type S<'a> = State<'a, Arc<AppState>>;

async fn blocking<T, F>(state: &Arc<AppState>, f: F) -> Result<T, Error>
where
    T: Send + 'static,
    F: FnOnce(&AppState) -> Result<T, Error> + Send + 'static,
{
    let state = Arc::clone(state);
    tauri::async_runtime::spawn_blocking(move || f(&state))
        .await
        .map_err(|e| Error::Invalid(format!("background task failed: {e}")))?
}

// ------------------------------------------------------------------ libraries

#[tauri::command]
pub async fn list_libraries(state: S<'_>) -> Result<Vec<LibrarySummary>, Error> {
    blocking(&state, |s| s.store.list_libraries()).await
}

#[tauri::command]
pub async fn create_library(state: S<'_>, name: String) -> Result<LibrarySummary, Error> {
    blocking(&state, move |s| s.store.create_library(&name)).await
}

#[tauri::command]
pub async fn open_library(state: S<'_>, id: String) -> Result<LibrarySummary, Error> {
    blocking(&state, move |s| s.store.open_library(&id)).await
}

#[tauri::command]
pub async fn rename_library(state: S<'_>, id: String, name: String) -> Result<(), Error> {
    blocking(&state, move |s| s.store.rename_library(&id, &name)).await
}

// ------------------------------------------------------------------ contents

#[tauri::command]
pub async fn library_stats(state: S<'_>, library_id: String) -> Result<LibraryStats, Error> {
    blocking(&state, move |s| s.library(&library_id)?.stats()).await
}

#[tauri::command]
pub async fn list_files(state: S<'_>, library_id: String, query: FileQuery) -> Result<FilePage, Error> {
    blocking(&state, move |s| s.library(&library_id)?.list_files(&query)).await
}

#[tauri::command]
pub async fn add_roots(state: S<'_>, library_id: String, paths: Vec<PathBuf>) -> Result<Vec<RootInfo>, Error> {
    blocking(&state, move |s| s.library(&library_id)?.add_roots(&paths)).await
}

/// Removes the folder's records from the library. Never touches files on disk.
#[tauri::command]
pub async fn remove_root(state: S<'_>, library_id: String, root_id: i64) -> Result<(), Error> {
    blocking(&state, move |s| {
        if let Some(flag) = s.scans.lock().expect("lock").get(&(library_id.clone(), root_id)) {
            flag.store(true, Ordering::Relaxed);
        }
        s.library(&library_id)?.remove_root(root_id)
    })
    .await
}

/// Scan a folder, streaming progress over `on_progress`. One scan per folder at a time.
#[tauri::command]
pub async fn scan_root(
    state: S<'_>,
    library_id: String,
    root_id: i64,
    on_progress: Channel<ScanProgress>,
) -> Result<ScanProgress, Error> {
    let key = (library_id.clone(), root_id);
    let cancel = {
        let mut scans = state.scans.lock().expect("lock");
        if scans.contains_key(&key) {
            return Err(Error::Invalid("this folder is already being scanned".into()));
        }
        let flag = Arc::new(AtomicBool::new(false));
        scans.insert(key.clone(), flag.clone());
        flag
    };
    let result = blocking(&state, move |s| {
        s.library(&library_id)?.scan_root(root_id, &cancel, &mut |p| {
            let _ = on_progress.send(p.clone());
        })
    })
    .await;
    state.scans.lock().expect("lock").remove(&key);
    result
}

#[tauri::command]
pub fn cancel_scan(state: S<'_>, library_id: String, root_id: i64) {
    if let Some(flag) = state.scans.lock().expect("lock").get(&(library_id, root_id)) {
        flag.store(true, Ordering::Relaxed);
    }
}
