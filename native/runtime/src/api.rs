pub use crate::atomics::*;
use crate::config::*;
pub use crate::external::*;
use crate::frb_generated::{wire_cst_list_wasm_val, CstDecode};
use crate::frb_generated::{RustOpaque, StreamSink};
use crate::types::*;
use anyhow::{Ok, Result};
use flutter_rust_bridge::{frb, DartAbi, IntoDart};
use once_cell::sync::Lazy;
use std::io::Write;
use std::sync::atomic::{AtomicI64, AtomicU32, AtomicU64, Ordering};
use std::sync::mpsc::{self, Receiver, Sender};
pub use std::sync::{Mutex, RwLock};
use std::{cell::RefCell, collections::HashMap, sync::Arc};
use wasmtime::*;
pub use wasmtime::{Func, Global, GlobalType, Memory, Module, SharedMemory, Table};
use wasmtime_wasi::cli::{IsTerminal, StdoutStream};
use wasmtime_wasi::p1::WasiP1Ctx;
use wasmtime_wasi::WasiCtxBuilder;

type Value = wasmtime::Val;
type ValueType = wasmtime::ValType;

/// Instance registry: one short-lived map lock to hand out a per-instance
/// handle, then all store access is guarded by that instance's own lock. Two
/// plugins never contend with each other.
static REGISTRY: Lazy<RwLock<HashMap<u32, Arc<Mutex<WasmiModuleImpl>>>>> =
    Lazy::new(|| RwLock::new(HashMap::new()));
static NEXT_ID: AtomicU32 = AtomicU32::new(0);

// ---- Async host-call transport (v1 stage 1.4b) ----------------------------
//
// While a guest call runs on a frb worker thread, host imports must be
// answered by the Dart main isolate: the guest thread emits a HostCall, the
// main isolate runs the host function, then submits the result over a
// mpsc channel. Everything below is lock-free w.r.t. REGISTRY/instance locks
// so neither side can deadlock the other.

static NEXT_CALL_ID: AtomicU64 = AtomicU64::new(1);

pub use crate::types::HostCallEvent;

/// Live guest executions keyed by call id: lets the main isolate's host
/// callbacks read/write guest linear memory without taking the instance lock.
struct LiveExecution {
    memory_ptr: AtomicI64,
    memory_size: AtomicU64,
}

static LIVE_EXECUTIONS: Lazy<RwLock<HashMap<u64, Arc<LiveExecution>>>> =
    Lazy::new(|| RwLock::new(HashMap::new()));

/// Reply senders for calls waiting on the Dart side, keyed by call id.
/// `submit_host_result` touches only this map (never REGISTRY).
static CALL_REPLIES: Lazy<RwLock<HashMap<u64, Sender<Vec<WasmVal>>>>> =
    Lazy::new(|| RwLock::new(HashMap::new()));

/// Dart-side host callbacks for one instance (set on the first async guest call).
type HostCallSink = Arc<Mutex<StreamSink<HostCallEvent>>>;
static HOST_CALL_SINKS: Lazy<RwLock<HashMap<u32, HostCallSink>>> =
    Lazy::new(|| RwLock::new(HashMap::new()));

/// Completed capability responses handed to a worker running an async guest
/// call, so `grain_event_wait` can copy them into guest memory without the
/// Dart isolate taking the store lock (v1 stage 1.4b). module_id → handle → JSON.
type EventResponses = Arc<Mutex<HashMap<i32, String>>>;
static EVENT_RESPONSES: Lazy<RwLock<HashMap<u32, EventResponses>>> =
    Lazy::new(|| RwLock::new(HashMap::new()));

/// Function ids (Dart reference-table ids) that correspond to
/// `grain_event_wait`, per module. Those imports are answered natively on the
/// worker thread instead of round-tripping to the Dart isolate.
static EVENT_WAIT_FN_IDS: Lazy<RwLock<HashMap<u32, u32>>> =
    Lazy::new(|| RwLock::new(HashMap::new()));

#[frb(sync)]
pub fn set_event_wait_function_id(module_id: u32, function_id: u32) -> Result<()> {
    EVENT_WAIT_FN_IDS
        .write()
        .unwrap_or_else(|e| e.into_inner())
        .insert(module_id, function_id);
    Ok(())
}

fn is_event_wait_fn(module_id: u32, function_id: u32) -> bool {
    EVENT_WAIT_FN_IDS
        .read()
        .unwrap_or_else(|e| e.into_inner())
        .get(&module_id)
        .map(|id| *id == function_id)
        .unwrap_or(false)
}

/// Publishes a completed capability response so `grain_event_wait` can pick
/// it up on the worker thread (called by the Dart capability layer).
#[frb(sync)]
pub fn post_event_response(module_id: u32, handle: i32, response: String) -> Result<()> {
    let map = {
        let mut all = EVENT_RESPONSES.write().unwrap_or_else(|e| e.into_inner());
        all.entry(module_id)
            .or_insert_with(|| Arc::new(Mutex::new(HashMap::new())))
            .clone()
    };
    map.lock()
        .unwrap_or_else(|e| e.into_inner())
        .insert(handle, response);
    Ok(())
}

fn host_call_sink(module_id: u32) -> Option<HostCallSink> {
    HOST_CALL_SINKS
        .read()
        .unwrap_or_else(|e| e.into_inner())
        .get(&module_id)
        .cloned()
}

fn live_memory(call_id: u64) -> Option<(i64, u64)> {
    LIVE_EXECUTIONS
        .read()
        .unwrap_or_else(|e| e.into_inner())
        .get(&call_id)
        .map(|e| {
            (
                e.memory_ptr.load(Ordering::Relaxed),
                e.memory_size.load(Ordering::Relaxed),
            )
        })
}

#[frb(sync)]
pub fn host_memory_pointer(call_id: i64) -> i64 {
    live_memory(call_id.try_into().unwrap_or(0))
        .map(|(p, _)| p)
        .unwrap_or(-1)
}

thread_local!(static STORE: RefCell<Option<WasmiModuleImpl>> = const { RefCell::new(None) });

// True on a frb thread-pool thread running an async guest call. Dart native
// callbacks are illegal there (`Cannot invoke native callback outside an
// isolate`), so host imports MUST go through the `HostCallEvent` transport.
thread_local!(static EXECUTING_ASYNC: RefCell<bool> = const { RefCell::new(false) });

fn executing_async() -> bool {
    EXECUTING_ASYNC.with(|f| *f.borrow())
}

struct ExecutingAsyncGuard(bool);

impl ExecutingAsyncGuard {
    fn install() -> Self {
        let previous = EXECUTING_ASYNC.with(|f| f.replace(true));
        Self(previous)
    }
}

impl Drop for ExecutingAsyncGuard {
    fn drop(&mut self) {
        let previous = self.0;
        EXECUTING_ASYNC.with(|f| *f.borrow_mut() = previous);
    }
}

/// One guest call active on this thread: which instance it belongs to and, while
/// a Dart host callback is running, the store borrow lent to re-entrant stubs.
struct ActiveCall {
    module_id: u32,
    lent: Option<*mut ()>,
}

/// The Send-able slice of an in-flight call, stored on `StoreState` so
/// host-call dispatch (which runs on the guest thread) can find it.
#[derive(Clone)]
struct CallCtx {
    module_id: u32,
    call_id: u64,
}

thread_local! {
    /// Active guest calls on this thread, innermost last. Used to tell a
    /// re-entrant call on the same instance apart from a fresh call (which must
    /// take the instance lock) and to hand the live store borrow to host
    /// callbacks.
    static ACTIVE_CALLS: RefCell<Vec<ActiveCall>> = const { RefCell::new(Vec::new()) };
}

fn is_reentrant(module_id: u32) -> bool {
    ACTIVE_CALLS.with(|calls| calls.borrow().iter().any(|c| c.module_id == module_id))
}

/// Lends the store behind `ctx` to host callbacks of the innermost active call
/// on `module_id`, restoring the previous lend on drop.
struct LendStoreGuard {
    module_id: u32,
    previous: Option<*mut ()>,
}

impl LendStoreGuard {
    /// `ctx` must outlive the returned guard.
    fn install(module_id: u32, ctx: &mut StoreContextMut<'_, StoreState>) -> Self {
        let erased: *mut () = (ctx as *mut StoreContextMut<'_, StoreState>).cast();
        let previous = ACTIVE_CALLS.with(|calls| {
            calls
                .borrow_mut()
                .iter_mut()
                .rev()
                .find(|c| c.module_id == module_id)
                .and_then(|call| call.lent.replace(erased))
        });
        Self {
            module_id,
            previous,
        }
    }
}

impl Drop for LendStoreGuard {
    fn drop(&mut self) {
        let previous = self.previous;
        ACTIVE_CALLS.with(|calls| {
            if let Some(call) = calls
                .borrow_mut()
                .iter_mut()
                .rev()
                .find(|c| c.module_id == self.module_id)
            {
                call.lent = previous;
            }
        });
    }
}

/// The module whose guest call is currently innermost on this thread.
fn current_module_id() -> Option<u32> {
    ACTIVE_CALLS.with(|calls| calls.borrow().last().map(|c| c.module_id))
}

/// Pops the innermost active call for `module_id`.
struct ActiveCallGuard(u32);

impl Drop for ActiveCallGuard {
    fn drop(&mut self) {
        ACTIVE_CALLS.with(|calls| {
            let mut calls = calls.borrow_mut();
            if let Some(pos) = calls.iter().rposition(|c| c.module_id == self.0) {
                calls.remove(pos);
            }
        });
    }
}

/// Returns the store context lent by an active host callback for `module_id`.
///
/// The returned context aliases the store borrowed by the guest call that
/// invoked the callback. The lifetime is the caller's to bound; callers must
/// use it only inside the callback (before `LendStoreGuard` is dropped).
fn lent_store_context<'a>(module_id: u32) -> Option<StoreContextMut<'a, StoreState>> {
    ACTIVE_CALLS.with(|calls| {
        calls
            .borrow()
            .iter()
            .rev()
            .find(|c| c.module_id == module_id)
            .and_then(|c| c.lent)
            .map(|ptr| unsafe {
                // SAFETY: the pointer targets the `Caller`-owned store borrow of
                // the guest call currently executing on this thread. The borrow
                // is suspended for the callback, `LendStoreGuard::drop` clears
                // it before the borrow resumes, and no two guest calls share an
                // instance on one thread.
                std::ptr::read(ptr.cast::<StoreContextMut<'a, StoreState>>())
            })
    })
}

fn registry_get(id: u32) -> Arc<Mutex<WasmiModuleImpl>> {
    REGISTRY
        .read()
        .unwrap_or_else(|e| e.into_inner())
        .get(&id)
        .cloned()
        .unwrap_or_else(|| panic!("unknown instance id {id}"))
}

/// Locks an instance, recovering from a poisoned mutex (a trapped guest must
/// not take the whole runtime down).
fn lock_instance(
    instance: &Arc<Mutex<WasmiModuleImpl>>,
) -> std::sync::MutexGuard<'_, WasmiModuleImpl> {
    instance.lock().unwrap_or_else(|e| e.into_inner())
}

/// Background epoch ticker (v1 stage 1, decision B).
///
/// Wasmtime epoch interruption is coarse-grained: the host bumps a counter on a
/// timer, guest code carries an epoch check per loop back-edge, and a store
/// traps once its deadline has been passed. The ticker owns the wakeup thread
/// and `increment_epoch`s while at least one instance holds it.
struct EpochTicker {
    stop: Arc<std::sync::atomic::AtomicBool>,
    handle: Option<std::thread::JoinHandle<()>>,
}

impl EpochTicker {
    /// Starts a ticker that bumps `engine`'s epoch every `tick` duration.
    fn start(engine: Engine, tick: std::time::Duration) -> Self {
        let stop = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let stop_flag = Arc::clone(&stop);
        let handle = std::thread::Builder::new()
            .name("grain-epoch-ticker".into())
            .spawn(move || {
                while !stop_flag.load(std::sync::atomic::Ordering::Relaxed) {
                    std::thread::sleep(tick);
                    engine.increment_epoch();
                }
            })
            .expect("failed to spawn epoch ticker thread");
        Self {
            stop,
            handle: Some(handle),
        }
    }
}

impl Drop for EpochTicker {
    fn drop(&mut self) {
        self.stop.store(true, std::sync::atomic::Ordering::Relaxed);
        if let Some(handle) = self.handle.take() {
            let _ = handle.join();
        }
    }
}

/// Per-store linear-memory quota enforced through the backend `ResourceLimiter`
/// (v1 stage 1, step 1.8). `memory.grow` past the quota is refused, so a guest
/// cannot grow the heap unbounded; the guest sees a failed `memory.grow`.
#[derive(Clone, Copy)]
struct MemoryLimiter {
    max_bytes: usize,
}

impl wasmtime::ResourceLimiter for MemoryLimiter {
    fn memory_growing(
        &mut self,
        _current: usize,
        desired: usize,
        _maximum: Option<usize>,
    ) -> wasmtime::Result<bool> {
        std::result::Result::Ok(desired <= self.max_bytes)
    }

