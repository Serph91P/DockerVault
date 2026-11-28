use super::{OPERATOR_SOURCE, OperatorRequest, Request};
use dockervault_core::filters::Filters;
use nix::{
    dir::Dir,
    fcntl::{AtFlags, OFlag, OpenHow, ResolveFlag, open, openat, openat2, readlinkat},
    sys::stat::{Mode, SFlag, fstatat, mkdirat},
    unistd::{UnlinkatFlags, linkat, unlinkat},
};
use std::{
    cell::{OnceCell, RefCell},
    collections::HashMap,
    fs::File,
    io::{self, Read, Seek, Write},
    os::fd::AsRawFd,
    os::unix::{
        ffi::{OsStrExt, OsStringExt},
        fs::MetadataExt,
    },
    path::{Component, Path, PathBuf},
};

/// The unlinked private spool keeps only one skipped path in memory during replay.
pub struct Report {
    skipped: Option<File>,
    count: u64,
}

impl Report {
    pub fn skipped_count(&self) -> u64 {
        self.count
    }

    pub fn skipped_files(&mut self) -> io::Result<impl Iterator<Item = io::Result<PathBuf>> + '_> {
        use std::io::Seek;
        let mut remaining = self.count;
        let file = self
            .skipped
            .as_mut()
            .ok_or_else(|| invalid("No skipped report spool"))?;
        file.rewind()?;
        Ok(std::iter::from_fn(move || {
            if remaining == 0 {
                return None;
            }
            remaining -= 1;
            Some((|| {
                let mut length = [0u8; 4];
                file.read_exact(&mut length)?;
                let mut path = vec![0; u32::from_be_bytes(length) as usize];
                file.read_exact(&mut path)?;
                Ok(std::ffi::OsString::from_vec(path).into())
            })())
        }))
    }

    fn push(&mut self, path: &Path) -> io::Result<()> {
        let bytes = path.as_os_str().as_bytes();
        let length = u32::try_from(bytes.len()).map_err(|_| invalid("Skipped path is too long"))?;
        let file = self
            .skipped
            .as_mut()
            .ok_or_else(|| io::Error::other("Operator archive contains unreadable files"))?;
        file.write_all(&length.to_be_bytes())?;
        file.write_all(bytes)?;
        self.count += 1;
        Ok(())
    }
}

/// The binary supplies its fixed /backups directory capability; never a caller-selected output root.
pub fn create_archive(
    request: &Request,
    backups: &File,
    cancel: &dyn Fn() -> bool,
) -> io::Result<Report> {
    check(cancel)?;

    // Freeze all approved source directory capabilities before creating any output.
    let mut sources = Vec::new();
    for (name, path) in &request.sources {
        let real = std::fs::canonicalize(path)?;
        let mut approved = real.starts_with("/var/lib/docker/volumes")
            || real.starts_with("/var/lib/docker/overlay2");
        for prefix in &request.allowed_sources {
            if real.starts_with(std::fs::canonicalize(prefix)?) {
                approved = true;
            }
        }
        if !approved {
            return Err(invalid("Source is outside allowed prefixes"));
        }
        let root = File::from(open(Path::new("/"), directory_flags(), Mode::empty())?);
        let source = descend(&root, real.strip_prefix("/").unwrap())?;
        let filters = request.filters_for(name).map_err(invalid)?;
        sources.push((name.as_str(), source, path.as_path(), filters));
    }
    write_archive(request, backups, &sources, cancel)
}

/// Archive a pinned directory; the request path is a report label, not opened here.
pub fn create_archive_from_directory(
    request: &Request,
    directory: &File,
    backups: &File,
    cancel: &dyn Fn() -> bool,
) -> io::Result<Report> {
    let [(name, original)] = request.sources.as_slice() else {
        return Err(invalid("Expected one pinned source"));
    };
    if !directory.metadata()?.is_dir() {
        return Err(invalid("Source is not a directory"));
    }
    let filters = request.filters_for(name).map_err(invalid)?;
    write_archive(
        request,
        backups,
        &[(name, directory.try_clone()?, original, filters)],
        cancel,
    )
}

