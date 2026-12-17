### Changed

- **The C ABI is behind an `ffi` feature, off by default** (#444). `capi`
  and rust-fs-core's `ffi` module beneath it compile only with
  `features = ["ffi"]`, so a Rust crate that depends on this one no longer
  links a second copy of core's `fs_core_*` symbols. A consumer of the C
  ABI (the static library and `include/fs_erofs.h`) must now ask for
  `ffi`; `chore staticlib` does, and checks the archive it built defines
  every function the headers declare.