    fn table_growing(
        &mut self,
        _current: usize,
        _desired: usize,
        _maximum: Option<usize>,
    ) -> wasmtime::Result<bool> {
        std::result::Result::Ok(true)
    }
}

fn default_val(ty: &ValueType) -> Value {
    match ty {
        ValueType::I32 => Value::I32(0),
        ValueType::I64 => Value::I64(0),
        ValueType::F32 => Value::F32(0),
        ValueType::F64 => Value::F64(0),
        ValueType::V128 => Value::V128(0.into()),
        ValueType::Ref(r) => {
            if r.heap_type().is_extern() {
                Value::ExternRef(None)
            } else {
                Value::FuncRef(None)
            }
        }
    }
}
struct WasmiModuleImpl {
    module: Arc<Mutex<Module>>,
    linker: Linker<StoreState>,
    store: Store<StoreState>,
    instance: Option<Instance>,
    threads: Option<Arc<Mutex<Vec<Option<WasmiModuleImpl>>>>>,
    pool: Option<Arc<rayon::ThreadPool>>,
    channels: Option<Arc<Mutex<FunctionChannels>>>,
    /// Keeps the epoch ticker alive for as long as the instance lives.
    /// `None` when epoch interruption is disabled for this module.
    epoch_ticker: Option<EpochTicker>,
    /// Epoch ticks a single guest call may consume (default: 30 s worth).
    /// Only consulted when `epoch_ticker` is `Some`.
    epoch_ticks_per_call: u64,
}

struct StoreState {
    wasi_ctx: Option<WasiP1Ctx>,
    stdout: Option<StreamSink<Vec<u8>>>,
    stderr: Option<StreamSink<Vec<u8>>>,
    functions: HashMap<usize, HostFunction>,
    /// Backend resource limiter consulted on every `memory.grow`.
    limiter: MemoryLimiter,
    /// Total fuel granted to this store (used to derive consumed fuel).
    fuel_added: i64,
    /// Epoch ticks granted to the next guest call (`None` = epoch off).
    epoch_ticks: Option<u64>,
    /// The async host-call in flight for this store, if any (v1 stage 1.4b).
    current_call: Option<CallCtx>,
    /// Cached linear-memory base pointer and size, published to the Dart main
    /// isolate so host callbacks can read guest memory without the store lock.
    memory_ptr: AtomicI64,
    memory_size: AtomicU64,
    // TODO: add to stdin?
}

#[derive(Clone)]
struct HostFunction {
    function_pointer: usize,
    function_id: u32,
    param_types: Vec<ValueTy>,
    result_types: Vec<ValueTy>,
}

/// Process-local handle to one instantiated module.
///
/// The field order must stay `(u32, RustOpaque<CallStack>)` because the Dart
/// bindings (frb-generated, not regenerated in stage 0.9) still deserialize a
/// `(int, CallStack)` tuple. The `CallStack` slot is now only an inert tag:
/// nothing is pushed into it any more, so it carries no `Store` borrow.
#[derive(Clone)]
pub struct GrainWasmModuleId(pub u32, pub RustOpaque<CallStack>);

/// Retained for the Dart wire shape only; the engine never pushes into it.
#[frb(ignore)]
#[derive(Clone, Default)]
pub struct CallStack(#[allow(dead_code)] Arc<RwLock<()>>);

#[derive(Debug, Clone, Copy)]
pub struct GrainWasmInstanceId(pub u32);

fn make_wasi_ctx(
    id: &GrainWasmModuleId,
    wasi_config: &Option<WasiConfigNative>,
) -> Result<Option<WasiP1Ctx>> {
    let Some(wasi_config) = wasi_config else {
        return Ok(None);
    };
    let mut builder = WasiCtxBuilder::new();
    wasi_config.configure_wasi_builder(&mut builder)?;
    if wasi_config.capture_stdout {
        builder.stdout(ModuleIOWriter {
            id: id.clone(),
            is_stdout: true,
        });
    }
    if wasi_config.capture_stderr {
        builder.stderr(ModuleIOWriter {
            id: id.clone(),
            is_stdout: false,
        });
    }
    Ok(Some(builder.build_p1()))
}

#[frb(sync)]
pub fn module_builder(
    module: CompiledModule,
    num_threads: Option<u32>,
    wasi_config: Option<WasiConfigNative>,
    epoch_tick_millis: Option<i64>,
    max_memory_bytes: Option<i64>,
) -> Result<GrainWasmModuleId> {
    let guard = module.0.lock().unwrap();
    let engine = guard.engine().clone();

    let epoch_ticker = epoch_tick_millis
        .filter(|ms| *ms > 0)
        .map(|ms| EpochTicker::start(engine.clone(), std::time::Duration::from_millis(ms as u64)));
    // One guest call may run at most 30 s worth of ticks (default policy; the
    // host can set a tighter per-call deadline through `set_epoch_deadline_ticks`).
    let epoch_ticks_per_call: Option<u64> = epoch_tick_millis
        .filter(|ms| *ms > 0)
        .map(|ms| (30_000 / ms).max(1) as u64);
    let limiter = MemoryLimiter {
        max_bytes: max_memory_bytes.unwrap_or(DEFAULT_MAX_MEMORY_BYTES).max(0) as usize,
    };

    let id = NEXT_ID.fetch_add(1, Ordering::Relaxed) + 1;

    let module_id = GrainWasmModuleId(id, RustOpaque::new(CallStack::default()));

    let mut linker = <Linker<StoreState>>::new(&engine);
    let wasi_ctx = make_wasi_ctx(&module_id, &wasi_config)?;
    if wasi_ctx.is_some() {
        wasmtime_wasi::p1::add_to_linker_sync(&mut linker, |ctx| ctx.wasi_ctx.as_mut().unwrap())?;
    }

    let mut store = Store::new(
        &engine,
        StoreState {
            wasi_ctx,
            stdout: None,
            stderr: None,
            functions: Default::default(),
            limiter,
            fuel_added: 0,
            epoch_ticks: epoch_ticks_per_call,
            current_call: None,
            memory_ptr: AtomicI64::new(0),
            memory_size: AtomicU64::new(0),
        },
    );
    store.limiter(|state| &mut state.limiter);
    // With epoch interruption on, the default deadline of 0 traps immediately;
    // park it far out until the host sets a real per-call deadline.
    store.set_epoch_deadline(u64::MAX / 2);
    let wasm_module = Arc::clone(&module.0);
    let threads = if let Some(num_threads) = num_threads {
        if num_threads <= 1 {
            return Err(anyhow::anyhow!(format!(
                "num_threads must be greater than 1. received: {num_threads}"
            )));
        }
        let threads_vec = (0..num_threads)
            .map(|_index| {
                let mut linker = <Linker<StoreState>>::new(&engine);
                let thread_wasi_ctx = make_wasi_ctx(&module_id, &wasi_config)?;
                if thread_wasi_ctx.is_some() {
                    wasmtime_wasi::p1::add_to_linker_sync(&mut linker, |ctx| {
                        ctx.wasi_ctx.as_mut().unwrap()
                    })?;
                }
                let mut store = Store::new(
                    &engine,
                    StoreState {
                        wasi_ctx: thread_wasi_ctx,
                        stdout: None,
                        stderr: None,
                        functions: Default::default(),
                        limiter,
                        fuel_added: 0,
                        epoch_ticks: epoch_ticks_per_call,
                        current_call: None,
                        memory_ptr: AtomicI64::new(0),
                        memory_size: AtomicU64::new(0),
                    },
                );
                store.limiter(|state| &mut state.limiter);
                store.set_epoch_deadline(u64::MAX / 2);
                Ok(Some(WasmiModuleImpl {
                    module: wasm_module.clone(),
                    linker,
                    store,
                    instance: None,
                    threads: None,
                    pool: None,
                    channels: None,
                    epoch_ticker: None,
                    epoch_ticks_per_call: 0,
                }))
            })
            .collect::<Result<Vec<Option<WasmiModuleImpl>>>>()?;

        Some(Arc::new(Mutex::new(threads_vec)))
    } else {
        None
    };

    let module_builder = WasmiModuleImpl {
        module: wasm_module,
        linker: linker.clone(),
        store,
        instance: None,
        pool: None,
        threads,
        channels: num_threads
            .map(|num_threads| Arc::new(Mutex::new(FunctionChannels::new(num_threads as usize)))),
        epoch_ticker,
        epoch_ticks_per_call: epoch_ticks_per_call.unwrap_or(0),
    };
    REGISTRY
        .write()
        .unwrap_or_else(|e| e.into_inner())
        .insert(id, Arc::new(Mutex::new(module_builder)));

    Ok(module_id)
}

struct ModuleIOWriter {
    id: GrainWasmModuleId,
    is_stdout: bool,
}

impl Write for ModuleIOWriter {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        self.id.with_module(|store| {
            let data = store.data();

            let sink = if self.is_stdout {
                data.stdout.as_ref()
            } else {
                data.stderr.as_ref()
            };
            let mut bytes_written = buf.len();
            if let Some(stream) = sink {
                if stream.add(buf.to_owned()).is_err() {
                    bytes_written = 0;
                }
            }
            std::io::Result::Ok(bytes_written)
        })
    }

    fn flush(&mut self) -> std::io::Result<()> {
        std::io::Result::Ok(())
    }
}

impl StdoutStream for ModuleIOWriter {
    fn async_stream(&self) -> Box<dyn tokio::io::AsyncWrite + Send + Sync> {
        Box::new(ModuleAsyncWriter {
            writer: ModuleIOWriter {
                id: self.id.clone(),
                is_stdout: self.is_stdout,
            },
        })
    }
}

impl IsTerminal for ModuleIOWriter {
    fn is_terminal(&self) -> bool {
        false
    }
}

struct ModuleAsyncWriter {
    writer: ModuleIOWriter,
}

impl tokio::io::AsyncWrite for ModuleAsyncWriter {
    fn poll_write(
        mut self: std::pin::Pin<&mut Self>,
        _cx: &mut std::task::Context<'_>,
        buf: &[u8],
    ) -> std::task::Poll<std::io::Result<usize>> {
        std::task::Poll::Ready(self.writer.write(buf))
    }

