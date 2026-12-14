//! Thumbnail generation with macOS QuickLook (QLThumbnailGenerator).
//! Covers every type the system or an installed app can preview: photos (incl.
//! HEIC/RAW), PDF, video, Office/iWork, fonts, 3D… and falls back to the
//! file's Finder icon. Reads the file only; never writes to it.

use std::path::Path;
use std::sync::mpsc;
use std::time::Duration;

use block2::RcBlock;
use objc2::rc::autoreleasepool;
use objc2::AllocAnyThread;
use objc2_app_kit::{NSBitmapImageFileType, NSBitmapImageRep, NSImageCompressionFactor};
use objc2_core_foundation::CGSize;
use objc2_foundation::{NSDictionary, NSError, NSNumber, NSString, NSURL};
use objc2_quick_look_thumbnailing::{
    QLThumbnailGenerationRequest, QLThumbnailGenerationRequestRepresentationTypes, QLThumbnailGenerator,
    QLThumbnailRepresentation, QLThumbnailRepresentationType,
};

use super::Encoded;

const TIMEOUT: Duration = Duration::from_secs(20);

/// Extensions whose thumbnails keep transparency (encoded as PNG, not JPEG).
const ALPHA_EXTS: &[&str] = &["png", "gif", "webp", "svg", "ico", "icns", "tif", "tiff", "psd", "ai", "eps", "heic"];

pub fn generate(path: &Path, max_px: u32, ext: &str) -> Result<Encoded, String> {
    let path_str = path.to_str().ok_or("path is not valid UTF-8")?;
    let keep_alpha = ALPHA_EXTS.contains(&ext);
    let (tx, rx) = mpsc::channel::<Result<Encoded, String>>();

    autoreleasepool(|_| {
        let url = NSURL::fileURLWithPath(&NSString::from_str(path_str));
        let size = CGSize { width: max_px as f64, height: max_px as f64 };
        // SAFETY: plain Objective-C initialiser with valid arguments.
        let request = unsafe {
            QLThumbnailGenerationRequest::initWithFileAtURL_size_scale_representationTypes(
                QLThumbnailGenerationRequest::alloc(),
                &url,
                size,
                1.0,
                QLThumbnailGenerationRequestRepresentationTypes::All,
            )
        };
        let handler = RcBlock::new(move |rep: *mut QLThumbnailRepresentation, err: *mut NSError| {
            // SAFETY: QuickLook passes either a valid representation or nil.
            let result = match unsafe { rep.as_ref() } {
                Some(rep) => autoreleasepool(|_| encode(rep, keep_alpha)),
                None => Err(unsafe { err.as_ref() }
                    .map(|e| e.localizedDescription().to_string())
                    .unwrap_or_else(|| "no thumbnail".into())),
            };
            let _ = tx.send(result);
        });
        // SAFETY: the handler is retained by QuickLook until it's called.
        unsafe {
            QLThumbnailGenerator::sharedGenerator().generateBestRepresentationForRequest_completionHandler(&request, &handler);
        }
    });

    rx.recv_timeout(TIMEOUT).map_err(|_| "QuickLook timed out".to_string())?
}

fn encode(rep: &QLThumbnailRepresentation, keep_alpha: bool) -> Result<Encoded, String> {
    // SAFETY: simple property reads on a valid representation.
    let (kind, cg) = unsafe { (rep.r#type(), rep.CGImage()) };
    let bitmap = NSBitmapImageRep::initWithCGImage(NSBitmapImageRep::alloc(), &cg);
    let is_icon = kind == QLThumbnailRepresentationType::Icon;

    let (file_type, ext, mime) = if is_icon || keep_alpha {
        (NSBitmapImageFileType::PNG, "png", "image/png")
    } else {
        (NSBitmapImageFileType::JPEG, "jpg", "image/jpeg")
    };
    let quality = NSNumber::new_f64(0.82);
    // SAFETY: NSImageCompressionFactor is a valid key; value is an NSNumber as documented.
    let data = unsafe {
        let props = NSDictionary::from_slices(&[NSImageCompressionFactor], &[quality.as_ref()]);
        bitmap.representationUsingType_properties(file_type, &props)
    }
    .ok_or("could not encode thumbnail")?;
    Ok(Encoded { bytes: data.to_vec(), ext, mime })
}
