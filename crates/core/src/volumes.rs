//! Volume identity. Roots are anchored to a volume UUID plus a path relative to
//! the volume, so an external drive that remounts at a different path
//! (`/Volumes/Photos 1`) is still recognised (ARCHITECTURE.md §2.6).

use std::path::{Path, PathBuf};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VolumeInfo {
    /// Stable identifier: the filesystem UUID, or a fallback fingerprint.
    pub uuid: String,
    /// Path prefix that `rel_path`s are relative to.
    pub mount_path: PathBuf,
    pub label: String,
    pub is_removable: bool,
}

impl VolumeInfo {
    /// Split an absolute path into (volume, path relative to the volume).
    pub fn split(path: &Path) -> std::io::Result<(VolumeInfo, PathBuf)> {
        let vol = volume_for(path)?;
        let rel = path
            .strip_prefix(&vol.mount_path)
            .map(Path::to_path_buf)
            .unwrap_or_else(|_| path.strip_prefix("/").unwrap_or(path).to_path_buf());
        Ok((vol, rel))
    }
}

/// Find where a root lives now. Tries the last known mount point first, then
/// every mounted volume, and accepts a candidate only if its volume UUID matches.
pub fn resolve(uuid: &str, last_mount: Option<&Path>, rel: &Path) -> Option<(PathBuf, VolumeInfo)> {
    let mut candidates: Vec<PathBuf> = Vec::new();
    if let Some(m) = last_mount {
        candidates.push(m.to_path_buf());
    }
    candidates.push(PathBuf::from("/"));
    if let Ok(dir) = std::fs::read_dir("/Volumes") {
        candidates.extend(dir.flatten().map(|e| e.path()));
    }
    candidates.into_iter().find_map(|mount| {
        let abs = mount.join(rel);
        if !abs.is_dir() {
            return None;
        }
        let vol = volume_for(&abs).ok()?;
        (vol.uuid == uuid).then_some((abs, vol))
    })
}

#[cfg(target_os = "macos")]
pub fn volume_for(path: &Path) -> std::io::Result<VolumeInfo> {
    use std::ffi::{CStr, CString};
    use std::os::unix::ffi::OsStrExt;

    let c_path = CString::new(path.as_os_str().as_bytes())
        .map_err(|_| std::io::Error::new(std::io::ErrorKind::InvalidInput, "path contains NUL"))?;

    // SAFETY: statfs fills a caller-owned struct; we check the return code.
    let mut sfs: libc::statfs = unsafe { std::mem::zeroed() };
    if unsafe { libc::statfs(c_path.as_ptr(), &mut sfs) } != 0 {
        return Err(std::io::Error::last_os_error());
    }
    // SAFETY: f_mntonname is a NUL-terminated C string written by the kernel.
    let mnt = unsafe { CStr::from_ptr(sfs.f_mntonname.as_ptr()) };
    let real_mount = PathBuf::from(std::ffi::OsStr::from_bytes(mnt.to_bytes()));

    let uuid = volume_uuid(mnt).unwrap_or_else(|| {
        // No UUID (some FAT/network volumes): fingerprint by name + capacity.
        format!("fp:{}:{}", real_mount.display(), sfs.f_blocks as u64 * sfs.f_bsize as u64)
    });

    // The Data volume is firmlinked into "/" (e.g. /Users), so paths under it
    // don't start with "/System/Volumes/Data". Treat "/" as the prefix then.
    let mount_path = if path.starts_with(&real_mount) { real_mount.clone() } else { PathBuf::from("/") };
    let is_removable = real_mount.starts_with("/Volumes/");
    let label = if is_removable {
        real_mount.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default()
    } else {
        "Macintosh HD".to_owned()
    };
    Ok(VolumeInfo { uuid, mount_path, label, is_removable })
}

#[cfg(target_os = "macos")]
fn volume_uuid(mount: &std::ffi::CStr) -> Option<String> {
    #[repr(C)]
    struct AttrList {
        bitmapcount: u16,
        reserved: u16,
        commonattr: u32,
        volattr: u32,
        dirattr: u32,
        fileattr: u32,
        forkattr: u32,
    }
    #[repr(C, packed(4))]
    struct UuidBuf {
        length: u32,
        uuid: [u8; 16],
    }
    extern "C" {
        fn getattrlist(
            path: *const libc::c_char,
            attr_list: *mut AttrList,
            attr_buf: *mut libc::c_void,
            attr_buf_size: libc::size_t,
            options: libc::c_ulong,
        ) -> libc::c_int;
    }
    const ATTR_BIT_MAP_COUNT: u16 = 5;
    const ATTR_VOL_INFO: u32 = 0x8000_0000;
    const ATTR_VOL_UUID: u32 = 0x0004_0000;

    let mut req = AttrList {
        bitmapcount: ATTR_BIT_MAP_COUNT,
        reserved: 0,
        commonattr: 0,
        volattr: ATTR_VOL_INFO | ATTR_VOL_UUID,
        dirattr: 0,
        fileattr: 0,
        forkattr: 0,
    };
    let mut buf = UuidBuf { length: 0, uuid: [0; 16] };
    // SAFETY: buffers are correctly sized and owned; the kernel writes at most `size_of::<UuidBuf>()`.
    let rc = unsafe {
        getattrlist(
            mount.as_ptr(),
            &mut req,
            (&mut buf as *mut UuidBuf).cast(),
            std::mem::size_of::<UuidBuf>(),
            0,
        )
    };
    let bytes = buf.uuid;
    if rc != 0 || bytes == [0; 16] {
        return None;
    }
    let h: String = bytes.iter().map(|b| format!("{b:02X}")).collect();
    Some(format!("{}-{}-{}-{}-{}", &h[0..8], &h[8..12], &h[12..16], &h[16..20], &h[20..32]))
}

#[cfg(not(target_os = "macos"))]
pub fn volume_for(_path: &Path) -> std::io::Result<VolumeInfo> {
    Ok(VolumeInfo { uuid: "local".into(), mount_path: PathBuf::from("/"), label: "Local".into(), is_removable: false })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn temp_dir_resolves_to_its_own_volume() {
        let tmp = tempfile::tempdir().unwrap();
        let abs = tmp.path().canonicalize().unwrap();
        let (vol, rel) = VolumeInfo::split(&abs).unwrap();
        assert!(!vol.uuid.is_empty());
        assert_eq!(vol.mount_path.join(&rel), abs);
        let (found, vol2) = resolve(&vol.uuid, Some(&vol.mount_path), &rel).expect("resolves");
        assert_eq!(found, abs);
        assert_eq!(vol2.uuid, vol.uuid);
        assert!(resolve("no-such-volume", None, &rel).is_none());
    }
}