    fn poll_flush(
        mut self: std::pin::Pin<&mut Self>,
        _cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<std::io::Result<()>> {
        std::task::Poll::Ready(self.writer.flush())
    }

    fn poll_shutdown(
        self: std::pin::Pin<&mut Self>,
        _cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<std::io::Result<()>> {
        std::task::Poll::Ready(std::io::Result::Ok(()))
    }
}

type WorkerSendRecv = Arc<Mutex<(usize, Sender<FunctionCall>, Receiver<Vec<Val>>)>>;

struct FunctionChannels {
    main_send: Sender<FunctionCall>,
    main_recv: Arc<Mutex<Receiver<FunctionCall>>>,
    workers_out: Vec<Sender<Vec<Val>>>,
    workers: Vec<WorkerSendRecv>,
}

impl FunctionChannels {
    fn new(num_workers: usize) -> Self {
        let (main_send, main_recv) = mpsc::channel::<FunctionCall>();
        let mut workers_out = vec![];
        let mut workers = vec![];
        (0..num_workers).for_each(|index| {
            let (send_out, recv_out) = mpsc::channel::<Vec<Val>>();
            workers_out.push(send_out);
            workers.push(Arc::new(Mutex::new((index, main_send.clone(), recv_out))));
        });

        Self {
            main_send,
            main_recv: Arc::new(Mutex::new(main_recv)),
            workers_out,
            workers,
        }
    }
}

impl GrainWasmInstanceId {
    /// Sets how many further epoch ticks this instance may run before a wasm
    /// trap (v1 stage 1). The host calls this before every synchronous guest
    /// call because, with epoch interruption enabled, the default deadline of
    /// 0 traps immediately.
    ///
    /// Epoch interruption is off for instances created without a ticker; the
    /// call is then a cheap no-op.
    /// Sets how many further epoch ticks this instance may run before a wasm
    /// trap (v1 stage 1). Stores the value on the store so every subsequent
    /// guest call (`call_guest` refreshes the deadline from it) honours it.
    ///
    /// Epoch interruption is off for instances created without a ticker; the
    /// call is then a cheap no-op.
    #[frb(sync)]
    pub fn set_epoch_deadline_ticks(&self, ticks: i64) -> Result<()> {
        if is_reentrant(self.0) {
            return Ok(());
        }
        let instance = registry_get(self.0);
        let mut value = lock_instance(&instance);
        if value.epoch_ticker.is_some() {
            let ticks = ticks.max(0) as u64;
            value.store.data_mut().epoch_ticks = Some(ticks);
            value.store.set_epoch_deadline(ticks);
        }
        Ok(())
    }

    #[frb(sync)]
    pub fn exports(&self) -> Vec<ModuleExportValue> {
        let instance = registry_get(self.0);
        let mut value = lock_instance(&instance);
        let instance = value.instance.unwrap();
        let l = instance
            .exports(&mut value.store)
            .map(|e| (e.name().to_owned(), e.into_extern()))
            .collect::<Vec<(String, wasmtime::Extern)>>();

        l.into_iter()
            .map(|e| ModuleExportValue::from_export(e, &value.store))
            .collect()
    }

    /// Publishes the linear-memory base pointer/size so host callbacks running
    /// on the Dart main isolate can read guest memory without taking the
    /// instance lock (v1 stage 1.4b). Call after instantiate and after mem grow.
    #[frb(sync)]
    pub fn refresh_memory_view(&self) -> Result<()> {
        let instance = registry_get(self.0);
        let mut value = lock_instance(&instance);
        let Some(instance) = value.instance else {
            return Ok(());
        };
        if let Some(memory) = instance.get_memory(&mut value.store, "memory") {
            let data = memory.data(&value.store);
            let ptr = data.as_ptr() as usize as i64;
            let size = data.len() as u64;
            value
                .store
                .data_mut()
                .memory_ptr
                .store(ptr, Ordering::Relaxed);
            value
                .store
                .data_mut()
                .memory_size
                .store(size, Ordering::Relaxed);
        }
        Ok(())
    }
}

impl GrainWasmModuleId {
    #[frb(sync)]
    pub fn instantiate_sync(&self) -> Result<GrainWasmInstanceId> {
        Ok(self.instantiate()?)
    }

    pub fn instantiate(&self) -> Result<GrainWasmInstanceId> {
        let module_arc = registry_get(self.0);
        let mut module = lock_instance(&module_arc);
        if module.instance.is_some() {
            return Err(anyhow::anyhow!("Instance already exists"));
        }
        let module = &mut *module;
        let instance = {
            let WasmiModuleImpl {
                linker,
                store,
                module: wasm_module,
                ..
            } = module;
            linker.instantiate(store, &wasm_module.lock().unwrap())?
        };

        module.instance = Some(instance);
        let threads = module.threads.take();
        if let Some(threads) = threads {
            let len = {
                let mut threads_i = threads.lock().unwrap();
                for thread in threads_i.iter_mut() {
                    let thread = thread.as_mut().unwrap();
                    let thread_instance = thread
                        .linker
                        .instantiate(&mut thread.store, &thread.module.lock().unwrap())?;
                    thread.instance = Some(thread_instance);
                }
                threads_i.len()
            };

            let pool = rayon::ThreadPoolBuilder::new()
                .num_threads(len)
                .start_handler(move |index| {
                    STORE.with(|cell| {
                        let t = threads.clone();
                        let mut threads = t.lock().unwrap();
                        let mut local_store = cell.borrow_mut();
                        *local_store = Some(threads[index].take().unwrap());
                    })
                })
                .build()
                .unwrap();
            module.pool = Some(Arc::new(pool));
            // let channels = module.channels.take().unwrap();
            // let module_id = self.0;
            // let runtime = tokio::runtime::Builder::new_current_thread()
            //     .max_blocking_threads(1)
            //     .worker_threads(1)
            //     .enable_all()
            //     .build()
            //     .unwrap();

            // runtime.block_on(async move {
            //     // module.runtime = Some(runtime);
            //     // TODO: only do this when using runParallel, use select for waiting a finish signal

            //     // runtime.block_on(async move {
            //     let c = channels.lock().unwrap();
            //     c.main_recv.iter().for_each(|req| {
            //         let worker = &c.workers_out[req.worker_index];

            //         let mut results = (0..req.num_results)
            //             .map(|_| default_val(&ValType::I32))
            //             .collect::<Vec<_>>();

            //         // TODO: use same module instance
            //         GrainWasmModuleId(module_id)
            //             .with_module_mut(|ctx| {
            //                 let f: WasmFunction =
            //                     unsafe { std::mem::transmute(req.function_pointer) };
            //                 Self::execute_function(ctx, req.args, f, req.function_id, &mut results)
            //             })
            //             .unwrap();
            //         worker.send(results).unwrap();
            //     })
            //     // });
            // });
        }

        Ok(GrainWasmInstanceId(self.0))
    }

    fn map_function(
        m: &mut WasmiModuleImpl,
        func: &Func,
        thread_index: usize,
        new_context: StoreContextMut<'_, StoreState>,
    ) -> RustOpaque<WFunc> {
        let raw_id = func.to_raw(&mut m.store) as usize;
        let hf = m.store.data().functions.get(&raw_id).unwrap();
        let ff = Self::_create_function(
            new_context,
            hf.clone(),
            Some(m.channels.as_ref().unwrap().lock().unwrap().workers[thread_index].clone()),
        )
        .unwrap();
        ff
    }

    #[frb(sync)]
    pub fn link_imports(&self, imports: Vec<ModuleImport>) -> Result<()> {
        let module_arc = registry_get(self.0);
        let mut m = lock_instance(&module_arc);
        if m.instance.is_some() {
            return Err(anyhow::anyhow!("Instance already exists"));
        }
        for import in imports.iter() {
            let WasmiModuleImpl { linker, store, .. } = &mut *m;
            linker.define(store, &import.module, &import.name, &import.value)?;
        }
        if let Some(threads) = m.threads.clone().as_ref() {
            for (thread_index, thread) in &mut threads.lock().unwrap().iter_mut().enumerate() {
                let thread = thread.as_mut().unwrap();
                for import in imports.iter() {
                    let mapped_value = match &import.value {
                        ExternalValue::Func(f) => {
                            let ff = Self::map_function(
                                &mut m,
                                &f.func_wasmtime,
                                thread_index,
                                thread.store.as_context_mut(),
                            );
                            ExternalValue::Func(ff)
                        }
                        ExternalValue::SharedMemory(m) => ExternalValue::SharedMemory(m.clone()),
                        ExternalValue::Global(g) => {
                            let ty = g.ty(&m.store);
                            let v = match g.get(&mut m.store) {
                                Val::FuncRef(Some(v)) => {
                                    let ff = Self::map_function(
                                        &mut m,
                                        &v,
                                        thread_index,
                                        thread.store.as_context_mut(),
                                    );
                                    Val::FuncRef(Some(ff.func_wasmtime))
                                }
                                v => v,
                            };
                            let global = Global::new(&mut thread.store, ty, v)?;
                            ExternalValue::Global(RustOpaque::new(global))
                        }
                        ExternalValue::Memory(mem) => {
                            let ty = mem.ty(&m.store);
                            // TODO: should we copy the memory contents?
                            let memory = Memory::new(&mut thread.store, ty)?;
                            ExternalValue::Memory(RustOpaque::new(memory))
                        }
                        ExternalValue::Table(t) => {
                            let ty = t.ty(&m.store);
                            let fill_value: Option<Val> = if t.size(&m.store) > 0 {
                                let v = t.get(&mut m.store, 0);
                                if let Some(Ref::Func(Some(v))) = v {
                                    let ff = Self::map_function(
                                        &mut m,
                                        &v,
                                        thread_index,
                                        thread.store.as_context_mut(),
                                    );
                                    Some(Val::FuncRef(Some(ff.func_wasmtime)))
                                } else {
                                    v.map(Val::from)
                                }
                            } else {
                                None
                            };
                            let v = fill_value
                                .and_then(|val| val.ref_())
                                .unwrap_or_else(|| Ref::null(ty.element().heap_type()));
                            let table = Table::new(&mut thread.store, ty, v)?;
                            ExternalValue::Table(RustOpaque::new(table))
                        }
                    };

                    thread.linker.define(
                        &mut thread.store,
                        &import.module,
                        &import.name,
                        &mapped_value,
                    )?;
                }
            }
        }
        Ok(())
    }

    pub fn stdio_stream(&self, sink: StreamSink<Vec<u8>>, kind: StdIOKind) -> Result<()> {
        self.with_module_mut(|mut store| {
            let store_state = store.data_mut();
            {
                let value = match kind {
                    StdIOKind::stdout => &store_state.stdout,
                    StdIOKind::stderr => &store_state.stderr,
                };
                if value.is_some() {
                    return Err(anyhow::anyhow!("Stream sink already set"));
                }
            }
            match kind {
                StdIOKind::stdout => store_state.stdout = Some(sink),
                StdIOKind::stderr => store_state.stderr = Some(sink),
            };
            Ok(())
        })
    }

    /// Installs the Dart-side host-call sink for this instance (v1 stage 1.4b).
    /// After this, host imports fired on a worker thread are forwarded to the
    /// Dart main isolate instead of calling Dart synchronously on the worker
    /// (which would both block the UI and risk cross-thread FFI).
    pub fn enable_host_calls(&self, sink: StreamSink<HostCallEvent>) -> Result<()> {
        HOST_CALL_SINKS
            .write()
            .unwrap_or_else(|e| e.into_inner())
            .insert(self.0, Arc::new(Mutex::new(sink)));
        Ok(())
    }

    pub fn dispose(&self) -> Result<()> {
        REGISTRY
            .write()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&self.0);
        HOST_CALL_SINKS
            .write()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&self.0);
        Ok(())
    }

