//! `plugin_meta!` 展开结果的编译期正确性：JSON 必须可解析、嵌套结构完整。
//!
//! 宏本体是 `concat!` 在编译期拼出的常量，所以这里能测到「宏真的产出了合法
//! JSON」。每个 crate 只能展开一次（`metadata_json` / custom section 是单例
//! ABI 产物），旧式与混合写法由 `src/lib.rs` 内的单元测试覆盖。

use grain_pdk::plugin_meta;

plugin_meta! {
    abiVersion: 1,
    name: "360资源",
    type: "bangumi",
    nsfw: false,
    capabilities: ["http", "log"],
    permissions: {
        net: ["https://a.com:443", "https://*.b.com:443"],
        log: true,
        crypto: ["md5", "base64"],
    },
}

fn parsed() -> serde_json::Value {
    serde_json::from_str(GRAIN_METADATA_JSON)
        .unwrap_or_else(|e| panic!("metadata is not valid JSON: {e}\n{GRAIN_METADATA_JSON}"))
}

#[test]
fn metadata_json_is_valid_json() {
    let v = parsed();
    assert_eq!(v["abiVersion"], 1);
    assert_eq!(v["name"], "360资源");
    assert_eq!(v["type"], "bangumi");
    assert_eq!(v["nsfw"], false);
    assert_eq!(v["capabilities"], serde_json::json!(["http", "log"]));
}

#[test]
fn nested_permissions_survive_expansion() {
    let v = parsed();
    let perms = &v["permissions"];
    assert_eq!(
        perms["net"],
        serde_json::json!(["https://a.com:443", "https://*.b.com:443"])
    );
    assert_eq!(perms["log"], true);
    assert_eq!(perms["crypto"], serde_json::json!(["md5", "base64"]));
}

#[test]
fn custom_section_bytes_match_constant() {
    assert_eq!(
        GRAIN_METADATA_SECTION.as_slice(),
        GRAIN_METADATA_JSON.as_bytes()
    );
}

// 注意：`metadata_json()` 走的是 32 位 ABI 指针（native 测试进程里 64 位
// 静态地址截断成 i32 后不可用），只能在 wasm 运行时验证——宿主侧由
// harness 的 metadata 解析覆盖，这里仅保证符号存在且链接通过。

#[test]
fn metadata_json_export_is_linked() {
    let _f: extern "C" fn() -> i32 = metadata_json;
}
