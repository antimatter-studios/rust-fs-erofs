//! Measure one sequential pass over the same files in each image.
//! The report driver in scripts/read-benchmark.py supplies the fixtures.

use fs_core::FileDevice;
use fs_erofs::{DataLayout, Filesystem, Inode};
use std::env;
use std::error::Error;
use std::fs;
use std::hint::black_box;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Instant;

const SAMPLES: usize = 20;

fn main() -> Result<(), Box<dyn Error>> {
    // Cargo's all-targets test build can execute this harness without fixtures.
    let mut args = env::args_os().skip(1).filter(|arg| arg != "--bench");
    let Some(source) = args.next() else {
        return Ok(());
    };
    let mut files = Vec::new();
    for entry in fs::read_dir(source)? {
        let path = entry?.path();
        let name = path.file_name().and_then(|name| name.to_str()).unwrap();
        files.push((format!("/{name}"), fs::read(&path)?));
    }
    files.sort_by(|left, right| left.0.cmp(&right.0));
    assert!(!files.is_empty(), "the benchmark requires source files");
    let bytes: usize = files.iter().map(|(_, data)| data.len()).sum();
    let mut buffer = vec![0; files.iter().map(|(_, data)| data.len()).max().unwrap()];
    let images: Vec<_> = args.map(PathBuf::from).collect();
    assert!(!images.is_empty(), "the benchmark requires EROFS images");

    // Verify bytes once and warm the OS page cache. Each timed pass opens a
    // fresh driver so it must decode the image's data again.
    for image in &images {
        let name = image.file_stem().and_then(|name| name.to_str()).unwrap();
        let (filesystem, inodes) = open(image, &files)?;
        let expected_layout = match name {
            "plain" | "plain-512" => DataLayout::FlatInline,
            "chunked" => DataLayout::ChunkBased,
            _ => DataLayout::Compression,
        };
        assert!(
            inodes.iter().any(|inode| {
                inode.format.layout == expected_layout
                    || match expected_layout {
                        DataLayout::FlatInline => inode.format.layout == DataLayout::FlatPlain,
                        DataLayout::Compression => {
                            inode.format.layout == DataLayout::CompressionLegacy
                        }
                        _ => false,
                    }
            }),
            "{name} must contain a file in the expected layout"
        );
        for ((path, expected), inode) in files.iter().zip(&inodes) {
            assert_eq!(inode.size, expected.len() as u64, "{name}: {path}");
            let output = &mut buffer[..expected.len()];
            filesystem.read_file(inode, 0, output)?;
            assert_eq!(output, expected.as_slice(), "{name}: {path}");
        }
    }

    // Rotate the case order so each setting appears early and late.
    for sample in 0..SAMPLES {
        for position in 0..images.len() {
            let image = &images[(position + sample) % images.len()];
            let (filesystem, inodes) = open(image, &files)?;
            let start = Instant::now();
            for ((_, expected), inode) in files.iter().zip(&inodes) {
                let output = &mut buffer[..expected.len()];
                filesystem.read_file(inode, 0, output)?;
                black_box(output);
            }
            let elapsed = start.elapsed().as_secs_f64();
            let name = image.file_stem().and_then(|name| name.to_str()).unwrap();
            let mib_per_second = bytes as f64 / (1024.0 * 1024.0) / elapsed;
            println!("{name},{mib_per_second}");
        }
    }
    Ok(())
}

fn open(
    image: &Path,
    files: &[(String, Vec<u8>)],
) -> Result<(Filesystem, Vec<Inode>), Box<dyn Error>> {
    let filesystem = Filesystem::open(Arc::new(FileDevice::open(image)?))?;
    let inodes = files
        .iter()
        .map(|(path, _)| filesystem.lookup_path(path))
        .collect::<fs_erofs::Result<Vec<_>>>()?;
    Ok((filesystem, inodes))
}
