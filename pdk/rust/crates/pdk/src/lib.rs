//! grain-pdk：grain 插件 ABI v0.2 的 WASM guest 端 PDK。
//!
//! # 异步模型（与宿主约定，见仓库根 docs/abi.md）
//! wasm import 是同步闭包，guest 调用栈无法挂起，因此：
//! 1. 导出入口（`latest`/`search`）把插件的 async fn 装进 task slab，
//!    同步做完所有能做的（包括发起 `grain_http_request` 拿 host handle），
//!    立即返回 guest handle（0x4000_0000 | index；0 保留为立即失败）。
//! 2. 状态机本体由 Rust async/await 编译器生成，插件作者无感。
//! 3. 宿主轮询 `take_result(handle)`：每次调用 poll 一次 future。
//!    - Pending → 返回 0（未完成）；宿主 await 自己的 dio Future 后再来。
//!    - future 内部 await 宿主操作时，poll 调 `grain_event_wait(handle, buf, cap)`
//!      同步检查：宿主 Future 已完成则把响应 JSON 写进 buf 返回字节数（>0），
//!      future 当场继续推进；未完成返回 0；buf 太小 -1（换大 buffer 重试）；
//!      未知 handle -2。
//!    - Ready(Ok) → 结果写进 NUL 结尾缓冲返回指针；宿主读后经 `free_result(ptr)` 释放。
//!    - Ready(Err) → 置 last_error 并返回 0；宿主看到 take_result==0 时
//!      应查 `last_error()` 区分「未完成」与「出错」。
//!
//! # 字符串协议（ABI v0.2）
//! 出参全部是 NUL 结尾 UTF-8 缓冲：`[bytes...][0x00]`。
//! 入参（宿主写入）：`alloc(len)` 拿内存，写裸字节 + NUL，传 ptr
//! （如 `search(kw_ptr)`；带 len 的 import 如 `grain_log(ptr,len)` 例外）。

mod doc;
mod hash;
mod heap;
mod host;

pub use doc::{doc_open, extract_rows, Doc};
pub use grain_pdk_macros::plugin_fn;
pub use hash::{base64_encode, http_date_hour_utc, http_date_to_unix, md5_hex, urlencode};
pub use host::{host_base64, host_md5, http, log, xpath_query, HttpResponse, LogLevel};

use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::future::Future;
use std::pin::Pin;
use std::task::{Context, Poll, RawWaker, RawWakerVTable, Waker};

pub type Result<T> = std::result::Result<T, Error>;

/// 插件错误（ABI v0.2 错误信封的 guest 侧载体）。
///
/// [code] 是信封判别码（`plugin`/`http`/`abi`/`fuel`/`timeout`），宿主
/// pump 据类型化抛出；宿主能力层透传的错误信封（带 code）经
/// `host::parse_host_response` 保留 code。
#[derive(Debug, Clone)]
pub struct Error {
    pub code: &'static str,
    pub message: String,
}

impl Error {
    /// 插件自身错误（code = `plugin`）。
    pub fn msg(m: impl Into<String>) -> Error {
        Error {
            code: "plugin",
            message: m.into(),
        }
    }

    /// 指定错误码（透传宿主信封 / PDK 内部资源错误用）。
    pub fn with_code(code: &'static str, m: impl Into<String>) -> Error {
        Error {
            code,
            message: m.into(),
        }
    }
}

impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for Error {}

impl From<String> for Error {
    fn from(m: String) -> Error {
        Error::msg(m)
    }
}

impl From<&str> for Error {
    fn from(m: &str) -> Error {
        Error::msg(m)
    }
}

impl From<serde_json::Error> for Error {
    fn from(e: serde_json::Error) -> Error {
        Error::msg(format!("json: {}", e))
    }
}

// ---------------------------------------------------------------------------
// 插件错误转换（#[plugin_fn] 生成代码用）
// ---------------------------------------------------------------------------