    #[frb(sync)]
    pub fn call_function_handle_sync(
        &self,
        func: RustOpaque<WFunc>,
        args: Vec<WasmVal>,
    ) -> Result<Vec<WasmVal>> {
        self.call_function_handle(func, args)
    }

    pub fn call_function_handle(
        &self,
        func: RustOpaque<WFunc>,
        args: Vec<WasmVal>,
    ) -> Result<Vec<WasmVal>> {
        let func: Func = func.func_wasmtime;
        // A call re-entering this same instance from a host callback must not
        // take the instance lock again: the outer call holds it, and its store
        // borrow is lent to us by `execute_function`.
        if is_reentrant(self.0) {
            return self.call_guest(func, args);
        }
        ACTIVE_CALLS.with(|calls| {
            calls.borrow_mut().push(ActiveCall {
                module_id: self.0,
                lent: None,
            })
        });
        let _active = ActiveCallGuard(self.0);
        self.call_guest(func, args)
    }

    /// Runs a guest call on the current thread's borrowed store (sync path).
    fn call_guest(&self, func: Func, args: Vec<WasmVal>) -> Result<Vec<WasmVal>> {
        self.with_module_mut(|mut store| {
            // Refresh the epoch deadline before every guest call: with epoch
            // interruption enabled the deadline is relative to "now" and a
            // stale one would either trap at once or never fire. Re-entrant
            // calls inherit the outer deadline untouched (their store ctx is
            // lent, and this branch is skipped for them by `is_reentrant`).
            let ticks = store.data().epoch_ticks.unwrap_or(0);
            if ticks > 0 {
                store.set_epoch_deadline(ticks);
            }
            let mut outputs: Vec<Value> =
                func.ty(&store).results().map(|t| default_val(&t)).collect();
            let inputs: Vec<Value> = args.into_iter().map(|v| v.to_val()).collect();
            func.call(&mut store, inputs.as_slice(), &mut outputs)?;
            Ok(outputs.into_iter().map(WasmVal::from_val).collect())
        })
    }

    /// Sets how many further epoch ticks the current instance may run before a
    /// wasm trap (v1 stage 1). `ticks <= 0` restores the instance default.
    ///
    /// Stored on the store: `call_guest` refreshes the deadline from it before
    /// every guest call, so raw exported calls honour it too.
    #[frb(sync)]
    pub fn set_epoch_deadline_ticks(&self, ticks: i64) -> Result<()> {
        if is_reentrant(self.0) {
            return Ok(());
        }
        let instance = registry_get(self.0);
        let mut module = lock_instance(&instance);
        if module.epoch_ticker.is_some() {
            let effective = if ticks > 0 {
                ticks as u64
            } else {
                module.epoch_ticks_per_call
            };
            module.store.data_mut().epoch_ticks = (effective > 0).then_some(effective);
            module.store.set_epoch_deadline(effective.max(1));
        }
        Ok(())
    }

    /// Polls `take_result(handle)` inside the instance lock and returns the
    /// decoded result string when ready (async path, v1 stage 1.4b).
    ///
    /// Returns `None` when the guest is still pending. Doing the pointer read
    /// and free here means the Dart main isolate never touches guest memory
    /// while a worker thread holds the store lock (which would deadlock).
    pub fn async_take_result(&self, handle: i32) -> Result<Option<String>> {
        let instance = registry_get(self.0);
        let mut value = lock_instance(&instance);
        let inst = value
            .instance
            .ok_or_else(|| anyhow::anyhow!("instance not created"))?;
        let take = inst
            .get_func(&mut value.store, "take_result")
            .ok_or_else(|| anyhow::anyhow!("missing take_result export"))?;
        // Establish CallCtx + the worker-thread guard: take_result may itself
        // invoke grain_event_wait, which must be answered natively here.
        let outputs =
            self.call_guest_on_store(&mut value.store, take, vec![WasmVal::i32(handle)])?;
        let ptr = outputs.first().and_then(WasmVal::as_i32).unwrap_or(0);
        if ptr <= 0 {
            return Ok(None);
        }
        let ptr = ptr as usize;
        let memory = inst
            .get_memory(&mut value.store, "memory")
            .ok_or_else(|| anyhow::anyhow!("plugin does not export linear memory"))?;
        let data = memory.data(&value.store);
        let start = ptr;
        let end = data[start..]
            .iter()
            .position(|b| *b == 0)
            .map(|n| start + n)
            .unwrap_or(data.len());
        let text = String::from_utf8_lossy(&data[start..end]).into_owned();
        if let Some(free) = inst.get_func(&mut value.store, "free_result") {
            self.call_guest_on_store(&mut value.store, free, vec![WasmVal::i32(ptr as i32)])?;
        }
        Ok(Some(text))
    }

    /// Reads `last_error()` inside the instance lock (async path).
    /// Reads the guest's terminal error for [handle] inside the instance lock
    /// (async path). Prefers the v1 per-task export `last_error_for(handle)`
    /// and falls back to the global `last_error()` slot for v0.2 plugins.
    pub fn async_last_error(&self, handle: i32) -> Result<Option<String>> {
        let instance = registry_get(self.0);
        let mut value = lock_instance(&instance);
        let inst = value
            .instance
            .ok_or_else(|| anyhow::anyhow!("instance not created"))?;
        let (err, inputs) = match inst.get_func(&mut value.store, "last_error_for") {
            Some(f) => (f, vec![WasmVal::i32(handle)]),
            None => match inst.get_func(&mut value.store, "last_error") {
                Some(f) => (f, vec![]),
                None => return Ok(None),
            },
        };
        let outputs = self.call_guest_on_store(&mut value.store, err, inputs)?;
        let ptr = outputs.first().and_then(WasmVal::as_i32).unwrap_or(0);
        if ptr <= 0 {
            return Ok(None);
        }
        let ptr = ptr as usize;
        let memory = inst
            .get_memory(&mut value.store, "memory")
            .ok_or_else(|| anyhow::anyhow!("plugin does not export linear memory"))?;
        let data = memory.data(&value.store);
        let end = data[ptr..]
            .iter()
            .position(|b| *b == 0)
            .map(|n| ptr + n)
            .unwrap_or(data.len());
        let text = String::from_utf8_lossy(&data[ptr..end]).into_owned();
        if let Some(free) = inst.get_func(&mut value.store, "free_result") {
            self.call_guest_on_store(&mut value.store, free, vec![WasmVal::i32(ptr as i32)])?;
        }
        Ok(Some(text))
    }

    /// Allocates `len` bytes in the guest and writes `data` + NUL into them
    /// (async path). Returns the pointer, or a negative error code.
    pub fn async_alloc_and_write(&self, data: Vec<u8>) -> Result<i32> {
        let instance = registry_get(self.0);
        let mut value = lock_instance(&instance);
        let inst = value
            .instance
            .ok_or_else(|| anyhow::anyhow!("instance not created"))?;
        let alloc = inst
            .get_func(&mut value.store, "alloc")
            .ok_or_else(|| anyhow::anyhow!("missing alloc export"))?;
        let total = data.len() + 1;
        let outputs =
            self.call_guest_on_store(&mut value.store, alloc, vec![WasmVal::i32(total as i32)])?;
        let ptr = outputs.first().and_then(WasmVal::as_i32).unwrap_or(0);
        if ptr <= 0 {
            return Ok(-1);
        }
        let ptr = ptr as usize;
        let memory = inst
            .get_memory(&mut value.store, "memory")
            .ok_or_else(|| anyhow::anyhow!("plugin does not export linear memory"))?;
        memory.write(&mut value.store, ptr, &data)?;
        memory.write(&mut value.store, ptr + data.len(), &[0u8])?;
        Ok(ptr as i32)
    }

    /// Frees a guest buffer previously returned by `alloc` (async path).
    pub fn async_dealloc(&self, ptr: i32, len: i32) -> Result<()> {
        let instance = registry_get(self.0);
        let mut value = lock_instance(&instance);
        let inst = value
            .instance
            .ok_or_else(|| anyhow::anyhow!("instance not created"))?;
        if let Some(f) = inst.get_func(&mut value.store, "dealloc") {
            self.call_guest_on_store(
                &mut value.store,
                f,
                vec![WasmVal::i32(ptr), WasmVal::i32(len)],
            )?;
        }
        Ok(())
    }

    /// Async guest call by export name (v1 stage 1.4b).
    pub fn call_function_by_name(&self, name: String, args: Vec<WasmVal>) -> Result<Vec<WasmVal>> {
        let instance = registry_get(self.0);
        let mut value = lock_instance(&instance);
        let inst = value.instance.unwrap();
        let func = inst
            .get_func(&mut value.store, &name)
            .ok_or_else(|| anyhow::anyhow!("no such export: {name}"))?;
        // Dispatch through the standard path; the instance lock is already
        // held by this thread so `call_func`'s re-entrancy check does not fire
        // (ACTIVE_CALLS is per-thread and empty here), and `call_guest`
        // re-locks. Call the guest directly on this store instead.
        self.call_guest_on_store(&mut value.store, func, args)
    }