pub fn archive_private(
    request: &Request,
    source: &File,
    spool: &File,
    cancel: &dyn Fn() -> bool,
) -> io::Result<File> {
    let [(name, path)] = request.sources.as_slice() else {
        return Err(invalid("Expected one pinned source"));
    };
    if !source.metadata()?.is_dir() {
        return Err(invalid("Source is not a directory"));
    }
    check(cancel)?;
    let mut output = anonymous(spool)?;
    let links = OnceCell::new();
    let filters = request.filters_for(name).map_err(invalid)?;
    let report = pack(
        request.compress,
        &[(name, source.try_clone()?, path, filters)],
        &|| {
            if links.get().is_none() {
                let _ = links.set(Stage::new(spool)?);
            }
            Ok(links.get().expect("link stage initialized") as &dyn Links)
        },
        Some(anonymous(spool)?),
        &mut output,
        cancel,
        false,
    )?;
    if report.skipped_count() != 0 {
        return Err(io::Error::other("Archive source contains unreadable files"));
    }
    output.rewind()?;
    Ok(output)
}

/// Return the same opened directory whose mount identity and flags were verified.
pub fn open_operator_source() -> io::Result<File> {
    let parent = File::from(open("/mnt", directory_flags(), Mode::empty())?);
    let leaf = Path::new(OPERATOR_SOURCE)
        .file_name()
        .expect("fixed mount name");
    let source = File::from(openat(&parent, leaf, directory_flags(), Mode::empty())?);
    if mount_id(&source)? == mount_id(&parent)?
        || !nix::sys::statvfs::fstatvfs(&source)?
            .flags()
            .contains(nix::sys::statvfs::FsFlags::ST_RDONLY)
    {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "Operator source is not a read-only mount",
        ));
    }
    Ok(source)
}

fn mount_id(file: &File) -> io::Result<u64> {
    std::fs::read_to_string(format!("/proc/self/fdinfo/{}", file.as_raw_fd()))?
        .lines()
        .find_map(|line| {
            line.strip_prefix("mnt_id:")
                .and_then(|id| id.trim().parse().ok())
        })
        .ok_or_else(|| invalid("Missing opened mount identity"))
}

pub fn stream_operator_archive(
    request: &OperatorRequest,
    output: &mut impl Write,
    cancel: &dyn Fn() -> bool,
) -> io::Result<()> {
    let source = open_operator_source()?;
    let path = Path::new(OPERATOR_SOURCE);
    let name = path
        .file_name()
        .and_then(|name| name.to_str())
        .expect("fixed archive root");
    let filters = Filters::new(
        request.include_paths.as_deref().unwrap_or_default(),
        request.exclude_paths.as_deref().unwrap_or_default(),
    );
    let links = PrivateLinks::default();
    pack(
        request.compress,
        &[(name, source, path, filters)],
        &|| Ok(&links as &dyn Links),
        None,
        output,
        cancel,
        true,
    )?;
    Ok(())
}

fn anonymous(directory: &File) -> io::Result<File> {
    Ok(File::from(openat(
        directory,
        ".",
        OFlag::O_TMPFILE | OFlag::O_RDWR | OFlag::O_CLOEXEC,
        Mode::S_IRUSR | Mode::S_IWUSR,
    )?))
}