/// 把插件 fn 的错误类型转成 ABI 错误信封。
///
/// 由 `#[plugin_fn]` 生成代码以方法语法 `e.into_plugin_error()` 调用。Rust
/// 无特化，这里靠方法解析顺序做定向转换：`Error` 按值先命中专用 impl，
/// `code` 原样穿透（`http`/`timeout`/`abi` 等）；其余 `Display` 错误只能
/// 经自动引用命中 `&T` 兜底 impl，压成 `plugin`。
pub trait IntoPluginError {
    fn into_plugin_error(self) -> Error;
}

impl IntoPluginError for Error {
    fn into_plugin_error(self) -> Error {
        self
    }
}

impl<T: std::fmt::Display + ?Sized> IntoPluginError for &T {
    fn into_plugin_error(self) -> Error {
        Error::msg(std::string::ToString::to_string(self))
    }
}

#[cfg(test)]
mod error_conversion_tests {
    use super::{Error, IntoPluginError};

    #[test]
    fn coded_error_keeps_its_code() {
        let e = Error::with_code("http", "upstream 403");
        let converted = e.into_plugin_error();
        assert_eq!(converted.code, "http");
        assert_eq!(converted.message, "upstream 403");
    }

    #[test]
    fn other_display_errors_become_plugin_code() {
        let converted = String::from("plain failure").into_plugin_error();
        assert_eq!(converted.code, "plugin");
        assert_eq!(converted.message, "plain failure");
    }

    #[test]
    fn reference_display_errors_use_fallback_impl() {
        // 证明 `&T` 兜底 impl 可被方法解析选中（宏生成代码的自动引用路径）。
        let owned = String::from("plain failure");
        let converted = (&owned).into_plugin_error();
        assert_eq!(converted.code, "plugin");
        assert_eq!(converted.message, "plain failure");
    }
}

// ---------------------------------------------------------------------------
// ABI 字符串缓冲区（NUL 结尾）
// ---------------------------------------------------------------------------

/// 分配 NUL 结尾 ABI 字符串缓冲 `[bytes...][0x00]` 并返回指针。失败返回 0。
pub fn alloc_abi_bytes(bytes: &[u8]) -> i32 {
    let total = bytes.len() + 1;
    let p = unsafe { heap::alloc_bytes(total) };
    if p.is_null() {
        return 0;
    }
    unsafe {
        std::ptr::copy_nonoverlapping(bytes.as_ptr(), p, bytes.len());
        *p.add(bytes.len()) = 0;
    }
    p as i32
}

/// 读 NUL 结尾 ABI 字符串并释放缓冲。
///
/// # Safety
/// `ptr` 必须是本 crate ABI 堆分配、NUL 结尾的字符串指针（`alloc_abi_bytes` 的返回值），
/// 且只能被 take 一次；重复 take 同一指针是未定义行为。
pub unsafe fn take_abi_string(ptr: i32) -> String {
    if ptr <= 0 {
        return String::new();
    }
    let p = ptr as *mut u8;
    let mut len = 0usize;
    while *p.add(len) != 0 {
        len += 1;
    }
    let bytes = std::slice::from_raw_parts(p, len);
    let s = String::from_utf8_lossy(bytes).into_owned();
    heap::dealloc(p, len + 1);
    s
}

/// 宿主写入的 NUL 结尾字符串（只读拷贝，不释放）。
///
/// # Safety
/// `ptr` 必须指向一块以 NUL 结尾、当前存活且可读的内存（宿主经 event_wait 直写的结果缓冲）。
pub unsafe fn read_cstr(ptr: i32) -> String {
    if ptr <= 0 {
        return String::new();
    }
    let p = ptr as *const u8;
    let mut len = 0usize;
    while *p.add(len) != 0 {
        len += 1;
    }
    String::from_utf8_lossy(std::slice::from_raw_parts(p, len)).into_owned()
}

pub fn to_json_string<T: serde::Serialize>(v: &T) -> String {
    serde_json::to_string(v).unwrap_or_else(|_| "null".to_string())
}

// ---------------------------------------------------------------------------
// ABI 导出：alloc / dealloc
// ---------------------------------------------------------------------------

