//! HTML 文档解析与提取（ABI `grain_doc_*` 的 guest 端封装）。
//!
//! 契约见仓库根 `docs/m1-contract.md` §6。所有操作经 `HostOp` 异步桥完成，
//! 解析本身在宿主的 Worker isolate 里执行，guest 从不自旋。

use crate::host::{parse_host_response, with_arg_bytes, HostOp};
use crate::Error;

/// 已解析文档的句柄（宿主 Worker 全局自增的 docId）。
#[derive(Debug, Clone, Copy)]
pub struct Doc(u32);

impl Doc {
    /// 解析 `html`，返回文档句柄。超过宿主的 2 MB 上限时错误码为 `fuel`。
    pub async fn open(html: &str) -> crate::Result<Doc> {
        let raw = HostOp::new(unsafe {
            with_arg_bytes(html.as_bytes(), |p, l| {
                crate::host::imp::grain_doc_open(p, l)
            })
        })
        .await?;
        let raw = parse_host_response(&raw)?;
        let v: serde_json::Value = serde_json::from_str(&raw)
            .map_err(|e| Error::with_code("abi", format!("bad doc open result: {}", e)))?;
        let doc_id = v
            .get("docId")
            .and_then(|x| x.as_i64())
            .filter(|id| *id > 0 && *id <= i32::MAX as i64)
            .ok_or_else(|| Error::with_code("abi", "doc open result missing docId"))?;
        Ok(Doc(doc_id as u32))
    }

    /// 在本文档上执行提取，返回宿主响应信封（`{"rows":[...]}`）。
    /// 请求形状见契约 §2；结果可用 [`extract_rows`] 取行。
    pub async fn extract(&self, req: &serde_json::Value) -> crate::Result<serde_json::Value> {
        let body = serde_json::to_string(req)?;
        let doc_id = self.0 as i32;
        let raw = HostOp::new(unsafe {
            with_arg_bytes(body.as_bytes(), |p, l| {
                crate::host::imp::grain_doc_extract(doc_id, p, l)
            })
        })
        .await?;
        let raw = parse_host_response(&raw)?;
        serde_json::from_str(&raw)
            .map_err(|e| Error::with_code("abi", format!("bad doc extract result: {}", e)))
    }

    /// 释放文档（Worker 侧 DOM 随之丢弃）。
    pub async fn close(self) -> crate::Result<()> {
        let doc_id = self.0 as i32;
        let raw = HostOp::new(unsafe { crate::host::imp::grain_doc_close(doc_id) }).await?;
        let raw = parse_host_response(&raw)?;
        let v: serde_json::Value = serde_json::from_str(&raw)
            .map_err(|e| Error::with_code("abi", format!("bad doc close result: {}", e)))?;
        if v.get("ok").and_then(|x| x.as_bool()) == Some(true) {
            Ok(())
        } else {
            Err(Error::with_code("abi", "doc close result missing ok"))
        }
    }
}

/// 解析 `html` 并返回文档句柄（[`Doc::open`] 的便捷函数）。
pub async fn doc_open(html: &str) -> crate::Result<Doc> {
    Doc::open(html).await
}

/// 从 `doc.extract` 响应中取行数组的元素引用。缺失 `rows` 时返回空。
pub fn extract_rows(resp: &serde_json::Value) -> Vec<&serde_json::Value> {
    resp.get("rows")
        .and_then(|x| x.as_array())
        .map(|arr| arr.iter().collect())
        .unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::extract_rows;

    #[test]
    fn extract_rows_returns_row_refs() {
        let resp = serde_json::json!({
            "rows": [
                {"title": "a", "link": "https://x/1.html"},
                {"title": "b"}
            ]
        });
        let rows = extract_rows(&resp);
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0].get("title").and_then(|v| v.as_str()), Some("a"));
    }

    #[test]
    fn extract_rows_missing_or_bad_rows_is_empty() {
        assert!(extract_rows(&serde_json::json!({})).is_empty());
        assert!(extract_rows(&serde_json::json!({"rows": "nope"})).is_empty());
    }
}
