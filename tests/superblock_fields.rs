//! The superblock decoder exposes the fields after `packed_nid` (#447),
//! and verifying its checksum copies nothing.

mod common;
use common::{dir, file};

use fs_erofs::superblock::{Superblock, EROFS_SUPER_MAGIC_V1};
use std::alloc::{GlobalAlloc, Layout, System};
use std::cell::Cell;

const SUPER_OFFSET: usize = 1024;
const SUPER_SIZE: usize = 128;

struct Counting;

thread_local! {
    static COUNTING: Cell<bool> = const { Cell::new(false) };
    static ALLOCS: Cell<usize> = const { Cell::new(0) };
}

unsafe impl GlobalAlloc for Counting {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        let _ = COUNTING.try_with(|on| {
            if on.get() {
                let _ = ALLOCS.try_with(|n| n.set(n.get() + 1));
            }
        });
        unsafe { System.alloc(layout) }
    }
    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        unsafe { System.dealloc(ptr, layout) }
    }
}

#[global_allocator]
static GLOBAL: Counting = Counting;

fn allocations_during<T>(f: impl FnOnce() -> T) -> (T, usize) {
    ALLOCS.with(|n| n.set(0));
    COUNTING.with(|on| on.set(true));
    let out = f();
    COUNTING.with(|on| on.set(false));
    (out, ALLOCS.with(|n| n.get()))
}

fn synthetic_superblock() -> [u8; SUPER_SIZE] {
    let mut b = [0u8; SUPER_SIZE];
    b[0x00..0x04].copy_from_slice(&EROFS_SUPER_MAGIC_V1.to_le_bytes());
    b[0x0C] = 12;
    b[0x0E..0x10].copy_from_slice(&36u16.to_le_bytes());
    b[0x24..0x28].copy_from_slice(&16u32.to_le_bytes());
    b[0x28..0x2C].copy_from_slice(&4u32.to_le_bytes());
    b[0x60..0x68].copy_from_slice(&0x0102_0304_0506_0708u64.to_le_bytes());
    b[0x68] = 0xA5;
    b[0x69] = 0x5A;
    b[0x6A..0x6C].copy_from_slice(&0xBEEFu16.to_le_bytes());
    b[0x6C..0x70].copy_from_slice(&0x1234_5678u32.to_le_bytes());
    b[0x70..0x78].copy_from_slice(&0x0123_4567_89AB_CDEFu64.to_le_bytes());
    b[0x78..0x80].copy_from_slice(&0xFEDC_BA98_7654_3210u64.to_le_bytes());
    b
}

#[test]
fn the_fields_after_packed_nid_decode() {
    let sb = Superblock::parse(&synthetic_superblock()).expect("synthetic superblock parses");
    assert_eq!(sb.packed_nid, 0x0102_0304_0506_0708);
    assert_eq!(sb.xattr_filter_reserved, 0xA5);
    assert_eq!(sb.ishare_xattr_prefix_id, 0x5A);
    assert_eq!(sb.reserved_after_ishare, 0xBEEF);
    assert_eq!(sb.build_time_add, 0x1234_5678);
    assert_eq!(sb.rootnid_8b, 0x0123_4567_89AB_CDEF);
    assert_eq!(sb.reserved2, 0xFEDC_BA98_7654_3210);
}

/// The committed `mkfs.erofs` image is independent of this parser, and
/// every field it carries after `packed_nid` decodes to the bytes the
/// file holds at those offsets.
#[test]
fn a_real_mkfs_erofs_image_decodes_the_same_bytes() {
    let path =
        std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("test-disks/erofs-zstd-4k.img");
    let img = std::fs::read(&path).unwrap_or_else(|e| panic!("read {}: {e}", path.display()));
    let raw = &img[SUPER_OFFSET..SUPER_OFFSET + SUPER_SIZE];
    let sb = Superblock::parse(raw).expect("fixture superblock parses");
    assert_eq!(sb.xattr_filter_reserved, raw[0x68]);
    assert_eq!(sb.ishare_xattr_prefix_id, raw[0x69]);
    assert_eq!(
        sb.reserved_after_ishare,
        u16::from_le_bytes(raw[0x6A..0x6C].try_into().unwrap())
    );
    assert_eq!(
        sb.build_time_add,
        u32::from_le_bytes(raw[0x6C..0x70].try_into().unwrap())
    );
    assert_eq!(
        sb.rootnid_8b,
        u64::from_le_bytes(raw[0x70..0x78].try_into().unwrap())
    );
    assert_eq!(
        sb.reserved2,
        u64::from_le_bytes(raw[0x78..0x80].try_into().unwrap())
    );
}

#[test]
fn verifying_the_checksum_allocates_no_temporary_buffer() {
    let tree = dir(vec![("a.txt", file(b"alpha\n"))]);
    let img = fs_erofs::mkfs::build_image(tree, 12).expect("build");
    let span = &img[SUPER_OFFSET..4096];
    let sb = Superblock::parse(&span[..SUPER_SIZE]).expect("parse");
    assert_ne!(
        sb.feature_compat & fs_erofs::EROFS_FEATURE_COMPAT_SB_CHKSUM,
        0,
        "fixture: the writer stamps a checksum"
    );

    // Control: the counter sees a temporary buffer when one is made.
    let (_, control_allocs) = allocations_during(|| span.to_vec());
    assert!(
        control_allocs >= 1,
        "control: copying the span allocated {control_allocs} times -- the counter is not seeing this thread"
    );

    let (valid, allocs) = allocations_during(|| sb.verify_checksum(span));
    assert!(valid, "the writer's checksum must verify");
    assert_eq!(
        allocs, 0,
        "verifying the checksum allocated {allocs} times; it should not copy the span"
    );
}
