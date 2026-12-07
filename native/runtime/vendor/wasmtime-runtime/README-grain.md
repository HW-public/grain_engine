# Vendored wasmtime-runtime 14.0.4 (grain patch)

Two changes, both required:

1. `src/libcalls.rs` — the libcall trampoline and its `I_AM_USED` static are
   declared `extern "C-unwind"` instead of `extern "C"`. Stock wasmtime 14
   raises wasm traps by an SEH unwind (`longjmp`) from a `extern "C"` frame;
   modern rustc treats that frame as nounwind and aborts the whole process
   (`panic in a function that cannot unwind`). Because every trap -- fuel,
   epoch, unreachable -- goes through this path on Windows, the symptom looked
   like a `panic=abort` design limit. It was not.

2. `src/mmap/windows.rs` — `len()` reads the slice metadata via the raw
   pointer instead of `(*ptr).len()`, which newer rustc rejects
   (`invalid_reference_casting`).

Wired in via `[patch.crates-io]` in `native/runtime/Cargo.toml`.
Delete this directory and the patch section once upstream wasmtime on Windows
survives traps without aborting (verified with tests/epoch_trap.rs).
