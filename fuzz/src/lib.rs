//! Shared setup for the fuzz targets.
//!
//! The device-backed walk lives in `fuzz/shared/walk.rs`, which
//! `tests/fuzz_decoders.rs` includes too -- see that file for why it is
//! shared textually rather than as a dependency.

include!("../shared/walk.rs");

use fs_core::Result as BlockResult;

/// An image held in memory, presented as a device.
pub struct Bytes(pub Vec<u8>);

impl BlockRead for Bytes {
    fn read_at(&self, offset: u64, buf: &mut [u8]) -> BlockResult<()> {
        let start = usize::try_from(offset).unwrap_or(usize::MAX);
        let end = start.saturating_add(buf.len());
        if end > self.0.len() {
            // What a real device answers for a read that runs off the
            // end, so a crafted image cannot be told apart from a short
            // one by which error it provokes.
            return Err(fs_core::Error::ShortRead {
                offset,
                want: buf.len(),
                got: self.0.len().saturating_sub(start),
            });
        }
        buf.copy_from_slice(&self.0[start..end]);
        Ok(())
    }

    fn size_bytes(&self) -> u64 {
        self.0.len() as u64
    }
}

/// Present a libFuzzer input to the shared filesystem walk.
pub fn walk(image: &[u8]) {
    walk_device(std::sync::Arc::new(Bytes(image.to_vec())));
}
