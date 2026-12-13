//! `thumb://localhost/<library-id>/<file-id>/<size-class>?v=<mtime>`
//!
//! Serves cached thumbnails straight to `<img>` tags (no base64 over IPC).
//! Hits are answered from the I/O pool; misses are rendered on the LIFO render
//! pool so whatever is on screen right now is drawn first.

use std::sync::Arc;

use flib_core::thumbs::{Encoded, Lookup, SizeClass};
use tauri::http::{header, Request, Response, StatusCode};
use tauri::{Manager, Runtime, UriSchemeContext, UriSchemeResponder};

use crate::commands::AppState;

pub fn handle<R: Runtime>(ctx: UriSchemeContext<'_, R>, request: Request<Vec<u8>>, responder: UriSchemeResponder) {
    let Some((library_id, file_id, class)) = parse(request.uri().path()) else {
        return responder.respond(status(StatusCode::BAD_REQUEST));
    };
    let state: Arc<AppState> = ctx.app_handle().state::<Arc<AppState>>().inner().clone();
    let render_pool = state.thumb_render.clone();

    state.thumb_io.clone().submit(
        move || {
            let thumbs = match state.thumbs(&library_id) {
                Ok(t) => t,
                Err(_) => return responder.respond(status(StatusCode::NOT_FOUND)),
            };
            match thumbs.lookup(file_id, class) {
                Ok(Lookup::Hit(img)) => responder.respond(image(img)),
                Ok(Lookup::Unavailable) => responder.respond(status(StatusCode::NOT_FOUND)),
                Err(e) => {
                    tracing::warn!(file_id, error = %e, "thumbnail lookup failed");
                    responder.respond(status(StatusCode::INTERNAL_SERVER_ERROR))
                }
                Ok(Lookup::Miss) => {
                    // The responder is moved into whichever closure runs: render or drop.
                    let slot = Arc::new(std::sync::Mutex::new(Some(responder)));
                    let on_drop = Arc::clone(&slot);
                    render_pool.submit(
                        move || {
                            let Some(responder) = slot.lock().expect("lock").take() else { return };
                            match thumbs.generate(file_id, class) {
                                Ok(Some(img)) => responder.respond(image(img)),
                                Ok(None) => responder.respond(status(StatusCode::NOT_FOUND)),
                                Err(e) => {
                                    tracing::warn!(file_id, error = %e, "thumbnail render failed");
                                    responder.respond(status(StatusCode::INTERNAL_SERVER_ERROR))
                                }
                            }
                        },
                        move || {
                            if let Some(responder) = on_drop.lock().expect("lock").take() {
                                responder.respond(status(StatusCode::SERVICE_UNAVAILABLE));
                            }
                        },
                    );
                }
            }
        },
        || {},
    );
}

fn parse(path: &str) -> Option<(String, i64, SizeClass)> {
    let mut parts = path.trim_start_matches('/').split('/');
    let library = parts.next()?.to_owned();
    let file_id = parts.next()?.parse().ok()?;
    let class = SizeClass::from_index(parts.next()?.parse().ok()?)?;
    if parts.next().is_some() || library.is_empty() {
        return None;
    }
    Some((library, file_id, class))
}

fn image(img: Encoded) -> Response<Vec<u8>> {
    Response::builder()
        .header(header::CONTENT_TYPE, img.mime)
        // The URL carries the file's mtime, so a cached response never goes stale.
        .header(header::CACHE_CONTROL, "public, max-age=31536000, immutable")
        .header(header::ACCESS_CONTROL_ALLOW_ORIGIN, "*")
        .body(img.bytes)
        .expect("valid response")
}

fn status(code: StatusCode) -> Response<Vec<u8>> {
    Response::builder()
        .status(code)
        .header(header::ACCESS_CONTROL_ALLOW_ORIGIN, "*")
        .body(Vec::new())
        .expect("valid response")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_paths() {
        let (lib, id, class) = parse("/0b2f/42/1").unwrap();
        assert_eq!((lib.as_str(), id, class), ("0b2f", 42, SizeClass::Large));
        assert!(parse("/lib/42").is_none());
        assert!(parse("/lib/x/0").is_none());
        assert!(parse("/lib/1/9").is_none());
        assert!(parse("/lib/1/0/extra").is_none());
    }
}