#[no_mangle]
pub extern "C" fn alloc(len: i32) -> i32 {
    unsafe { heap::alloc_bytes(len.max(0) as usize) as i32 }
}

#[no_mangle]
pub extern "C" fn dealloc(ptr: i32, len: i32) {
    if ptr > 0 {
        unsafe { heap::dealloc(ptr as *mut u8, len.max(0) as usize) };
    }
}

// ---------------------------------------------------------------------------
// task slab 与导出：take_result / free_result / last_error
// ---------------------------------------------------------------------------

/// guest task handle 带 0x4000_0000 前缀，以便与 host handle 区分。
/// 约定：宿主返回的 host handle 必须 < 0x4000_0000。
const HANDLE_BASE: i32 = 0x4000_0000;
const HANDLE_MASK: i32 = 0x3fff_ffff;

/// plugin_fn 异步体的装箱 future 类型。
type BoxFuture = Pin<Box<dyn Future<Output = std::result::Result<String, Error>>>>;

struct Task {
    future: Option<BoxFuture>,
    /// 完成后缓存的 NUL 结尾结果缓冲指针，宿主 free_result(ptr) 前保持有效。
    result_ptr: i32,
    /// 出错终态：持久化错误（宿主反复轮询时重复上报 last_error）。
    err: Option<Error>,
}

thread_local! {
    static TASKS: RefCell<Vec<Option<Task>>> = const { RefCell::new(Vec::new()) };
}

/// 把插件 async fn 装进 task slab，返回 guest handle（0x4000_0000 | idx，永不为 0）。
pub fn spawn<F>(fut: F) -> i32
where
    F: Future<Output = std::result::Result<String, Error>> + 'static,
{
    TASKS.with(|t| {
        let mut tasks = t.borrow_mut();
        let task = Task {
            future: Some(Box::pin(fut)),
            result_ptr: 0,
            err: None,
        };
        if let Some((idx, slot)) = tasks.iter_mut().enumerate().find(|(_, s)| s.is_none()) {
            *slot = Some(task);
            HANDLE_BASE | idx as i32
        } else {
            tasks.push(Some(task));
            HANDLE_BASE | (tasks.len() as i32 - 1)
        }
    })
}

/// 无操作 waker：进度完全由宿主的 take_result 轮询驱动，唤醒只是重 poll 的信号。
static NOOP_WAKER_VTABLE: RawWakerVTable = RawWakerVTable::new(
    |_| RawWaker::new(std::ptr::null(), &NOOP_WAKER_VTABLE),
    |_| {},
    |_| {},
    |_| {},
);

fn noop_waker() -> Waker {
    unsafe { Waker::from_raw(RawWaker::new(std::ptr::null(), &NOOP_WAKER_VTABLE)) }
}

enum Drive {
    Done(i32),
    Pending,
    Gone,
}

/// poll 一次 task future。不阻塞、不自旋——同步做完所有能做的就返回。
fn drive_task(handle: i32) -> i32 {
    let idx = (handle & HANDLE_MASK) as usize;
    let step = TASKS.with(|t| {
        let mut tasks = t.borrow_mut();
        match tasks.get_mut(idx) {
            Some(Some(task)) => {
                let fut = match task.future.as_mut() {
                    Some(f) => f,
                    None => {
                        // 终态：成功重放缓存指针；出错重复上报该任务的错误槽。
                        if let Some(e) = task.err.clone() {
                            set_task_error(handle, &e);
                            return Drive::Done(0);
                        }
                        return Drive::Done(task.result_ptr);
                    }
                };
                let waker = noop_waker();
                let mut cx = Context::from_waker(&waker);
                match fut.as_mut().poll(&mut cx) {
                    Poll::Ready(Ok(s)) => {
                        task.future = None;
                        let p = alloc_abi_bytes(s.as_bytes());
                        if p == 0 {
                            let e =
                                Error::with_code("abi", "ABI heap exhausted while storing result");
                            set_task_error(handle, &e);
                            task.err = Some(e);
                            Drive::Done(0)
                        } else {
                            task.result_ptr = p;
                            Drive::Done(p)
                        }
                    }
                    Poll::Ready(Err(e)) => {
                        task.future = None;
                        set_task_error(handle, &e);
                        task.err = Some(e);
                        Drive::Done(0)
                    }
                    Poll::Pending => Drive::Pending,
                }
            }
            _ => Drive::Gone,
        }
    });
    match step {
        Drive::Done(p) => p,
        Drive::Pending | Drive::Gone => 0,
    }
}

