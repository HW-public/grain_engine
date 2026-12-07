mod api;
mod frb_generated; /* AUTO INJECTED BY flutter_rust_bridge. This line may not be accurate, and you can change it according to your needs. */
// Single backend: `api.rs` (wasmtime). The 12-03 snapshot copies
// (api_wasmtime.rs / api_wasmi.rs) were deleted because a build script
// `cp`-ed them over api.rs and silently reverted the per-instance registry
// and epoch support. There is no wasmi backend yet; see Cargo.toml.
mod config;
mod external;
// mod interface;
#[allow(dead_code)]
mod atomics;
mod types;
