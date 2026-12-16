//! Legacy private source snapshots from older builds, which downloaded whole
//! trees into this cache before offering them to Explorer. Current drag-outs
//! stream on demand and never allocate here; only retirement remains, so a
//! journal written by an older build can still retire its copy safely.
//! Dropping a lease closes its lock but NEVER deletes data; only an explicit
//! retirement with no readers removes the tree.
use fs2::FileExt;
use std::{
    fs::{self, File, OpenOptions},
    io,
    path::{Path, PathBuf},
};

const MARKER: &[u8] = b"HSPTerm Explorer source cache v1\n";
const OWNED_MARKER: &str = "HSPTerm Explorer source cache v2\n";

pub struct ExportSlot {
    directory: PathBuf,
    owner: Option<File>,
}
impl ExportSlot {
    pub fn path(&self) -> PathBuf {
        self.directory.join("payload")
    }

    /// Only paths previously issued by this module are accepted on recovery.
    /// The encrypted task header, not an external drag/drop URI, supplies this.
    pub fn lease(path: &Path) -> io::Result<Self> {
        let directory = path.parent().ok_or_else(invalid)?;
        let root = directory.parent().ok_or_else(invalid)?;
        if path.file_name().and_then(|s| s.to_str()) != Some("payload")
            || !root.is_absolute()
            || !root
                .file_name()
                .and_then(|s| s.to_str())
                .is_some_and(|name| name == root_name())
            || !directory
                .file_name()
                .and_then(|s| s.to_str())
                .is_some_and(|name| {
                    name.strip_prefix("export-").is_some_and(|suffix| {
                        suffix.len() >= 6
                            && suffix.len() <= 64
                            && suffix.bytes().all(|c| c.is_ascii_alphanumeric())
                    })
                })
        {
            return Err(invalid());
        }
        private_directory(root)?;
        let registry = lock_file(&root.join("registry.lock"), false)?;
        registry.lock_exclusive()?;
        private_directory(directory)?;
        let owner = lock_file(&directory.join("owner.lock"), false)?;
        owner.try_lock_exclusive()?;
        let marker = fs::symlink_metadata(directory.join("marker"))?;
        if !marker.is_file()
            || reparse(&marker)
            || marker.len() > 128
            || !valid_marker(&fs::read(directory.join("marker"))?)
        {
            return Err(invalid());
        }
        match fs::symlink_metadata(path) {
            Ok(metadata) if reparse(&metadata) || !(metadata.is_file() || metadata.is_dir()) => {
                return Err(invalid());
            }
            Ok(_) => {}
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => return Err(error),
        }
        Ok(Self {
            directory: directory.to_owned(),
            owner: Some(owner),
        })
    }

    /// Cache-only cleanup. It never takes an Explorer destination pathname and
    /// refuses unexpected sibling files instead of recursively erasing them.
    pub fn remove(&mut self) -> io::Result<()> {
        if self.owner.is_none() {
            return Err(invalid());
        }
        let root = self.directory.parent().ok_or_else(invalid)?;
        private_directory(root)?;
        let registry = lock_file(&root.join("registry.lock"), false)?;
        registry.lock_exclusive()?;
        private_directory(&self.directory)?;
        for entry in fs::read_dir(&self.directory)? {
            let entry = entry?;
            if !["owner.lock", "marker", "payload"]
                .iter()
                .any(|name| entry.file_name() == *name)
            {
                return Err(io::Error::other("导出缓存含未知文件，未清理"));
            }
        }
        match fs::symlink_metadata(self.path()) {
            Ok(metadata) if reparse(&metadata) => return Err(invalid()),
            Ok(metadata) if metadata.is_dir() => fs::remove_dir_all(self.path())?,
            Ok(metadata) if metadata.is_file() => fs::remove_file(self.path())?,
            Ok(_) => return Err(invalid()),
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => return Err(error),
        }
        // Keep the cache-wide lock across Windows handle close/delete. Another
        // cooperating process cannot acquire this source between those steps.
        self.owner.take();
        let result = (|| {
            for name in ["marker", "owner.lock"] {
                match fs::remove_file(self.directory.join(name)) {
                    Ok(()) => {}
                    Err(e) if e.kind() == io::ErrorKind::NotFound => {}
                    Err(e) => return Err(e),
                }
            }
            fs::remove_dir(&self.directory)
        })();
        if result.is_err() {
            // Preserve any surviving lock ownership for explicit retry. An
            // absent directory is a known cleanup result, not another target.
            if self.directory.exists() {
                let owner = lock_file(&self.directory.join("owner.lock"), true)?;
                owner.try_lock_exclusive()?;
                self.owner = Some(owner);
            }
        }
        result
    }
}