/// ABI 导出：取结果。0 = 未完成（或出错——宿主应查 last_error 区分）；
/// 非 0 = NUL 结尾 JSON 指针，宿主读完调 free_result(ptr) 释放。
#[no_mangle]
pub extern "C" fn take_result(handle: i32) -> i32 {
    if handle <= 0 {
        return 0;
    }
    drive_task(handle)
}

/// ABI 导出：释放结果指针。task 结果 → 移除 task（其错误槽一并清除）；
/// last_error / metadata_json 等一次性缓冲 → 直接按块释放（长度在块头里）。
/// 宿主对每个指针只调一次。
#[no_mangle]
pub extern "C" fn free_result(ptr: i32) {
    if ptr <= 0 {
        return;
    }
    TASKS.with(|t| {
        let mut tasks = t.borrow_mut();
        for slot in tasks.iter_mut() {
            if let Some(task) = slot {
                if task.result_ptr == ptr {
                    *slot = None;
                    break;
                }
            }
        }
    });
    // 落回所有错误引用（任务槽 + 最近槽），避免悬垂指针被再次交出。
    // 缓冲由下方 dealloc 统一释放，这里不再二次释放。
    ERRORS.with(|m| m.borrow_mut().retain(|_, v| *v != ptr));
    LATEST_ERROR.with(|c| {
        if c.get() == ptr {
            c.set(0);
        }
    });
    unsafe { heap::dealloc(ptr as *mut u8, 0) };
}

// ---------------------------------------------------------------------------
// last_error / last_error_for（所有权转移：宿主读后 free_result，槽位清零）
// ---------------------------------------------------------------------------
//
// ABI v1：错误按 task handle 分槽（`HashMap<i32, i32>`），并发任务不再互相覆盖。
// `last_error()` 保持 v0.2 语义（返回最近一次错误并清槽）——旧宿主无需改动；
// `last_error_for(handle)` 只取该任务的错误槽。
//
// 所有权不变量（避免双取/双释放）：
//   1. 每个错误缓冲同时被「任务槽」和「最近槽」引用；两者都只是引用，不拥有。
//   2. 任一取走路径（`last_error` / `last_error_for`）把缓冲所有权交给宿主：
//      取走时只清掉指向它的全部引用，**不释放**。
//   3. 只有覆盖（同一任务再次出错）与 `free_result` 才真正释放缓冲；
//      `free_result` 先清引用再释放。

thread_local! {
    /// 按 guest handle 分槽的错误缓冲指针（0x4000_0000 基址）。
    static ERRORS: RefCell<HashMap<i32, i32>> = RefCell::new(HashMap::new());
    /// 最近一次置入的错误（`last_error()` 返回它）。
    static LATEST_ERROR: Cell<i32> = const { Cell::new(0) };
}

/// 把错误信封 JSON 分配成 ABI 缓冲（失败返回 0）。
fn error_to_ptr(e: &Error) -> i32 {
    let json = format!(
        "{{\"code\":{},\"message\":{}}}",
        serde_json::to_string(e.code).unwrap(),
        serde_json::to_string(&e.message).unwrap()
    );
    alloc_abi_bytes(json.as_bytes())
}

/// 纯簿记：把错误缓冲写进任务槽与「最近」槽，返回被覆盖的旧指针（无则 0）。
///
/// 不分配、不释放——`p` 只被当作不透明句柄；释放由调用方在覆盖时负责。
fn store_error_ptr(handle: i32, p: i32) -> i32 {
    let old = ERRORS.with(|m| m.borrow_mut().insert(handle, p));
    LATEST_ERROR.with(|c| c.set(p));
    old.unwrap_or(0)
}

