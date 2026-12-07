//! `#[plugin_fn]`：把插件作者的 `async fn latest(page: u32) -> Result<Value, Error>`
//! 转成 ABI 导出的 `extern "C" fn latest(page: i32) -> i32`（注册 task 并返回 handle）。
//!
//! 支持以下参数映射：
//!   `u32`/`i32`   ← i32（原样/转型）
//!   `u64`/`i64`   ← i64
//!   `String`      ← kw_ptr:i32（宿主写入的 NUL 结尾 UTF-8 串）
//! 返回类型必须是 `Result<T, E>`（`T: serde::Serialize`，`E: Display`）。
//!
//! `String` 入参在导出函数体内同步解码，future 捕获解码后的 `String` 而非
//! 指针——宿主在 `fn()` 返回后立即 `dealloc` 该缓冲，延迟到首次 poll 再读
//! 会读到已释放内存。

use proc_macro::TokenStream;
use quote::{format_ident, quote};
use syn::{FnArg, ItemFn, Pat};

#[proc_macro_attribute]
pub fn plugin_fn(_attr: TokenStream, item: TokenStream) -> TokenStream {
    expand(item.into())
        .unwrap_or_else(|e| e.to_compile_error())
        .into()
}

/// 宏主体（与 `proc_macro` 解耦以便单元测试展开结果）。
fn expand(item: proc_macro2::TokenStream) -> syn::Result<proc_macro2::TokenStream> {
    let func: ItemFn = syn::parse2(item)?;

    if func.sig.asyncness.is_none() {
        return Err(syn::Error::new_spanned(
            func.sig.fn_token,
            "plugin_fn requires an async fn",
        ));
    }
    if !func.sig.generics.params.is_empty() {
        return Err(syn::Error::new_spanned(
            &func.sig.generics,
            "plugin_fn does not support generics",
        ));
    }

    let outer_name = func.sig.ident.clone();
    let inner_name = format_ident!("__grain_impl_{}", outer_name);
    let vis = &func.vis;
    let output = &func.sig.output;
    let block = &func.block;

    let mut export_params: Vec<proc_macro2::TokenStream> = Vec::new();
    let mut call_args: Vec<proc_macro2::TokenStream> = Vec::new();
    let mut prelude: Vec<proc_macro2::TokenStream> = Vec::new();
    let mut inner_inputs: Vec<FnArg> = Vec::new();

    for input in &func.sig.inputs {
        let FnArg::Typed(pt) = input else {
            return Err(syn::Error::new_spanned(
                input,
                "plugin_fn does not support self",
            ));
        };
        let Pat::Ident(pi) = &*pt.pat else {
            return Err(syn::Error::new_spanned(
                &pt.pat,
                "plugin_fn args must be simple identifiers",
            ));
        };
        let ident = &pi.ident;
        let ty = &pt.ty;
        let ty_str = quote!(#ty).to_string().replace(' ', "");
        inner_inputs.push(input.clone());

        match ty_str.as_str() {
            "u32" => {
                export_params.push(quote!(#ident: i32));
                call_args.push(quote!(#ident as u32));
            }
            "i32" => {
                export_params.push(quote!(#ident: i32));
                call_args.push(quote!(#ident));
            }
            "u64" | "i64" => {
                export_params.push(quote!(#ident: i64));
                call_args.push(quote!(#ident as #ty));
            }
            "String" => {
                let ptr = format_ident!("{}_ptr", ident);
                export_params.push(quote!(#ptr: i32));
                // 宿主在 fn() 返回后立即 dealloc 入参缓冲：同步解码后再交给
                // future，避免首次 poll 时读悬垂指针。
                prelude.push(quote! {
                    let #ident: ::std::string::String =
                        unsafe { ::grain_pdk::read_cstr(#ptr) };
                });
                call_args.push(quote!(#ident));
            }
            other => {
                return Err(syn::Error::new_spanned(
                    &pt.ty,
                    format!("unsupported plugin_fn arg type `{other}` (supported: u32, i32, u64, i64, String)"),
                ));
            }
        }
    }

    let expanded = quote! {
        #vis async fn #inner_name(#(#inner_inputs),*) #output #block

        #[no_mangle]
        pub extern "C" fn #outer_name(#(#export_params),*) -> i32 {
            use ::grain_pdk::IntoPluginError as _;
            #(#prelude)*
            ::grain_pdk::spawn(async move {
                match #inner_name(#(#call_args),*).await {
                    ::std::result::Result::Ok(v) => {
                        ::std::result::Result::Ok(::grain_pdk::to_json_string(&v))
                    }
                    ::std::result::Result::Err(e) => {
                        ::std::result::Result::Err(e.into_plugin_error())
                    }
                }
            })
        }
    };

    Ok(expanded)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn string_arg_decoded_outside_future() {
        let out = expand(quote! {
            pub async fn search(keyword: String) -> Result<Value> {
                Ok(Value::Null)
            }
        })
        .unwrap()
        .to_string();
        // 解码语句在 spawn 之前（同步执行），future 只捕获解码后的 String。
        let decode = out
            .find("let keyword : :: std :: string :: String")
            .unwrap();
        let spawn = out.find("spawn").unwrap();
        assert!(decode < spawn, "read_cstr must run before spawn: {out}");
        // 解引用的是宿主传入的指针参数，而不是在 future 内读 ptr。
        assert!(out.contains("read_cstr (keyword_ptr)"), "{out}");
        assert!(!out.contains("read_cstr (keyword)"), "{out}");
        assert!(out.contains("keyword_ptr : i32"), "{out}");
    }

    #[test]
    fn error_goes_through_into_plugin_error() {
        let out = expand(quote! {
            pub async fn latest(page: u32) -> Result<Value> {
                Ok(Value::Null)
            }
        })
        .unwrap()
        .to_string();
        // #7：错误不再被压成 Error::msg(ToString)，而是走保留 code 的转换。
        assert!(out.contains("into_plugin_error"), "{out}");
        assert!(!out.contains("Error :: msg"), "{out}");
        assert!(
            out.contains("use :: grain_pdk :: IntoPluginError as _"),
            "{out}"
        );
    }

    #[test]
    fn unsupported_arg_type_is_rejected() {
        let err = expand(quote! {
            pub async fn f(x: Vec<u8>) -> Result<Value> { Ok(Value::Null) }
        })
        .unwrap_err();
        assert!(err.to_string().contains("unsupported plugin_fn arg type"));
    }
}
