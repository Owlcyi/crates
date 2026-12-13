//! Tauri shell: wires `flib-core` to the webview. Keep logic out of here.

mod commands;
mod thumb_protocol;

use std::sync::Arc;

use commands::AppState;
use flib_core::AppStore;
use tauri::Manager;

pub fn run() {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "info,file_library_lib=debug,flib_core=debug".into()),
        )
        .init();

    tauri::Builder::default()
        .plugin(tauri_plugin_dialog::init())
        .register_asynchronous_uri_scheme_protocol("thumb", thumb_protocol::handle)
        .setup(|app| {
            let data_dir = app.path().app_data_dir()?;
            let store = AppStore::open(&data_dir)?;
            tracing::info!(path = %data_dir.display(), "app data directory");
            app.manage(Arc::new(AppState::new(store)));
            Ok(())
        })
        .invoke_handler(tauri::generate_handler![
            commands::list_libraries,
            commands::create_library,
            commands::open_library,
            commands::rename_library,
            commands::library_stats,
            commands::list_files,
            commands::add_roots,
            commands::remove_root,
            commands::scan_root,
            commands::cancel_scan,
        ])
        .run(tauri::generate_context!())
        .expect("error while running the application");
}