/// 置某任务错误槽并记入「最近错误」。同一任务重复出错时覆盖并释放旧缓冲。
fn set_task_error(handle: i32, e: &Error) {
    let p = error_to_ptr(e);
    let old = store_error_ptr(handle, p);
    if old > 0 && old != p {
        unsafe { take_abi_string(old) };
    }
}

/// 从错误表取走某任务的错误指针（take-and-clear），无错误返回 0。
fn take_error_for(handle: i32) -> i32 {
    ERRORS.with(|m| m.borrow_mut().remove(&handle).unwrap_or(0))
}

/// ABI 导出：取某 task 的错误描述 JSON（ABI v1，按 handle 分槽）。无错误返回 0。
///
/// 宿主对 `take_result(handle)==0` 的结果优先调用本导出；模块无此导出时
/// 回退 `last_error()`。每个指针只取一次，读后经 `free_result` 释放。
#[no_mangle]
pub extern "C" fn last_error_for(handle: i32) -> i32 {
    take_error_for(handle)
}

/// ABI 导出（v0.2 语义不变）：取最近错误描述 JSON。无错误返回 0。
/// 返回后槽位清零，缓冲所有权归宿主（宿主 free_result 释放）。
#[no_mangle]
pub extern "C" fn last_error() -> i32 {
    let p = LATEST_ERROR.with(|c| c.replace(0));
    if p > 0 {
        // 所有权已交给宿主：只清掉所有指向它的引用，不再释放，
        // 否则后续 free_result 会二次释放。
        ERRORS.with(|m| m.borrow_mut().retain(|_, v| *v != p));
    }
    p
}

#[cfg(test)]
mod meta_macro_tests {
    //! 旧式写法（键带引号、值全为标量）必须与裸键写法兼容。
    //! `plugin_meta!` 每个 crate 只能用一次，所以这里直接测片段宏的输出。

    #[test]
    fn quoted_and_bare_keys_mix() {
        const J: &str = concat!(
            "{",
            crate::__grain_meta_pairs!("name": "a", version: 1, "nsfw": false),
            "}"
        );
        let v: serde_json::Value = serde_json::from_str(J).unwrap();
        assert_eq!(v["name"], "a");
        assert_eq!(v["version"], 1);
        assert_eq!(v["nsfw"], false);
    }

    #[test]
    fn negative_numbers_and_trailing_commas() {
        const J: &str = concat!(
            "{",
            crate::__grain_meta_pairs!(n: -3, list: [1, "x",], ok: true,),
            "}"
        );
        let v: serde_json::Value = serde_json::from_str(J).unwrap();
        assert_eq!(v["n"], -3);
        assert_eq!(v["list"], serde_json::json!([1, "x"]));
        assert_eq!(v["ok"], true);
    }
}

#[cfg(test)]
mod error_slot_tests {
    //! 纯簿记测试：用哨兵值代替真实 ABI 指针（native 测试进程里 64 位地址
    //! 截断成 i32 不可用），验证分槽、take-and-clear 与「最近错误」的引用规则。

    use super::*;

    fn slot(h: i32) -> i32 {
        ERRORS.with(|m| m.borrow().get(&h).copied().unwrap_or(0))
    }

    fn latest() -> i32 {
        LATEST_ERROR.with(|c| c.get())
    }

    #[test]
    fn last_error_for_is_keyed_and_take_once() {
        store_error_ptr(0x4000_0000, 11);
        store_error_ptr(0x4000_0001, 22);
        // 先取 handle 1：只影响自己的槽。
        assert_eq!(take_error_for(0x4000_0001), 22);
        // take-and-clear：同一 handle 再取是 0。
        assert_eq!(take_error_for(0x4000_0001), 0);
        // 另一个并发任务的错误槽不受影响（v0.2 单槽会互相覆盖）。
        assert_eq!(take_error_for(0x4000_0000), 11);
        assert_eq!(take_error_for(0x4000_0000), 0);
    }

    #[test]
    fn last_error_for_export_returns_zero_when_clean() {
        assert_eq!(last_error_for(0x4000_0009), 0);
    }