fn write_archive(
    request: &Request,
    backups: &File,
    sources: &[(&str, File, &Path, Filters)],
    cancel: &dyn Fn() -> bool,
) -> io::Result<Report> {
    check(cancel)?;
    let relative = request
        .dest
        .strip_prefix("/backups")
        .map_err(|_| invalid("Invalid destination"))?;
    let filename = relative
        .file_name()
        .ok_or_else(|| invalid("Missing destination filename"))?;
    let parent = descend(backups, relative.parent().unwrap_or(Path::new("")))?;
    if fstatat(&parent, filename, AtFlags::AT_SYMLINK_NOFOLLOW).is_ok() {
        return Err(io::Error::new(
            io::ErrorKind::AlreadyExists,
            "Archive already exists",
        ));
    }
    let stage = Stage::new(&parent)?;
    let mut output = stage.file("archive.partial", true)?;
    let report = pack(
        request.compress,
        sources,
        &|| Ok(&stage as &dyn Links),
        Some(stage.file("skipped.report", true)?),
        &mut output,
        cancel,
        false,
    )?;
    if nix::unistd::geteuid().is_root()
        && let (Ok(uid), Ok(gid)) = (std::env::var("SUDO_UID"), std::env::var("SUDO_GID"))
    {
        let uid = uid
            .parse::<u32>()
            .map_err(|_| invalid("Invalid caller uid"))?;
        let gid = gid
            .parse::<u32>()
            .map_err(|_| invalid("Invalid caller gid"))?;
        nix::unistd::fchown(
            &output,
            Some(nix::unistd::Uid::from_raw(uid)),
            Some(nix::unistd::Gid::from_raw(gid)),
        )?;
    }
    output.sync_all()?;
    check(cancel)?;
    // Atomic no-replace publication; existing recovery points cannot be overwritten.
    linkat(
        &stage.directory,
        "archive.partial",
        &parent,
        filename,
        AtFlags::empty(),
    )?;
    parent.sync_all()?;
    Ok(report)
}

fn pack<'a, W: Write>(
    compress: bool,
    sources: &'a [(&'a str, File, &'a Path, Filters)],
    links: &'a dyn Fn() -> io::Result<&'a dyn Links>,
    skipped: Option<File>,
    output: &mut W,
    cancel: &'a dyn Fn() -> bool,
    operator: bool,
) -> io::Result<Report> {
    let mut report = Report { skipped, count: 0 };
    if compress {
        let gzip = flate2::write::GzEncoder::new(output, flate2::Compression::new(6));
        let mut archive = tar::Builder::new(gzip);
        archive.follow_symlinks(false);
        archive.sparse(false);
        for (name, source, original, filters) in sources {
            walk(
                &mut archive,
                source,
                original,
                Path::new(name),
                Path::new(""),
                &WalkOptions {
                    links,
                    filters,
                    cancel,
                    operator,
                },
                &mut report,
            )?;
        }
        archive.into_inner()?.finish()?;
    } else {
        let mut archive = tar::Builder::new(output);
        archive.follow_symlinks(false);
        archive.sparse(false);
        for (name, source, original, filters) in sources {
            walk(
                &mut archive,
                source,
                original,
                Path::new(name),
                Path::new(""),
                &WalkOptions {
                    links,
                    filters,
                    cancel,
                    operator,
                },
                &mut report,
            )?;
        }
        archive.into_inner()?.flush()?;
    }
    check(cancel)?;
    Ok(report)
}

fn directory_flags() -> OFlag {
    OFlag::O_RDONLY | OFlag::O_DIRECTORY | OFlag::O_NOFOLLOW | OFlag::O_CLOEXEC
}
fn descend(root: &File, path: &Path) -> io::Result<File> {
    let mut directory = root.try_clone()?;
    for component in path.components() {
        match component {
            Component::Normal(name) => {
                directory = File::from(openat(&directory, name, directory_flags(), Mode::empty())?)
            }
            Component::CurDir => {}
            _ => return Err(invalid("Invalid directory component")),
        }
    }
    Ok(directory)
}
fn invalid(message: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, message)
}
fn check(cancel: &dyn Fn() -> bool) -> io::Result<()> {
    if cancel() {
        Err(io::Error::other("Archive creation cancelled"))
    } else {
        Ok(())
    }
}