    /// Runs one guest call directly on a store this thread already locks.
    /// Used by [call_function_by_name] on a frb pool thread; never decodes
    /// Dart opaques and never re-takes the instance lock.
    fn call_guest_on_store(
        &self,
        store: &mut Store<StoreState>,
        func: Func,
        args: Vec<WasmVal>,
    ) -> Result<Vec<WasmVal>> {
        let call_id = host_call_sink(self.0).map(|_| NEXT_CALL_ID.fetch_add(1, Ordering::Relaxed));
        let _async_guard = call_id.map(|_| ExecutingAsyncGuard::install());
        let ticks = store.data().epoch_ticks.unwrap_or(0);
        if ticks > 0 {
            store.set_epoch_deadline(ticks);
        }
        let call = call_id.map(|id| {
            let live = LiveExecution {
                memory_ptr: AtomicI64::new(store.data().memory_ptr.load(Ordering::Relaxed)),
                memory_size: AtomicU64::new(store.data().memory_size.load(Ordering::Relaxed)),
            };
            LIVE_EXECUTIONS
                .write()
                .unwrap_or_else(|e| e.into_inner())
                .insert(id, Arc::new(live));
            CallCtx {
                module_id: self.0,
                call_id: id,
            }
        });
        store.data_mut().current_call = call.clone();
        let inputs: Vec<Value> = args.into_iter().map(|v| v.to_val()).collect();
        let mut outputs: Vec<Value> = func
            .ty(&*store)
            .results()
            .map(|t| default_val(&t))
            .collect();
        let result = func.call(&mut *store, inputs.as_slice(), &mut outputs);
        store.data_mut().current_call = None;
        if let Some(id) = call_id {
            LIVE_EXECUTIONS
                .write()
                .unwrap_or_else(|e| e.into_inner())
                .remove(&id);
        }
        result?;
        Ok(outputs.into_iter().map(WasmVal::from_val).collect())
    }

    pub fn call_function_handle_parallel(
        &self,
        func_name: String,
        args: Vec<WasmVal>,
        num_tasks: u32,
        function_stream: StreamSink<ParallelExec>,
    ) {
        use rayon::prelude::*;

        let (num_params, result_types, pool, channels) = {
            let module_arc = registry_get(self.0);
            let mut module = lock_instance(&module_arc);

            let func: Func = module
                .instance
                .unwrap()
                .get_func(&mut module.store, &func_name)
                .unwrap();
            let num_params = func.ty(&module.store).params().count();
            if (num_params == 0 && !args.is_empty())
                || (num_params != 0 && !args.len().is_multiple_of(num_params))
                || num_params * (num_tasks as usize) != args.len()
            {
                let _ = function_stream.add(ParallelExec::Err(format!(
                    "Number of arguments must be a multiple of {num_params}"
                )));
                return;
            }
            let result_types: Vec<ValType> = func.ty(&module.store).results().collect();

            (
                num_params,
                result_types,
                module.pool.clone(),
                module.channels.clone(),
            )
        };

        if let (Some(pool), Some(channels)) = (pool, channels) {
            let args: Vec<Value> = args.into_iter().map(|v| v.to_val()).collect();

            let main_send = channels.lock().unwrap().main_send.clone();
            // TODO: try with tokio
            std::thread::spawn(move || {
                let value: std::result::Result<Vec<WasmVal>, anyhow::Error> = pool.install(|| {
                    let iter: Vec<&[Val]> = if args.is_empty() {
                        (0..num_tasks).map(|_| [].as_slice()).collect()
                    } else {
                        args.chunks_exact(num_params).collect()
                    };

                    let v = iter
                        .par_iter()
                        .map(|inputs| {
                            STORE.with(|cell| {
                                let mut c = cell.borrow_mut();
                                let m = c.as_mut().unwrap();

                                let mut outputs: Vec<Value> =
                                    result_types.iter().map(default_val).collect();
                                let func = m
                                    .instance
                                    .unwrap()
                                    .get_func(&mut m.store, &func_name)
                                    .unwrap();
                                func.call(&mut m.store, inputs, &mut outputs)?;
                                Ok(outputs
                                    .into_iter()
                                    .map(WasmVal::from_val)
                                    .collect::<Vec<WasmVal>>())
                            })
                        })
                        .collect::<Result<Vec<Vec<WasmVal>>>>()?
                        .into_iter()
                        .flatten()
                        .collect::<Vec<WasmVal>>();
                    Ok(v)
                });
                // TODO: don't unwrap
                main_send
                    .send(FunctionCall {
                        // TODO: don't unwrap
                        args: value.unwrap(),
                        function_id: 0,
                        function_pointer: 0,
                        num_results: 0,
                        worker_index: 0,
                    })
                    .unwrap();
            });
            let main_recv = channels.lock().unwrap().main_recv.clone();
            let main_recv_c = main_recv.lock().unwrap();
            loop {
                let req = main_recv_c.recv().unwrap();
                if req.function_pointer == 0 {
                    let _ = function_stream.add(ParallelExec::Ok(req.args));
                    return;
                }
                let _ = function_stream.add(ParallelExec::Call(req));
                // TODO: try this code with sync function
                // let worker = &c.workers_out[req.worker_index];

                // let mut results = (0..req.num_results)
                //     .map(|_| default_val(&ValType::I32))
                //     .collect::<Vec<_>>();

                // // TODO: use same module instance
                // self.with_module_mut(|ctx| {
                //     let f: WasmFunction = unsafe { std::mem::transmute(req.function_pointer) };
                //     Self::execute_function(ctx, req.args, f, req.function_id, &mut results)
                // })
                // .unwrap();
                // worker.send(results).unwrap();
            }
        } else {
            let _ = function_stream.add(ParallelExec::Err(
                "Instance has no thread pool configured".to_string(),
            ));
        }
    }

    #[frb(sync)]
    pub fn worker_execution(&self, worker_index: u32, results: Vec<WasmVal>) -> Result<()> {
        // Only the channel table is needed; clone it out and drop the instance
        // lock so a worker feeding back results never contends with guest code.
        let channels = {
            let module_arc = registry_get(self.0);
            let module = lock_instance(&module_arc);
            module.channels.clone()
        };
        let worker = &channels.as_ref().unwrap().lock().unwrap().workers_out[worker_index as usize];

        worker.send(results.into_iter().map(|v| v.to_val()).collect())?;
        Ok(())
    }

