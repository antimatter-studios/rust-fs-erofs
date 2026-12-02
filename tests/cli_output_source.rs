//! `read -o`, `xattr -o` and `export` never write over the image they read: not
//! under its own name, not through a link, not through another spelling of its
//! path, and not through the staging file beside the destination. A refusal comes
//! before anything is created or truncated, with status 1, and says that the
//! destination and the image "identify the same file". The unit tier: no fixture,
//! no VM.

use crate::cli_support::*;
use crate::common::{dir, DiskImage};
use fs_erofs::mkfs;
use fs_erofs_test_support::{assert_image_unchanged, read_small_file, snapshot_image};
use std::fs;
use std::os::unix::fs::{symlink, MetadataExt};
use std::path::{Path, PathBuf};
use std::process::Output;

const CONTENT: &[u8] = b"hello from the image";

struct Source {
    dir: PathBuf,
    image: PathBuf,
}

impl Source {
    fn new(tag: &str) -> Source {
        let tree = dir(vec![(
            "f",
            mkfs::Node::File {
                mode: mkfs::DEFAULT_FILE_MODE,
                data: CONTENT.to_vec(),
                meta: mkfs::NodeMeta::default(),
                // name index 1 is `user.`
                xattrs: vec![mkfs::XattrSpec::new(1, b"x".to_vec(), b"value".to_vec())],
            },
        )]);
        let built = DiskImage::build(tree, 12);
        let dir = fs::canonicalize(scratch(tag)).unwrap();
        let image = dir.join("v.img");
        fs::copy(built.path(), &image).unwrap();
        Source { dir, image }
    }

    fn run(&self, verb: &str, dest: &Path, replace: bool) -> Output {
        let mut cmd = tool("fs.erofs");
        cmd.arg(&self.image);
        match verb {
            "read" => cmd.args(["read", "/f", "-o"]).arg(dest),
            "xattr" => cmd.args(["xattr", "/f", "user.x", "-o"]).arg(dest),
            _ if replace => cmd.args(["export", "--replace", "/f"]).arg(dest),
            _ => cmd.args(["export", "/f"]).arg(dest),
        };
        cmd.output().expect("run fs.erofs")
    }
}

impl Drop for Source {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.dir);
    }
}

#[test]
fn a_destination_that_is_the_image_is_refused() {
    for verb in ["read", "xattr", "export"] {
        let s = Source::new(&format!("out-dest-{verb}"));
        let sym = s.dir.join("sym");
        symlink(&s.image, &sym).unwrap();
        let hard = s.dir.join("hard");
        fs::hard_link(&s.image, &hard).unwrap();
        let respelled = s
            .dir
            .join("..")
            .join(s.dir.file_name().unwrap())
            .join(".")
            .join("v.img");
        let ino = fs::metadata(&s.image).unwrap().ino();
        let before = snapshot_image(&s.image);
        for dest in [&s.image, &sym, &hard, &respelled] {
            for replace in [false, true] {
                let what = format!("{verb} (replace {replace}) to {}", dest.display());
                let out = s.run(verb, dest, replace);
                assert_eq!(out.status.code(), Some(1), "{what}: {}", stderr(&out));
                assert!(
                    stderr(&out).contains("identify the same file"),
                    "{what}: {}",
                    stderr(&out)
                );
                assert_eq!(fs::metadata(&s.image).unwrap().ino(), ino, "{what}");
                assert_image_unchanged(&s.image, &before, "{what}: image changed");
            }
        }
        assert!(fs::symlink_metadata(&sym).unwrap().is_symlink(), "{verb}");
        assert_eq!(fs::metadata(&hard).unwrap().ino(), ino, "{verb}");
    }
}

#[test]
fn a_staging_name_that_is_taken_is_left_alone() {
    for verb in ["read", "xattr"] {
        for kind in ["symlink", "hard link", "other file", "dangling symlink"] {
            let s = Source::new(&format!("out-partial-{verb}-{}", kind.replace(' ', "-")));
            let partial = s.dir.join("out.partial");
            let gone = s.dir.join("nothing-here");
            match kind {
                "symlink" => symlink(&s.image, &partial).unwrap(),
                "hard link" => fs::hard_link(&s.image, &partial).unwrap(),
                "dangling symlink" => symlink(&gone, &partial).unwrap(),
                _ => fs::write(&partial, b"another command's").unwrap(),
            }
            let before = snapshot_image(&s.image);
            let out = s.run(verb, &s.dir.join("out"), false);
            let what = format!("{verb} with a {kind} in the way");
            assert_eq!(out.status.code(), Some(1), "{what}: {}", stderr(&out));
            assert!(
                stderr(&out).contains("out.partial"),
                "{what}: {}",
                stderr(&out)
            );
            assert!(!s.dir.join("out").exists(), "{what}: output created");
            assert!(!gone.exists(), "{what}: written through the link");
            assert!(fs::symlink_metadata(&partial).is_ok(), "{what}: removed");
            if kind == "other file" {
                assert_eq!(read_small_file(&partial), b"another command's", "{what}");
            }
            assert_image_unchanged(&s.image, &before, "{what}: image changed");
        }
    }
}