struct Stage {
    parent: File,
    directory: File,
    name: String,
}
impl Stage {
    fn new(parent: &File) -> io::Result<Self> {
        let mut random = [0u8; 16];
        getrandom::fill(&mut random)
            .map_err(|_| io::Error::other("Private staging unavailable"))?;
        let name = format!(
            ".dockervault-archive-{}",
            random
                .iter()
                .map(|b| format!("{b:02x}"))
                .collect::<String>()
        );
        mkdirat(parent, name.as_str(), Mode::S_IRWXU)?;
        let directory = File::from(openat(
            parent,
            name.as_str(),
            directory_flags(),
            Mode::empty(),
        )?);
        Ok(Self {
            parent: parent.try_clone()?,
            directory,
            name,
        })
    }
    fn file(&self, name: &str, create: bool) -> io::Result<File> {
        let flags = if create {
            OFlag::O_RDWR | OFlag::O_CREAT | OFlag::O_EXCL
        } else {
            OFlag::O_RDONLY
        };
        Ok(File::from(openat(
            &self.directory,
            name,
            flags | OFlag::O_NOFOLLOW | OFlag::O_NONBLOCK | OFlag::O_CLOEXEC,
            Mode::S_IRUSR | Mode::S_IWUSR,
        )?))
    }
}

trait Links {
    fn known_link(&self, metadata: &std::fs::Metadata) -> io::Result<Option<PathBuf>>;
    fn remember_link(&self, metadata: &std::fs::Metadata, path: &Path) -> io::Result<()>;
}

impl Links for Stage {
    fn known_link(&self, metadata: &std::fs::Metadata) -> io::Result<Option<PathBuf>> {
        if metadata.nlink() < 2 {
            return Ok(None);
        }
        let name = format!("link-{:x}-{:x}", metadata.dev(), metadata.ino());
        match self.file(&name, false) {
            Ok(mut file) => {
                let mut data = Vec::new();
                file.read_to_end(&mut data)?;
                Ok(Some(std::ffi::OsString::from_vec(data).into()))
            }
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
            Err(error) => Err(error),
        }
    }
    fn remember_link(&self, metadata: &std::fs::Metadata, path: &Path) -> io::Result<()> {
        if metadata.nlink() >= 2 {
            self.file(
                &format!("link-{:x}-{:x}", metadata.dev(), metadata.ino()),
                true,
            )?
            .write_all(path.as_os_str().as_bytes())?;
        }
        Ok(())
    }
}
#[derive(Default)]
struct PrivateLinks(RefCell<HashMap<(u64, u64), PathBuf>>);

impl Links for PrivateLinks {
    fn known_link(&self, metadata: &std::fs::Metadata) -> io::Result<Option<PathBuf>> {
        Ok(self
            .0
            .borrow()
            .get(&(metadata.dev(), metadata.ino()))
            .cloned())
    }

    fn remember_link(&self, metadata: &std::fs::Metadata, path: &Path) -> io::Result<()> {
        let mut links = self.0.borrow_mut();
        // No persistent privileged scratch survives a forced stop. Bound memory instead.
        if links.len() >= 16_384 || path.as_os_str().len() > 4096 {
            return Err(invalid("Operator hardlink index capacity exceeded"));
        }
        links.insert((metadata.dev(), metadata.ino()), path.to_owned());
        Ok(())
    }
}
impl Drop for Stage {
    fn drop(&mut self) {
        if let Ok(fd) = openat(&self.directory, ".", directory_flags(), Mode::empty())
            && let Ok(mut entries) = Dir::from_fd(fd)
        {
            for entry in entries.iter().flatten() {
                let name = entry.file_name();
                if name.to_bytes() != b"." && name.to_bytes() != b".." {
                    let _ = unlinkat(&self.directory, name, UnlinkatFlags::NoRemoveDir);
                }
            }
        }
        let _ = unlinkat(&self.parent, self.name.as_str(), UnlinkatFlags::RemoveDir);
    }
}

struct CancelReader<'a> {
    file: &'a mut File,
    cancel: &'a dyn Fn() -> bool,
}
impl Read for CancelReader<'_> {
    fn read(&mut self, output: &mut [u8]) -> io::Result<usize> {
        check(self.cancel)?;
        let limit = output.len().min(1024 * 1024);
        self.file.read(&mut output[..limit])
    }
}

struct WalkOptions<'a> {
    links: &'a dyn Fn() -> io::Result<&'a dyn Links>,
    filters: &'a Filters,
    cancel: &'a dyn Fn() -> bool,
    operator: bool,
}