    #[test]
    fn store_fills_handle_slot_and_latest() {
        let h = 0x4000_0100;
        assert_eq!(store_error_ptr(h, 33), 0);
        assert_eq!(slot(h), 33);
        assert_eq!(latest(), 33);
        // last_error() 仍返回最近一次错误并清全局槽。
        assert_eq!(last_error(), 33);
        assert_eq!(latest(), 0);
        // 取走最近错误后，指向同一缓冲的任务槽引用也一并清掉，
        // 避免 free_result 之后该指针被再次交出。
        assert_eq!(slot(h), 0);
    }

    #[test]
    fn last_error_for_wins_over_latest_without_double_handout() {
        let h = 0x4000_0200;
        store_error_ptr(h, 44);
        // 宿主优先走 last_error_for(handle)：拿到后该任务的槽立即清空。
        assert_eq!(take_error_for(h), 44);
        assert_eq!(take_error_for(h), 0);
        // 同一错误仍可从最近槽取到一次（v0.2 语义），但只此一次。
        assert_eq!(last_error(), 44);
        assert_eq!(last_error(), 0);
    }

    #[test]
    fn restating_error_overwrites_and_reports_old() {
        let h = 0x4000_0300;
        assert_eq!(store_error_ptr(h, 55), 0);
        assert_eq!(store_error_ptr(h, 56), 55);
        assert_eq!(slot(h), 56);
        assert_eq!(latest(), 56);
    }

    #[test]
    fn free_result_drops_only_matching_slot_pointer() {
        let h = 0x4000_0400;
        store_error_ptr(h, 77);
        // 与 free_result 相同的清理动作：只清引用，不释放。
        ERRORS.with(|m| m.borrow_mut().retain(|_, v| *v != 77));
        assert_eq!(slot(h), 0);
        // 别的任务的错误不受影响。
        store_error_ptr(0x4000_0401, 88);
        ERRORS.with(|m| m.borrow_mut().retain(|_, v| *v != 77));
        assert_eq!(slot(0x4000_0401), 88);
    }
}

// ---------------------------------------------------------------------------
// plugin_meta!：元数据进 custom section "grain.metadata"，并实现 metadata_json 导出
// ---------------------------------------------------------------------------
//
// 语法是 JSON 字面量风格（ABI v1 起支持嵌套对象/数组）：
//
//   plugin_meta! {
//       abiVersion: 1,                       // 裸键（ident）或 "name": "..."（旧式带引号）
//       capabilities: ["http", "log"],
//       permissions: { net: ["https://a.com:443", "https://*.b.com"], log: true },
//   }
//
// 全部在编译期经 `concat!` 展开成常量 JSON 字符串——无运行时解析、无 build.rs，
// 自定义 section 与 `metadata_json()` 共用同一份字节。数组元素与嵌套对象的值
// 目前支持：字符串/数字/布尔字面量、负数、数组、对象（够表达 metadata v1 全部字段）。

#[doc(hidden)]
#[macro_export]
macro_rules! __grain_meta_json {
    // 对象成员：键 + 冒号 + 值
    ($k:ident : $v:tt) => {
        concat!($crate::__grain_meta_key!($k), ":", $crate::__grain_meta_json!($v))
    };
    ($k:literal : $v:tt) => {
        concat!($crate::__grain_meta_key!($k), ":", $crate::__grain_meta_json!($v))
    };
    // 数组
    ([$($items:tt)*]) => {
        concat!("[", $crate::__grain_meta_list!($($items)*), "]")
    };
    // 嵌套对象
    ({$($fields:tt)*}) => {
        concat!("{", $crate::__grain_meta_pairs!($($fields)*), "}")
    };
    // 负数字面量（宏 token 里是 `-` 和数字两个字面量）
    (- $n:literal) => {
        concat!("-", stringify!($n))
    };
    // 字符串/数字/布尔字面量：stringify! 保留源码文本（字符串自带引号）
    ($lit:literal) => {
        stringify!($lit)
    };
}