/// `export` stages under a name of its own, exclusively, so a `.partial` beside
/// the destination is not in its way and is not touched.
#[test]
fn export_does_not_stage_through_a_dot_partial_beside_the_destination() {
    for kind in ["symlink", "hard link", "dangling symlink"] {
        let s = Source::new(&format!("out-export-{}", kind.replace(' ', "-")));
        let partial = s.dir.join("out.partial");
        let gone = s.dir.join("nothing-here");
        match kind {
            "symlink" => symlink(&s.image, &partial).unwrap(),
            "hard link" => fs::hard_link(&s.image, &partial).unwrap(),
            _ => symlink(&gone, &partial).unwrap(),
        }
        let before = snapshot_image(&s.image);
        let out = s.run("export", &s.dir.join("out"), false);
        assert!(out.status.success(), "{kind}: {}", stderr(&out));
        assert_eq!(read_small_file(s.dir.join("out")), CONTENT, "{kind}");
        assert!(!gone.exists(), "{kind}: written through the link");
        assert_image_unchanged(&s.image, &before, "{kind}: image changed");
        assert!(fs::symlink_metadata(&partial).is_ok(), "{kind}: removed");
    }
}

#[test]
fn another_destination_is_still_written_and_replaced() {
    let s = Source::new("out-plain");
    for verb in ["read", "xattr", "export"] {
        let dest = s.dir.join(format!("out-{verb}"));
        fs::write(&dest, b"old").unwrap();
        let out = s.run(verb, &dest, true);
        assert!(out.status.success(), "{verb}: {}", stderr(&out));
        let want: &[u8] = if verb == "xattr" { b"value" } else { CONTENT };
        assert_eq!(read_small_file(&dest), want, "{verb}");
        assert!(!s.dir.join(format!("out-{verb}.partial")).exists());
    }
}

/// Naming the image to core (`FileSource::image_path`) makes core probe the host's
/// mounts and take a shared lock on it before the first read, even for stdout, and
/// a probe or lock error stops the export of an image that reads fine. A single-file
/// export checks its destination itself and takes neither, so an image held by a
/// writer exports with nothing said about it.
#[test]
fn a_single_file_export_takes_no_lock_and_probes_nothing() {
    let s = Source::new("out-nolock");
    let held = fs::File::open(&s.image).unwrap();
    held.lock().expect("hold the image as a writer would");
    for dest in ["-", s.dir.join("out").to_str().unwrap()] {
        let out = tool("fs.erofs")
            .arg(&s.image)
            .args(["export", "/f", dest])
            .output()
            .expect("run fs.erofs");
        assert!(out.status.success(), "{dest}: {}", stderr(&out));
        assert!(
            !stderr(&out).contains("held by another writer"),
            "{dest}: core locked the image: {}",
            stderr(&out)
        );
    }
    assert_eq!(read_small_file(s.dir.join("out")), CONTENT);
}

/// A staged `DEST.partial` is removed when the rename into DEST fails (DEST is a
/// directory), for `-o` of a file and of an attribute.
#[test]
fn a_failed_rename_leaves_no_staging_file() {
    for verb in ["read", "xattr"] {
        let s = Source::new(&format!("out-rename-{verb}"));
        let dest = s.dir.join("out");
        fs::create_dir(&dest).unwrap();
        let out = s.run(verb, &dest, false);
        assert_eq!(out.status.code(), Some(1), "{verb}: {}", stderr(&out));
        assert!(
            !s.dir.join("out.partial").exists(),
            "{verb}: out.partial was left behind"
        );
        assert!(dest.is_dir(), "{verb}: the directory was replaced");
    }
}

#[test]
fn a_destination_that_is_a_named_pipe_is_not_replaced() {
    use std::os::unix::fs::FileTypeExt;
    for verb in ["read", "xattr", "export"] {
        let s = Source::new(&format!("out-fifo-{verb}"));
        let pipe = s.dir.join("pipe");
        let made = std::process::Command::new("mkfifo")
            .arg(&pipe)
            .status()
            .unwrap();
        assert!(made.success(), "mkfifo");
        for replace in [false, true] {
            let what = format!("{verb} (replace {replace})");
            let out = s.run(verb, &pipe, replace);
            assert_eq!(out.status.code(), Some(1), "{what}: {}", stderr(&out));
            assert!(
                stderr(&out).contains("not a regular file"),
                "{what}: {}",
                stderr(&out)
            );
            assert!(
                fs::symlink_metadata(&pipe).unwrap().file_type().is_fifo(),
                "{what}: the pipe was replaced"
            );
            assert!(!s.dir.join("pipe.partial").exists(), "{what}");
        }
    }
}