fn open_member(
    directory: &File,
    name: &std::ffi::CStr,
    flags: OFlag,
    operator: bool,
) -> io::Result<File> {
    if operator {
        let how = OpenHow::new().flags(flags).resolve(
            ResolveFlag::RESOLVE_NO_XDEV
                | ResolveFlag::RESOLVE_NO_SYMLINKS
                | ResolveFlag::RESOLVE_BENEATH,
        );
        Ok(File::from(openat2(directory, name, how)?))
    } else {
        Ok(File::from(openat(directory, name, flags, Mode::empty())?))
    }
}
fn walk<W: Write>(
    archive: &mut tar::Builder<W>,
    directory: &File,
    original: &Path,
    archive_path: &Path,
    relative: &Path,
    options: &WalkOptions<'_>,
    report: &mut Report,
) -> io::Result<()> {
    let filters = options.filters;
    let cancel = options.cancel;
    check(cancel)?;
    let metadata = directory.metadata()?;
    append(
        archive,
        archive_path,
        &metadata,
        tar::EntryType::Directory,
        None,
        io::empty(),
    )?;
    let mut entries = Dir::from_fd(openat(directory, ".", directory_flags(), Mode::empty())?)?;
    for result in entries.iter() {
        check(cancel)?;
        let entry = result?;
        let name = entry.file_name();
        if name.to_bytes() == b"." || name.to_bytes() == b".." {
            continue;
        }
        let component = std::ffi::OsStr::from_bytes(name.to_bytes());
        let relative = relative.join(component);
        let archive_path = archive_path.join(component);
        let original = original.join(component);
        let stat = match fstatat(directory, name, AtFlags::AT_SYMLINK_NOFOLLOW) {
            Ok(stat) => stat,
            Err(_) => {
                report.push(&original)?;
                continue;
            }
        };
        let kind = stat.st_mode & SFlag::S_IFMT.bits();
        let filter_path = relative.as_os_str().as_bytes();
        if kind == SFlag::S_IFDIR.bits() {
            if !filters.traverses_bytes(filter_path) {
                continue;
            }
            match open_member(directory, name, directory_flags(), options.operator) {
                Ok(fd) => walk(
                    archive,
                    &fd,
                    &original,
                    &archive_path,
                    &relative,
                    options,
                    report,
                )?,
                Err(_) => report.push(&original)?,
            }
        } else if filters.includes_bytes(filter_path) {
            if kind == SFlag::S_IFLNK.bits() {
                let target = readlinkat(directory, name)?;
                // Symlink metadata cannot be obtained through a dereferenced path.
                let mut header = tar::Header::new_ustar();
                header.set_mode(stat.st_mode & 0o7777);
                header.set_uid(stat.st_uid.into());
                header.set_gid(stat.st_gid.into());
                header.set_mtime(stat.st_mtime.max(0) as u64);
                header.set_size(0);
                header.set_entry_type(tar::EntryType::Symlink);
                let time = pax_time(stat.st_mtime, stat.st_mtime_nsec);
                append_header(
                    archive,
                    &archive_path,
                    header,
                    Some(Path::new(std::ffi::OsStr::from_bytes(target.as_bytes()))),
                    time.as_deref(),
                    io::empty(),
                )?;
            } else if kind == SFlag::S_IFREG.bits() {
                let flags =
                    OFlag::O_RDONLY | OFlag::O_NOFOLLOW | OFlag::O_NONBLOCK | OFlag::O_CLOEXEC;
                let opened = if options.operator {
                    // Inspect the pinned inode before opening it for I/O (never open device data).
                    open_member(directory, name, OFlag::O_PATH | OFlag::O_CLOEXEC, true).and_then(
                        |pinned| {
                            if !pinned.metadata()?.is_file() {
                                return Err(invalid("Not a regular archive member"));
                            }
                            let proc_fd = format!("/proc/self/fd/{}", pinned.as_raw_fd());
                            Ok(File::from(open(
                                proc_fd.as_str(),
                                flags - OFlag::O_NOFOLLOW,
                                Mode::empty(),
                            )?))
                        },
                    )
                } else {
                    open_member(directory, name, flags, false)
                };
                let mut file = match opened {
                    Ok(fd) => fd,
                    Err(_) => {
                        report.push(&original)?;
                        continue;
                    }
                };
                let metadata = file.metadata()?;
                if !metadata.is_file()
                    || metadata.dev() != stat.st_dev
                    || metadata.ino() != stat.st_ino
                {
                    report.push(&original)?;
                    continue;
                }
                let stage = (metadata.nlink() >= 2).then(options.links).transpose()?;
                let target = stage
                    .map(|stage| stage.known_link(&metadata))
                    .transpose()?
                    .flatten();
                if let Some(target) = target {
                    append(
                        archive,
                        &archive_path,
                        &metadata,
                        tar::EntryType::Link,
                        Some(&target),
                        io::empty(),
                    )?;
                } else {
                    append(
                        archive,
                        &archive_path,
                        &metadata,
                        tar::EntryType::Regular,
                        None,
                        CancelReader {
                            file: &mut file,
                            cancel,
                        },
                    )?;
                    if let Some(stage) = stage {
                        stage.remember_link(&metadata, &archive_path)?;
                    }
                }
            } else {
                return Err(invalid("Unsupported archive source file type"));
            }
        }
    }
    Ok(())
}