fn invalid() -> io::Error {
    io::Error::other("导出源缓存路径、权限或类型不符合预期")
}
fn root_name() -> String {
    #[cfg(unix)]
    {
        format!(
            "hspterm-explorer-cache-v1-{}",
            rustix::process::geteuid().as_raw()
        )
    }
    #[cfg(not(unix))]
    {
        "hspterm-explorer-cache-v1".into()
    }
}
fn reparse(metadata: &fs::Metadata) -> bool {
    if metadata.file_type().is_symlink() {
        return true;
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        metadata.file_attributes() & 0x400 != 0 // FILE_ATTRIBUTE_REPARSE_POINT
    }
    #[cfg(not(windows))]
    {
        false
    }
}
fn private_directory(path: &Path) -> io::Result<()> {
    let metadata = fs::symlink_metadata(path)?;
    if !metadata.is_dir() || reparse(&metadata) {
        return Err(invalid());
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        if metadata.uid() != rustix::process::geteuid().as_raw() || metadata.mode() & 0o077 != 0 {
            return Err(invalid());
        }
    }
    Ok(())
}
fn lock_file(path: &Path, create: bool) -> io::Result<File> {
    if let Ok(metadata) = fs::symlink_metadata(path)
        && (!metadata.is_file() || reparse(&metadata))
    {
        return Err(invalid());
    }
    let mut options = OpenOptions::new();
    options
        .read(true)
        .write(true)
        .create(create)
        .truncate(false);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options
            .mode(0o600)
            .custom_flags(rustix::fs::OFlags::NOFOLLOW.bits() as i32);
    }
    let file = options.open(path)?;
    if !file.metadata()?.is_file() || reparse(&file.metadata()?) {
        return Err(invalid());
    }
    Ok(file)
}
/// Both markers ever written are accepted so every legacy copy can retire.
fn owned_marker(owner: &str) -> io::Result<Vec<u8>> {
    if owner.len() != 32
        || !owner
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    {
        return Err(invalid());
    }
    Ok(format!("{OWNED_MARKER}{owner}\n").into_bytes())
}
fn valid_marker(bytes: &[u8]) -> bool {
    if bytes == MARKER {
        return true;
    }
    let Ok(text) = std::str::from_utf8(bytes) else {
        return false;
    };
    text.strip_prefix(OWNED_MARKER)
        .and_then(|s| s.strip_suffix('\n'))
        .is_some_and(|owner| owned_marker(owner).is_ok())
}

/// Creates the on-disk shape of a legacy snapshot; fixtures only.
#[cfg(test)]
fn allocate_legacy(base: &Path) -> io::Result<ExportSlot> {
    if !base.is_absolute() {
        return Err(invalid());
    }
    let base = fs::canonicalize(base)?;
    let root = base.join(root_name());
    let builder = fs::DirBuilder::new();
    #[cfg(unix)]
    let mut builder = builder;
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(0o700);
    }
    match builder.create(&root) {
        Ok(()) => {}
        Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {}
        Err(e) => return Err(e),
    }
    private_directory(&root)?;
    let registry = lock_file(&root.join("registry.lock"), true)?;
    registry.lock_exclusive()?;
    let mut slots = tempfile::Builder::new();
    slots.prefix("export-");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        slots.permissions(fs::Permissions::from_mode(0o700));
    }
    let directory = slots.tempdir_in(root)?;
    let owner = lock_file(&directory.path().join("owner.lock"), true)?;
    owner.try_lock_exclusive()?;
    let mut marker = OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(directory.path().join("marker"))?;
    use io::Write;
    marker.write_all(MARKER)?;
    marker.sync_all()?;
    Ok(ExportSlot {
        directory: directory.keep(),
        owner: Some(owner),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn partial_trees_survive_drop_but_are_exclusively_leased_and_explicitly_retired() {
        let base = tempfile::tempdir().unwrap();
        let slot = allocate_legacy(base.path()).unwrap();
        let path = slot.path();
        fs::create_dir(&path).unwrap();
        fs::create_dir(path.join("空目录")).unwrap();
        fs::write(path.join("partial"), b"private fixture").unwrap();
        assert!(ExportSlot::lease(&path).is_err());
        drop(slot);
        assert_eq!(fs::read(path.join("partial")).unwrap(), b"private fixture");
        let mut leased = ExportSlot::lease(&path).unwrap();
        leased.remove().unwrap();
        assert!(!path.exists());
    }
    #[test]
    fn unknown_siblings_and_foreign_paths_are_never_deleted() {
        let base = tempfile::tempdir().unwrap();
        let mut slot = allocate_legacy(base.path()).unwrap();
        fs::write(slot.directory.join("unknown"), b"preserve").unwrap();
        assert!(slot.remove().is_err());
        assert!(slot.directory.join("unknown").exists());
        assert!(ExportSlot::lease(&base.path().join("payload")).is_err());
    }
    #[test]
    fn owned_markers_of_older_builds_still_lease_and_retire() {
        let base = tempfile::tempdir().unwrap();
        let slot = allocate_legacy(base.path()).unwrap();
        let directory = slot.directory.clone();
        drop(slot);
        let owner = format!("{}{}", "0123456789abcdef", "0123456789abcdef");
        fs::write(directory.join("marker"), format!("{OWNED_MARKER}{owner}\n")).unwrap();
        let mut leased = ExportSlot::lease(&directory.join("payload")).unwrap();
        leased.remove().unwrap();
        assert!(!directory.exists());
        let slot = allocate_legacy(base.path()).unwrap();
        let directory = slot.directory.clone();
        drop(slot);
        fs::write(directory.join("marker"), format!("{OWNED_MARKER}nothex\n")).unwrap();
        assert!(ExportSlot::lease(&directory.join("payload")).is_err());
    }
}
