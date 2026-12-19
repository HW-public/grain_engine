//! Isolates epoch-trap behaviour from the flutter_rust_bridge boundary:
//! builds a tiny `spin` module with epoch interruption enabled and asserts a
//! deadline trap comes back as a normal `Err`, in-process (cargo test).
//!
//! If this test aborts, the problem is wasmtime/epoch on this platform, not frb
//! or the Dart host. Run: cd native/runtime && cargo test --test epoch_trap

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;

use wasmtime::*;

fn assert_epoch_trap(mut config: Config) {
    config.epoch_interruption(true);
    let engine = Engine::new(&config).unwrap();

    let wat = r#"
        (module
          (func (export "spin") (loop br 0)))
    "#;
    let module = Module::new(&engine, wat).unwrap();
    let mut store = Store::new(&engine, ());
    let instance = Instance::new(&mut store, &module, &[]).unwrap();
    let spin = instance
        .get_typed_func::<(), ()>(&mut store, "spin")
        .unwrap();

    // Ticker: bump the epoch every 20 ms until stopped.
    let stop = Arc::new(AtomicBool::new(false));
    let stop_t = Arc::clone(&stop);
    let engine_t = engine.clone();
    let ticker = std::thread::spawn(move || {
        while !stop_t.load(Ordering::Relaxed) {
            std::thread::sleep(std::time::Duration::from_millis(20));
            engine_t.increment_epoch();
        }
    });

    store.set_epoch_deadline(3); // ~60 ms
    let start = std::time::Instant::now();
    let result = spin.call(&mut store, ());
    let elapsed = start.elapsed();

    stop.store(true, Ordering::Relaxed);
    ticker.join().unwrap();

    let err = result.expect_err("spin must trap on epoch deadline");
    let msg = format!("{err:?}");
    assert!(
        msg.contains("epoch") || msg.contains("interrupt") || msg.contains("deadline"),
        "unexpected trap kind: {msg}"
    );
    assert!(
        elapsed < std::time::Duration::from_secs(5),
        "took {elapsed:?}"
    );
    eprintln!("epoch trap after {elapsed:?}: {msg}");
}

#[test]
fn epoch_trap_is_a_typed_error() {
    // On armv7 (no Cranelift host backend) wasmtime selects the built-in
    // Pulley interpreter automatically, so this covers Pulley there too.
    assert_epoch_trap(Config::new());
}