fn append<W: Write, R: Read>(
    archive: &mut tar::Builder<W>,
    path: &Path,
    metadata: &std::fs::Metadata,
    kind: tar::EntryType,
    link: Option<&Path>,
    data: R,
) -> io::Result<()> {
    let mut header = tar::Header::new_ustar();
    header.set_mode(metadata.mode() & 0o7777);
    header.set_uid(metadata.uid().into());
    header.set_gid(metadata.gid().into());
    header.set_mtime(metadata.mtime().max(0) as u64);
    header.set_entry_type(kind);
    header.set_size(if kind.is_file() { metadata.len() } else { 0 });
    let time = pax_time(metadata.mtime(), metadata.mtime_nsec());
    append_header(archive, path, header, link, time.as_deref(), data)
}

fn pax_time(seconds: i64, fraction: i64) -> Option<String> {
    if seconds < 0 || fraction != 0 {
        let nanos = i128::from(seconds) * 1_000_000_000 + i128::from(fraction);
        let magnitude = nanos.abs();
        Some(format!(
            "{}{}.{:09}",
            if nanos < 0 { "-" } else { "" },
            magnitude / 1_000_000_000,
            magnitude % 1_000_000_000
        ))
    } else {
        None
    }
}
fn append_header<W: Write, R: Read>(
    archive: &mut tar::Builder<W>,
    path: &Path,
    mut header: tar::Header,
    link: Option<&Path>,
    mtime: Option<&str>,
    data: R,
) -> io::Result<()> {
    let path_bytes = path.as_os_str().as_bytes();
    let mut extensions = Vec::new();
    if std::str::from_utf8(path_bytes).is_err()
        || link.is_some_and(|p| std::str::from_utf8(p.as_os_str().as_bytes()).is_err())
    {
        extensions.push(("hdrcharset", b"BINARY".as_slice()));
    }
    if path_bytes.len() > 100 || !path_bytes.is_ascii() {
        extensions.push(("path", path_bytes));
        header.set_path("entry")?;
    } else {
        header.set_path(path)?;
    }
    if let Some(link) = link {
        let bytes = link.as_os_str().as_bytes();
        if bytes.len() > 100 || !bytes.is_ascii() {
            extensions.push(("linkpath", bytes));
            header.set_link_name("link")?;
        } else {
            header.set_link_name(link)?;
        }
    }
    if let Some(time) = mtime {
        extensions.push(("mtime", time.as_bytes()));
    }
    if !extensions.is_empty() {
        archive.append_pax_extensions(extensions)?;
    }
    header.set_cksum();
    archive.append(&header, data)
}
