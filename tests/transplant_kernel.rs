//! The Linux kernel reads every file transplanted from erofs-utils.

use super::transplant_oracle::{files, transplanted_from, SHAPES};
use fs_erofs_test_support::{guest_kernel_read, sha256_hex};

#[test]
fn the_kernel_reads_every_file_transplanted_from_what_mkfs_erofs_wrote() {
    for (tag, ..) in SHAPES {
        let img = transplanted_from(tag);
        let out = guest_kernel_read(
            img.path().to_str().expect("utf-8 path"),
            r#"cd "$MNT" && sha256sum -- *"#,
        );
        assert!(
            out.status.success(),
            "[{tag}] the kernel could not read the image:\n{}",
            String::from_utf8_lossy(&out.stderr)
        );
        let kernel = String::from_utf8(out.stdout).unwrap();
        for (name, data) in files() {
            let want = format!("{}  {name}", sha256_hex(&data));
            assert!(
                kernel.lines().any(|l| l == want),
                "[{tag}] the kernel read {name} as something else:\n{kernel}"
            );
        }
    }
}