    fn with_module_mut<T>(&self, f: impl FnOnce(StoreContextMut<'_, StoreState>) -> T) -> T {
        // Re-entrant call from a host callback: reuse the borrow the active
        // guest call already owns instead of re-locking this instance.
        if let Some(ctx) = lent_store_context(self.0) {
            return f(ctx);
        }
        let instance = registry_get(self.0);
        let mut module = lock_instance(&instance);
        f(module.store.as_context_mut())
    }

    fn with_module<T>(&self, f: impl FnOnce(&StoreContext<'_, StoreState>) -> T) -> T {
        if let Some(ctx) = lent_store_context(self.0) {
            let ctx = ctx.as_context();
            return f(&ctx);
        }
        let instance = registry_get(self.0);
        let module = lock_instance(&instance);
        f(&module.store.as_context())
    }

    #[frb(sync)]
    pub fn get_function_type(&self, func: RustOpaque<WFunc>) -> FuncTy {
        self.with_module(|store| (&func.func_wasmtime.ty(store)).into())
    }

    #[frb(sync)]
    pub fn create_function(
        &self,
        function_pointer: i64,
        function_id: u32,
        param_types: Vec<ValueTy>,
        result_types: Vec<ValueTy>,
    ) -> Result<RustOpaque<WFunc>> {
        self.with_module_mut(|store| {
            Self::_create_function(
                store,
                HostFunction {
                    function_pointer: function_pointer as usize,
                    function_id,
                    param_types,
                    result_types,
                },
                None,
            )
        })
    }

    #[frb(sync)]
    fn _create_function(
        mut store: StoreContextMut<'_, StoreState>,
        hf: HostFunction,
        worker_channel: Option<WorkerSendRecv>,
    ) -> Result<RustOpaque<WFunc>> {
        let p: usize = hf.function_pointer.try_into().unwrap();
        let f: WasmFunction = unsafe { std::mem::transmute(p) };
        let engine = store.as_context().engine().clone();
        let func = Func::new(
            store.as_context_mut(),
            FuncType::new(
                &engine,
                hf.param_types.iter().cloned().map(ValueType::from),
                hf.result_types.iter().cloned().map(ValueType::from),
            ),
            move |caller, params, results| -> wasmtime::Result<()> {
                let mapped: Vec<WasmVal> = params
                    .iter()
                    .map(|a| WasmVal::from_val(a.clone()))
                    .collect();
                if let Some(worker_channel) = worker_channel.clone() {
                    let guard = worker_channel.lock().unwrap();
                    // TODO: use StreamSink directly
                    guard
                        .1
                        .send(FunctionCall {
                            args: mapped,
                            function_id: hf.function_id,
                            function_pointer: hf.function_pointer,
                            num_results: results.len(),
                            worker_index: guard.0,
                        })
                        .map_err(|e| wasmtime::Error::msg(e.to_string()))?;
                    let output = guard
                        .2
                        .recv()
                        .map_err(|e| wasmtime::Error::msg(e.to_string()))?;
                    let mut outputs = output.into_iter();
                    for value in results {
                        *value = outputs.next().unwrap();
                    }
                    return std::result::Result::Ok(());
                }

                // Pass the `Caller` down explicitly. `execute_function` lends
                // the store borrow to re-entrant call stubs only for the
                // duration of the Dart callback, so no transmuted context ever
                // outlives the call.
                Self::execute_function(caller, mapped, f, hf.function_id, results)
                    .map_err(|e| wasmtime::Error::msg(e.to_string()))?;
                std::result::Result::Ok(())
            },
        );
        let raw_id = unsafe { func.to_raw(&mut store) as usize };
        store.data_mut().functions.insert(raw_id, hf);
        Ok(RustOpaque::new(func.into()))
    }

    fn execute_function(
        mut caller: Caller<'_, StoreState>,
        mapped: Vec<WasmVal>,
        f: WasmFunction,
        function_id: u32,
        results: &mut [Val],
    ) -> Result<()> {
        // Async transport (v1 stage 1.4b): when the enclosing guest call runs
        // on a worker thread with a Dart sink installed, forward the host call
        // and block only this worker thread on the reply. The Dart main isolate
        // answers it without ever touching the instance lock.
        let async_call = caller.data().current_call.clone();
        if let Some(active) = async_call {
            // `grain_event_wait` is answered entirely in Rust on the worker:
            // its job is to copy a completed capability response into guest
            // memory, and doing that from the Dart isolate would take the
            // store lock that this worker holds (deadlock).
            if is_event_wait_fn(active.module_id, function_id) {
                let handle = mapped.first().and_then(|v| v.as_i32()).unwrap_or(0);
                let buf_ptr = mapped.get(1).and_then(|v| v.as_i32()).unwrap_or(0);
                let buf_cap = mapped.get(2).and_then(|v| v.as_i32()).unwrap_or(0);
                // `EVENT_RESPONSES` 只存**已完成**的响应（宿主完成后才
                // `post_event_response` 插入），所以：
                //   None  = 宿主尚未完成 → 返回 0（pending），guest 下轮再试；
                //   Some  = 已完成 → 判容量。
                // 关键：容量不够时返回 -1 但**不能删**——PDK/dushe3 约定收到
                // -1 就翻倍缓冲重试（64 KiB 起）。旧代码先 remove 再判容量，
                // 返回 -1 时响应已丢，guest 重试拿到 None→0（伪装成 pending），
                // pump 又查不到在途宿主工作，于是所有 >64 KiB 的响应在
                // off-main 路径上永远挂到超时。只有真正投递成功才删。
                // 这与 Dart 同步路径 `_eventWait` 的语义一致。
                let map = EVENT_RESPONSES
                    .read()
                    .unwrap_or_else(|e| e.into_inner())
                    .get(&active.module_id)
                    .cloned();
                let written = match map {
                    None => 0,
                    Some(responses) => {
                        let mut guard = responses.lock().unwrap_or_else(|e| e.into_inner());
                        match guard.get(&handle) {
                            None => 0,
                            Some(text) if text.len() > buf_cap.max(0) as usize => -1,
                            Some(text) => {
                                let bytes = text.as_bytes();
                                let len = bytes.len();
                                if let Some(memory) = caller.get_export("memory") {
                                    if let Some(memory) = memory.into_memory() {
                                        let _ = memory.write(
                                            &mut caller,
                                            buf_ptr.max(0) as usize,
                                            bytes,
                                        );
                                    }
                                }
                                // 只有真正投递成功才移除。
                                guard.remove(&handle);
                                len as i32
                            }
                        }
                    }
                };
                if let Some(out) = results.first_mut() {
                    *out = Val::I32(written);
                }
                return Ok(());
            }
            // Async transport (v1 stage 1.4b): on a frb pool thread a Dart
            // native callback is illegal, so ALWAYS forward and block only
            // this worker thread on the reply.
            if let Some(sink) = host_call_sink(active.module_id) {
                let call_id = active.call_id;
                let (tx, rx) = mpsc::channel::<Vec<WasmVal>>();
                CALL_REPLIES
                    .write()
                    .unwrap_or_else(|e| e.into_inner())
                    .insert(call_id, tx);
                let (mem_ptr, mem_size) = live_memory(call_id).unwrap_or((0, 0));
                let event = HostCallEvent {
                    call_id: call_id.try_into().unwrap_or(0),
                    function_id,
                    args: mapped.clone(),
                    num_results: results.len() as u32,
                    module_id: active.module_id,
                    memory_ptr: mem_ptr,
                    memory_size: mem_size as i64,
                };
                {
                    let guard = sink.lock().unwrap_or_else(|e| e.into_inner());
                    guard.add(event).map_err(|e| anyhow::anyhow!("{e}"))?;
                }
                let output = rx.recv().map_err(|_| {
                    anyhow::anyhow!("host callback reply channel closed (call {call_id})")
                })?;
                CALL_REPLIES
                    .write()
                    .unwrap_or_else(|e| e.into_inner())
                    .remove(&call_id);
                if output.len() != results.len() {
                    return Err(anyhow::anyhow!("Invalid output length"));
                }
                let mut outputs = output.into_iter();
                for value in results {
                    *value = outputs.next().unwrap().to_val();
                }
                return Ok(());
            }
        }

        // Hard guard: a Dart native callback on a frb pool thread is
        // undefined behaviour (`Cannot invoke native callback outside an
        // isolate`). This path must only ever run on the isolate's own thread.
        if executing_async() {
            return Err(anyhow::anyhow!(
                "host import reached the Dart callback on a worker thread; \
                 the async host-call sink is missing for module {}",
                caller
                    .data()
                    .current_call
                    .as_ref()
                    .map(|c| c.module_id)
                    .unwrap_or(0)
            ));
        }

        let inputs = vec![mapped].into_dart();

        // The Dart host callback may re-enter the store (it reads/writes guest
        // memory through the exports). Wasmtime owns the store borrow behind
        // this `Caller`, so lend a reborrow of it to those stubs for exactly
        // this callback's duration; the guard clears it before returning.
        // The reborrow must live in a local bound before the guard takes its
        // address: taking `&mut` of a temporary would dangle immediately.
        let mut ctx = caller.as_context_mut();
        let _lent = current_module_id().map(|id| LendStoreGuard::install(id, &mut ctx));

        let output: Vec<WasmVal> = unsafe {
            let pointer = flutter_rust_bridge::for_generated::new_leak_box_ptr(inputs);
            let result = f(function_id, pointer);
            pointer.drop_in_place();
            result.cst_decode()
        };

        if output.len() != results.len() {
            return Err(anyhow::anyhow!("Invalid output length"));
        } else if output.is_empty() {
            return Ok(());
        }
        let mut outputs = output.into_iter();
        for value in results {
            *value = outputs.next().unwrap().to_val();
        }
        Ok(())
    }

    #[frb(sync)]
    pub fn create_memory(&self, memory_type: MemoryTy) -> Result<RustOpaque<Memory>> {
        self.with_module_mut(|store| {
            let mem_type = memory_type.to_memory_type()?;
            let memory = Memory::new(store, mem_type).map_err(to_anyhow)?;
            Ok(RustOpaque::new(memory))
        })
    }

    #[frb(sync)]
    pub fn create_global(&self, value: WasmVal, mutable: bool) -> Result<RustOpaque<Global>> {
        self.with_module_mut(|mut store| {
            let mapped = value.to_val();
            let mapped_ty = mapped.ty(&store)?;
            let global = Global::new(
                &mut store,
                GlobalType::new(
                    mapped_ty,
                    if mutable {
                        Mutability::Var
                    } else {
                        Mutability::Const
                    },
                ),
                mapped,
            )?;
            Ok(RustOpaque::new(global))
        })
    }

    #[frb(sync)]
    pub fn create_table(&self, value: WasmVal, table_type: TableArgs) -> Result<RustOpaque<Table>> {
        self.with_module_mut(|mut store| {
            let mapped_value = value.to_val();
            let val_ty = mapped_value.ty(&store)?;
            let elem_ty = val_ty
                .as_ref()
                .ok_or_else(|| anyhow::anyhow!("table element must be a reference type"))?
                .clone();
            let table = Table::new(
                &mut store,
                TableType::new(elem_ty, table_type.minimum, table_type.maximum)
                    .map_err(to_anyhow)?,
                mapped_value
                    .ref_()
                    .ok_or_else(|| anyhow::anyhow!("table init value must be a reference value"))?,
            )
            .map_err(to_anyhow)?;
            Ok(RustOpaque::new(table))
        })
    }

    // GLOBAL

    #[frb(sync)]
    pub fn get_global_type(&self, global: RustOpaque<Global>) -> GlobalTy {
        self.with_module(|store| (&global.ty(store)).into())
    }

    #[frb(sync)]
    pub fn get_global_value(&self, global: RustOpaque<Global>) -> WasmVal {
        self.with_module_mut(|store| WasmVal::from_val(global.get(store)))
    }

    #[frb(sync)]
    pub fn set_global_value(&self, global: RustOpaque<Global>, value: WasmVal) -> Result<()> {
        self.with_module_mut(|mut store| {
            let mapped = value.to_val();
            global
                .set(&mut store, mapped)
                .map(|_| ())
                .map_err(to_anyhow)
        })
    }

    // MEMORY

    #[frb(sync)]
    pub fn get_memory_type(&self, memory: RustOpaque<Memory>) -> MemoryTy {
        self.with_module(|store| (&memory.ty(store)).into())
    }

    #[frb(sync)]
    pub fn get_memory_data(&self, memory: RustOpaque<Memory>) -> Vec<u8> {
        self.with_module(|store| memory.data(store).to_owned())
    }

    #[frb(sync)]
    pub fn get_memory_data_pointer(&self, memory: RustOpaque<Memory>) -> usize {
        self.with_module(|store| memory.data(store).as_ptr() as usize)
    }

    #[frb(sync)]
    pub fn get_memory_data_pointer_and_length(
        &self,
        memory: RustOpaque<Memory>,
    ) -> PointerAndLength {
        self.with_module(|store| {
            let data = memory.data(store);
            PointerAndLength {
                pointer: (data.as_ptr() as usize).try_into().unwrap(),
                length: data.len().try_into().unwrap(),
            }
        })
    }

    #[frb(sync)]
    pub fn read_memory(
        &self,
        memory: RustOpaque<Memory>,
        offset: usize,
        bytes: usize,
    ) -> Result<Vec<u8>> {
        self.with_module(|store| {
            let mut buffer = Vec::with_capacity(bytes);
            #[allow(clippy::uninit_vec)]
            unsafe {
                buffer.set_len(bytes)
            };
            memory
                .read(store, offset, &mut buffer)
                .map(|_| buffer)
                .map_err(to_anyhow)
        })
    }

    #[frb(sync)]
    pub fn get_memory_pages(&self, memory: RustOpaque<Memory>) -> u32 {
        self.with_module(|store| memory.size(store).try_into().unwrap())
    }

    #[frb(sync)]
    pub fn write_memory(
        &self,
        memory: RustOpaque<Memory>,
        offset: usize,
        buffer: Vec<u8>,
    ) -> Result<()> {
        self.with_module_mut(|store| memory.write(store, offset, &buffer).map_err(to_anyhow))
    }

    #[frb(sync)]
    pub fn grow_memory(&self, memory: RustOpaque<Memory>, pages: u32) -> Result<u32> {
        self.with_module_mut(|store| {
            memory
                .grow(store, pages.into())
                .map(|p| p.try_into().unwrap())
                .map_err(to_anyhow)
        })
    }

    // TABLE

    #[frb(sync)]
    pub fn get_table_size(&self, table: RustOpaque<Table>) -> u32 {
        self.with_module(|store| table.size(store).try_into().unwrap())
    }

    #[frb(sync)]
    pub fn get_table_type(&self, table: RustOpaque<Table>) -> TableTy {
        self.with_module(|store| (&table.ty(store)).into())
    }

    #[frb(sync)]
    pub fn grow_table(&self, table: RustOpaque<Table>, delta: u32, value: WasmVal) -> Result<u32> {
        self.with_module_mut(|mut store| {
            let mapped = value
                .to_val()
                .ref_()
                .ok_or_else(|| anyhow::anyhow!("table init value must be a reference value"))?;
            table
                .grow(&mut store, delta.into(), mapped)
                .map(|n| n.try_into().unwrap())
                .map_err(to_anyhow)
        })
    }

    #[frb(sync)]
    pub fn get_table(&self, table: RustOpaque<Table>, index: u32) -> Option<WasmVal> {
        self.with_module_mut(|store| {
            table
                .get(store, index.into())
                .map(|r| WasmVal::from_val(Val::from(r)))
        })
    }

    #[frb(sync)]
    pub fn set_table(&self, table: RustOpaque<Table>, index: u32, value: WasmVal) -> Result<()> {
        self.with_module_mut(|mut store| {
            let mapped = value
                .to_val()
                .ref_()
                .ok_or_else(|| anyhow::anyhow!("table value must be a reference value"))?;
            table
                .set(&mut store, index.into(), mapped)
                .map_err(to_anyhow)
        })
    }

    #[frb(sync)]
    pub fn fill_table(
        &self,
        table: RustOpaque<Table>,
        index: u32,
        value: WasmVal,
        len: u32,
    ) -> Result<()> {
        self.with_module_mut(|mut store| {
            let mapped = value
                .to_val()
                .ref_()
                .ok_or_else(|| anyhow::anyhow!("table fill value must be a reference value"))?;
            table
                .fill(&mut store, index.into(), mapped, len.into())
                .map(|_| ())
                .map_err(to_anyhow)
        })
    }

    // FUEL

    #[frb(sync)]
    pub fn add_fuel(&self, delta: i64) -> Result<()> {
        self.with_module_mut(|mut store| {
            let remaining = store.get_fuel()?;
            store.set_fuel(remaining.saturating_add(delta.cast_unsigned()))?;
            let state = store.data_mut();
            state.fuel_added = state.fuel_added.saturating_add(delta);
            Ok(())
        })
    }

    #[frb(sync)]
    pub fn fuel_consumed(&self) -> Option<i64> {
        self.with_module_mut(|store| {
            let remaining = store.get_fuel().ok()?;
            Some(
                store
                    .data()
                    .fuel_added
                    .saturating_sub(remaining.cast_signed()),
            )
        })
    }

    #[frb(sync)]
    pub fn consume_fuel(&self, delta: i64) -> Result<i64> {
        self.with_module_mut(|mut store| {
            let remaining = store.get_fuel()?;
            if delta.cast_unsigned() > remaining {
                anyhow::bail!("not enough fuel remaining in store");
            }
            let next = remaining - delta.cast_unsigned();
            store.set_fuel(next)?;
            let state = store.data_mut();
            state.fuel_added = state.fuel_added.saturating_add(delta);
            Ok(next.cast_signed())
        })
    }
}

pub fn parse_wat_format(wat: String) -> Result<Vec<u8>> {
    Ok(wat::parse_str(wat)?)
}

type WasmFunction =
    unsafe extern "C" fn(function_id: u32, args: *mut DartAbi) -> *mut wire_cst_list_wasm_val;

pub struct CompiledModule(pub RustOpaque<Arc<std::sync::Mutex<Module>>>);

impl CompiledModule {
    #[frb(sync)]
    pub fn create_shared_memory(&self, _memory_type: MemoryTy) -> Result<GrainWasmSharedMemory> {
        Err(anyhow::anyhow!(
            "shared memory is not supported by this runtime build"
        ))
    }

    #[frb(sync)]
    pub fn get_module_imports(&self) -> Vec<ModuleImportDesc> {
        self.0
            .lock()
            .unwrap()
            .imports()
            .map(|i| (&i).into())
            .collect()
    }

    #[frb(sync)]
    pub fn get_module_exports(&self) -> Vec<ModuleExportDesc> {
        self.0
            .lock()
            .unwrap()
            .exports()
            .map(|i| (&i).into())
            .collect()
    }
}

impl From<Module> for CompiledModule {
    fn from(module: Module) -> Self {
        CompiledModule(RustOpaque::new(Arc::new(std::sync::Mutex::new(module))))
    }
}

/// Delivers the Dart side's reply for one async host call (v1 stage 1.4b).
///
/// Touches only `CALL_REPLIES`, never REGISTRY or any instance lock, so it can
/// be called from the frb thread pool while a guest holds the instance lock.
#[frb(sync)]
pub fn submit_host_result(call_id: i64, results: Vec<WasmVal>) -> Result<()> {
    let id: u64 = call_id.try_into().unwrap_or(0);
    let tx = CALL_REPLIES
        .read()
        .unwrap_or_else(|e| e.into_inner())
        .get(&id)
        .cloned();
    match tx {
        Some(tx) => {
            // The waiting worker may have been torn down (dispose) — a send
            // error is not fatal to the host.
            let _ = tx.send(results);
        }
        None => {
            // Stale reply for a call that already finished/timed out: drop it.
        }
    }
    Ok(())
}

/// Guest linear-memory length published for an in-flight async call.
#[frb(sync)]
pub fn host_memory_size(call_id: i64) -> i64 {
    live_memory(call_id.try_into().unwrap_or(0))
        .map(|(_, s)| s as i64)
        .unwrap_or(-1)
}

pub fn compile_wasm(module_wasm: Vec<u8>, config: ModuleConfig) -> Result<CompiledModule> {
    let config: Config = config.into();
    let engine = Engine::new(&config)?;
    let module = Module::new(&engine, &module_wasm[..])?;
    Ok(module.into())
}

#[frb(sync)]
pub fn compile_wasm_sync(module_wasm: Vec<u8>, config: ModuleConfig) -> Result<CompiledModule> {
    compile_wasm(module_wasm, config)
}

#[frb(sync)]
pub fn wasm_features_for_config(config: ModuleConfig) -> crate::config::WasmFeatures {
    config.wasm_features()
}

#[frb(sync)]
pub fn grain_wasmtime_features() -> GrainWasmtimeFeatures {
    GrainWasmtimeFeatures::default()
}

#[derive(Debug, Clone)]
pub struct GrainWasmSharedMemory(pub RustOpaque<Arc<RwLock<SharedMemory>>>);

impl From<SharedMemory> for GrainWasmSharedMemory {
    fn from(memory: SharedMemory) -> Self {
        GrainWasmSharedMemory(RustOpaque::new(Arc::new(RwLock::new(memory))))
    }
}

impl GrainWasmSharedMemory {
    #[frb(sync)]
    pub fn ty(&self) -> MemoryTy {
        (&self.0.read().unwrap().ty()).into()
    }

    #[frb(sync)]
    pub fn size(&self) -> i64 {
        self.0.read().unwrap().size().cast_signed()
    }

    #[frb(sync)]
    pub fn data_size(&self) -> i64 {
        self.0.read().unwrap().data_size().try_into().unwrap()
    }

    #[frb(sync)]
    pub fn data_pointer(&self) -> i64 {
        (self.0.read().unwrap().data().as_ptr() as usize)
            .try_into()
            .unwrap()
    }

    #[frb(sync)]
    pub fn grow(&self, delta: i64) -> Result<i64> {
        Ok(self
            .0
            .read()
            .unwrap()
            .grow(delta.cast_unsigned())?
            .cast_signed())
    }
    // pub fn atomic_i8(&self) -> crate::atomics::Ati8 {
    //     crate::atomics::Ati8(self.0.read().unwrap().data().as_ptr() as usize)
    // }

    pub fn atomics(&self) -> Atomics {
        Atomics(self.0.read().unwrap().data().as_ptr() as usize)
    }

    #[frb(sync)]
    pub fn atomic_notify(&self, addr: i64, count: u32) -> Result<u32> {
        Ok(self
            .0
            .read()
            .unwrap()
            .atomic_notify(addr.cast_unsigned(), count)?)
    }

    /// Equivalent of the WebAssembly `memory.atomic.wait32` instruction for
    /// this shared memory.
    ///
    /// This method allows embedders to block the current thread until notified
    /// via the `memory.atomic.notify` instruction or the
    /// [`SharedMemory::atomic_notify`] method, enabling synchronization with
    /// the wasm guest as desired.
    ///
    /// The `expected` argument is the expected 32-bit value to be stored at
    /// the byte address `addr` specified. The `addr` specified is an index
    /// into this linear memory.
    ///
    /// The optional `timeout` argument is the point in time after which the
    /// calling thread is guaranteed to be woken up. Blocking will not occur
    /// past this point.
    ///
    /// This function returns one of three possible values:
    ///
    /// * `WaitResult::Ok` - this function, loaded the value at `addr`, found
    ///   it was equal to `expected`, and then blocked (all as one atomic
    ///   operation). The thread was then awoken with a `memory.atomic.notify`
    ///   instruction or the [`SharedMemory::atomic_notify`] method.
    /// * `WaitResult::Mismatch` - the value at `addr` was loaded but was not
    ///   equal to `expected` so the thread did not block and immediately
    ///   returned.
    /// * `WaitResult::TimedOut` - all the steps of `Ok` happened, except this
    ///   thread was woken up due to a timeout.
    ///
    /// This function will not return due to spurious wakeups.
    ///
    /// # Errors
    ///
    /// This function will return an error if `addr` is not within bounds or
    /// not aligned to a 4-byte boundary.
    #[frb(sync)]
    pub fn atomic_wait32(
        &self,
        addr: i64,
        expected: u32,
        // TODO: timeout: Option<Instant>,
    ) -> Result<SharedMemoryWaitResult> {
        Ok(self
            .0
            .read()
            .unwrap()
            .atomic_wait32(addr.cast_unsigned(), expected, None)?
            .into())
    }

    /// Equivalent of the WebAssembly `memory.atomic.wait64` instruction for
    /// this shared memory.
    ///
    /// For more information see [`SharedMemory::atomic_wait32`].
    ///
    /// # Errors
    ///
    /// Returns the same error as [`SharedMemory::atomic_wait32`] except that
    /// the specified address must be 8-byte aligned instead of 4-byte aligned.
    #[frb(sync)]
    pub fn atomic_wait64(
        &self,
        addr: i64,
        expected: i64,
        // TODO: timeout: Option<Instant>,
    ) -> Result<SharedMemoryWaitResult> {
        Ok(self
            .0
            .read()
            .unwrap()
            .atomic_wait64(addr.cast_unsigned(), expected.cast_unsigned(), None)?
            .into())
    }
}

impl Atomics {
    /// Adds the provided value to the existing value at the specified index of the array. Returns the old value at that index.
    pub fn add(&self, offset: i64, kind: AtomicKind, val: i64, order: AtomicOrdering) -> i64 {
        let offset: usize = offset.try_into().unwrap();
        unsafe {
            match kind {
                AtomicKind::I32 => Ati32(self.0)
                    .add(offset, val.try_into().unwrap(), order)
                    .into(),
                AtomicKind::U32 => Atu32(self.0)
                    .add(offset, val.try_into().unwrap(), order)
                    .into(),
                AtomicKind::I64 => Ati64(self.0).add(offset, val, order),
                AtomicKind::U64 => Atu64(self.0)
                    .add(offset, val.try_into().unwrap(), order)
                    .try_into()
                    .unwrap(),
                AtomicKind::I8 => Ati8(self.0)
                    .add(offset, val.try_into().unwrap(), order)
                    .into(),
                AtomicKind::U8 => Atu8(self.0)
                    .add(offset, val.try_into().unwrap(), order)
                    .into(),
                AtomicKind::I16 => Ati16(self.0)
                    .add(offset, val.try_into().unwrap(), order)
                    .into(),
                AtomicKind::U16 => Atu16(self.0)
                    .add(offset, val.try_into().unwrap(), order)
                    .into(),
            }
        }
    }

    /// Returns the value at the specified index of the array.
    pub fn load(&self, offset: i64, kind: AtomicKind, order: AtomicOrdering) -> i64 {
        let offset: usize = offset.try_into().unwrap();
        unsafe {
            match kind {
                AtomicKind::I32 => Ati32(self.0).load(offset, order).into(),
                AtomicKind::U32 => Atu32(self.0).load(offset, order).into(),
                AtomicKind::I64 => Ati64(self.0).load(offset, order),
                AtomicKind::U64 => Atu64(self.0).load(offset, order).try_into().unwrap(),
                AtomicKind::I8 => Ati8(self.0).load(offset, order).into(),
                AtomicKind::U8 => Atu8(self.0).load(offset, order).into(),
                AtomicKind::I16 => Ati16(self.0).load(offset, order).into(),
                AtomicKind::U16 => Atu16(self.0).load(offset, order).into(),
            }
        }
    }

    /// Stores a value at the specified index of the array. Returns the value.
    pub fn store(&self, offset: i64, kind: AtomicKind, val: i64, order: AtomicOrdering) {
        let offset: usize = offset.try_into().unwrap();
        unsafe {
            match kind {
                AtomicKind::I32 => Ati32(self.0).store(offset, val.try_into().unwrap(), order),
                AtomicKind::U32 => Atu32(self.0).store(offset, val.try_into().unwrap(), order),
                AtomicKind::I64 => Ati64(self.0).store(offset, val, order),
                AtomicKind::U64 => Atu64(self.0).store(offset, val.try_into().unwrap(), order),
                AtomicKind::I8 => Ati8(self.0).store(offset, val.try_into().unwrap(), order),
                AtomicKind::U8 => Atu8(self.0).store(offset, val.try_into().unwrap(), order),
                AtomicKind::I16 => Ati16(self.0).store(offset, val.try_into().unwrap(), order),
                AtomicKind::U16 => Atu16(self.0).store(offset, val.try_into().unwrap(), order),
            }
        }
    }

    /// Stores a value at the specified index of the array. Returns the old value.
    pub fn swap(&self, offset: i64, kind: AtomicKind, val: i64, order: AtomicOrdering) -> i64 {
        let offset: usize = offset.try_into().unwrap();
        unsafe {
            match kind {
                AtomicKind::I32 => Ati32(self.0)
                    .swap(offset, val.try_into().unwrap(), order)
                    .into(),
                AtomicKind::U32 => Atu32(self.0)
                    .swap(offset, val.try_into().unwrap(), order)
                    .into(),
                AtomicKind::I64 => Ati64(self.0).swap(offset, val, order),
                AtomicKind::U64 => Atu64(self.0)
                    .swap(offset, val.try_into().unwrap(), order)
                    .try_into()
                    .unwrap(),
                AtomicKind::I8 => Ati8(self.0)
                    .swap(offset, val.try_into().unwrap(), order)
                    .into(),
                AtomicKind::U8 => Atu8(self.0)
                    .swap(offset, val.try_into().unwrap(), order)
                    .into(),
                AtomicKind::I16 => Ati16(self.0)
                    .swap(offset, val.try_into().unwrap(), order)
                    .into(),
                AtomicKind::U16 => Atu16(self.0)
                    .swap(offset, val.try_into().unwrap(), order)
                    .into(),
            }
        }
    }

    /// Stores a value at the specified index of the array, if it equals a value. Returns the old value.
    pub fn compare_exchange(
        &self,
        offset: i64,
        kind: AtomicKind,
        current: i64,
        new_value: i64,
        success: AtomicOrdering,
        failure: AtomicOrdering,
    ) -> CompareExchangeResult {
        let offset: usize = offset.try_into().unwrap();
        unsafe {
            match kind {
                AtomicKind::I32 => Ati32(self.0)
                    .compare_exchange(
                        offset,
                        current.try_into().unwrap(),
                        new_value.try_into().unwrap(),
                        success,
                        failure,
                    )
                    .into(),
                AtomicKind::U32 => Atu32(self.0)
                    .compare_exchange(
                        offset,
                        current.try_into().unwrap(),
                        new_value.try_into().unwrap(),
                        success,
                        failure,
                    )
                    .into(),
                AtomicKind::I64 => Ati64(self.0)
                    .compare_exchange(offset, current, new_value, success, failure)
                    .into(),
                AtomicKind::U64 => Atu64(self.0)
                    .compare_exchange(
                        offset,
                        current.try_into().unwrap(),
                        new_value.try_into().unwrap(),
                        success,
                        failure,
                    )
                    .into(),
                AtomicKind::I8 => Ati8(self.0)
                    .compare_exchange(
                        offset,
                        current.try_into().unwrap(),
                        new_value.try_into().unwrap(),
                        success,
                        failure,
                    )
                    .into(),
                AtomicKind::U8 => Atu8(self.0)
                    .compare_exchange(
                        offset,
                        current.try_into().unwrap(),
                        new_value.try_into().unwrap(),
                        success,
                        failure,
                    )
                    .into(),
                AtomicKind::I16 => Ati16(self.0)
                    .compare_exchange(
                        offset,
                        current.try_into().unwrap(),
                        new_value.try_into().unwrap(),
                        success,
                        failure,
                    )
                    .into(),
                AtomicKind::U16 => Atu16(self.0)
                    .compare_exchange(
                        offset,
                        current.try_into().unwrap(),
                        new_value.try_into().unwrap(),
                        success,
                        failure,
                    )
                    .into(),
            }
        }
    }

    /// Subtracts a value at the specified index of the array. Returns the old value at that index.
    pub fn sub(&self, offset: i64, kind: AtomicKind, val: i64, order: AtomicOrdering) -> i64 {
        let offset: usize = offset.try_into().unwrap();
        unsafe {
            match kind {
                AtomicKind::I32 => Ati32(self.0)
                    .sub(offset, val.try_into().unwrap(), order)
                    .into(),
                AtomicKind::U32 => Atu32(self.0)
                    .sub(offset, val.try_into().unwrap(), order)
                    .into(),
                AtomicKind::I64 => Ati64(self.0).sub(offset, val, order),
                AtomicKind::U64 => Atu64(self.0)
                    .sub(offset, val.try_into().unwrap(), order)
                    .try_into()
                    .unwrap(),
                AtomicKind::I8 => Ati8(self.0)
                    .sub(offset, val.try_into().unwrap(), order)
                    .into(),
                AtomicKind::U8 => Atu8(self.0)
                    .sub(offset, val.try_into().unwrap(), order)
                    .into(),
                AtomicKind::I16 => Ati16(self.0)
                    .sub(offset, val.try_into().unwrap(), order)
                    .into(),
                AtomicKind::U16 => Atu16(self.0)
                    .sub(offset, val.try_into().unwrap(), order)
                    .into(),
            }
        }
    }

    /// Computes a bitwise AND on the value at the specified index of the array with the provided value. Returns the old value at that index.
    pub fn and(&self, offset: i64, kind: AtomicKind, val: i64, order: AtomicOrdering) -> i64 {
        let offset: usize = offset.try_into().unwrap();
        unsafe {
            match kind {
                AtomicKind::I32 => Ati32(self.0)
                    .and(offset, val.try_into().unwrap(), order)
                    .into(),
                AtomicKind::U32 => Atu32(self.0)
                    .and(offset, val.try_into().unwrap(), order)
                    .into(),
                AtomicKind::I64 => Ati64(self.0).and(offset, val, order),
                AtomicKind::U64 => Atu64(self.0)
                    .and(offset, val.try_into().unwrap(), order)
                    .try_into()
                    .unwrap(),
                AtomicKind::I8 => Ati8(self.0)
                    .and(offset, val.try_into().unwrap(), order)
                    .into(),
                AtomicKind::U8 => Atu8(self.0)
                    .and(offset, val.try_into().unwrap(), order)
                    .into(),
                AtomicKind::I16 => Ati16(self.0)
                    .and(offset, val.try_into().unwrap(), order)
                    .into(),
                AtomicKind::U16 => Atu16(self.0)
                    .and(offset, val.try_into().unwrap(), order)
                    .into(),
            }
        }
    }

    /// Computes a bitwise OR on the value at the specified index of the array with the provided value. Returns the old value at that index.
    pub fn or(&self, offset: i64, kind: AtomicKind, val: i64, order: AtomicOrdering) -> i64 {
        let offset: usize = offset.try_into().unwrap();
        unsafe {
            match kind {
                AtomicKind::I32 => Ati32(self.0)
                    .or(offset, val.try_into().unwrap(), order)
                    .into(),
                AtomicKind::U32 => Atu32(self.0)
                    .or(offset, val.try_into().unwrap(), order)
                    .into(),
                AtomicKind::I64 => Ati64(self.0).or(offset, val, order),
                AtomicKind::U64 => Atu64(self.0)
                    .or(offset, val.try_into().unwrap(), order)
                    .try_into()
                    .unwrap(),
                AtomicKind::I8 => Ati8(self.0)
                    .or(offset, val.try_into().unwrap(), order)
                    .into(),
                AtomicKind::U8 => Atu8(self.0)
                    .or(offset, val.try_into().unwrap(), order)
                    .into(),
                AtomicKind::I16 => Ati16(self.0)
                    .or(offset, val.try_into().unwrap(), order)
                    .into(),
                AtomicKind::U16 => Atu16(self.0)
                    .or(offset, val.try_into().unwrap(), order)
                    .into(),
            }
        }
    }

    /// Computes a bitwise XOR on the value at the specified index of the array with the provided value. Returns the old value at that index.
    pub fn xor(&self, offset: i64, kind: AtomicKind, val: i64, order: AtomicOrdering) -> i64 {
        let offset: usize = offset.try_into().unwrap();
        unsafe {
            match kind {
                AtomicKind::I32 => Ati32(self.0)
                    .xor(offset, val.try_into().unwrap(), order)
                    .into(),
                AtomicKind::U32 => Atu32(self.0)
                    .xor(offset, val.try_into().unwrap(), order)
                    .into(),
                AtomicKind::I64 => Ati64(self.0).xor(offset, val, order),
                AtomicKind::U64 => Atu64(self.0)
                    .xor(offset, val.try_into().unwrap(), order)
                    .try_into()
                    .unwrap(),
                AtomicKind::I8 => Ati8(self.0)
                    .xor(offset, val.try_into().unwrap(), order)
                    .into(),
                AtomicKind::U8 => Atu8(self.0)
                    .xor(offset, val.try_into().unwrap(), order)
                    .into(),
                AtomicKind::I16 => Ati16(self.0)
                    .xor(offset, val.try_into().unwrap(), order)
                    .into(),
                AtomicKind::U16 => Atu16(self.0)
                    .xor(offset, val.try_into().unwrap(), order)
                    .into(),
            }
        }
    }
}

impl<T: Num> From<std::result::Result<T, T>> for CompareExchangeResult {
    fn from(result: std::result::Result<T, T>) -> Self {
        Self {
            success: result.is_ok(),
            value: if let std::result::Result::Ok(result) = result {
                result.to_i64()
            } else {
                result.unwrap_err().to_i64()
            },
        }
    }
}

trait Num: std::fmt::Debug {
    fn to_i64(self) -> i64;
}

impl Num for i32 {
    fn to_i64(self) -> i64 {
        self as i64
    }
}

impl Num for u32 {
    fn to_i64(self) -> i64 {
        self as i64
    }
}

impl Num for i8 {
    fn to_i64(self) -> i64 {
        self as i64
    }
}

impl Num for u8 {
    fn to_i64(self) -> i64 {
        self as i64
    }
}

impl Num for i16 {
    fn to_i64(self) -> i64 {
        self as i64
    }
}

impl Num for u16 {
    fn to_i64(self) -> i64 {
        self as i64
    }
}

impl Num for i64 {
    fn to_i64(self) -> i64 {
        self
    }
}

impl Num for u64 {
    fn to_i64(self) -> i64 {
        self as i64
    }
}