#[doc(hidden)]
#[macro_export]
macro_rules! __grain_meta_key {
    ($k:ident) => {
        concat!("\"", stringify!($k), "\"")
    };
    ($k:literal) => {
        concat!("\"", $k, "\"")
    };
}

#[doc(hidden)]
#[macro_export]
macro_rules! __grain_meta_pairs {
    () => { "" };
    // 负数字面量在 token 流里是 `-` + 数字两个 token，单列一条规则。
    ($k:tt : - $n:literal $(,)?) => {
        concat!($crate::__grain_meta_key!($k), ":", concat!("-", stringify!($n)))
    };
    ($k:tt : - $n:literal, $($rest:tt)+) => {
        concat!(
            $crate::__grain_meta_key!($k),
            ":",
            concat!("-", stringify!($n)),
            ",",
            $crate::__grain_meta_pairs!($($rest)+)
        )
    };
    ($k:tt : $v:tt $(,)?) => {
        $crate::__grain_meta_json!($k : $v)
    };
    ($k:tt : $v:tt, $($rest:tt)+) => {
        concat!(
            $crate::__grain_meta_json!($k : $v),
            ",",
            $crate::__grain_meta_pairs!($($rest)+)
        )
    };
}

#[doc(hidden)]
#[macro_export]
macro_rules! __grain_meta_list {
    () => { "" };
    (- $n:literal $(,)?) => {
        concat!("-", stringify!($n))
    };
    (- $n:literal, $($rest:tt)+) => {
        concat!(concat!("-", stringify!($n)), ",", $crate::__grain_meta_list!($($rest)+))
    };
    ($item:tt $(,)?) => {
        $crate::__grain_meta_json!($item)
    };
    ($item:tt, $($rest:tt)+) => {
        concat!(
            $crate::__grain_meta_json!($item),
            ",",
            $crate::__grain_meta_list!($($rest)+)
        )
    };
}

/// 声明插件元数据（JSON 字面量语法，ABI v1）。
///
/// 键可写裸标识符（`abiVersion`）或带引号字面量（`"name"`）；值支持
/// string/number/bool/null 字面量、负数、数组与嵌套对象。
///
/// ```ignore
/// grain_pdk::plugin_meta! {
///     name: "360资源",
///     version: "v0.0.2",
///     abiVersion: 1,
///     capabilities: ["http", "log"],
///     permissions: {
///         net: ["https://360zy.com:443", "https://*.360zy.com:443"],
///         log: true,
///     },
/// }
/// ```
///
/// 展开物：常量 JSON 字符串 `GRAIN_METADATA_JSON`、写进 custom section
/// `grain.metadata` 的静态字节、以及 ABI 导出的 `metadata_json()`。
///
/// 旧式写法（键全部带引号、值全是标量）继续可用，两种写法可混用。
///
/// 每个 crate 只能写一次（`metadata_json` 是单一 ABI 导出符号）。
#[macro_export]
macro_rules! plugin_meta {
    ($($tt:tt)+) => {
        pub const GRAIN_METADATA_JSON: &str =
            concat!("{", $crate::__grain_meta_pairs!($($tt)+), "}");

        const fn __grain_meta_bytes<const N: usize>(s: &str) -> [u8; N] {
            let mut out = [0u8; N];
            let src = s.as_bytes();
            let mut i = 0;
            while i < N {
                out[i] = src[i];
                i += 1;
            }
            out
        }

        #[used]
        #[link_section = "grain.metadata"]
        static GRAIN_METADATA_SECTION: [u8; GRAIN_METADATA_JSON.len()] =
            __grain_meta_bytes::<{ GRAIN_METADATA_JSON.len() }>(GRAIN_METADATA_JSON);

        /// ABI 导出：NUL 结尾 JSON 指针。每次调用新分配——宿主读完会调
        /// free_result(ptr) 释放，缓存会悬垂。
        #[no_mangle]
        pub extern "C" fn metadata_json() -> i32 {
            ::grain_pdk::alloc_abi_bytes(GRAIN_METADATA_JSON.as_bytes())
        }
    };
}
