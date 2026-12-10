//! 把 AgentKernel 当库嵌进应用里，不开端口。
//!
//! 对外只有两个 C 函数：`di_ak_call`（JSON 进、JSON 出，阻塞到这一轮结束）和 `di_ak_free`。
//! 每次调用按请求里的配置现建一个内核，会话状态从 data_dir 读回来，
//! 所以模型密钥只在内存里过一下，不会写进内核的会话文件。

use core_protocol::*;
use core_runtime::{AgentKernel, ChatOptions};
use core_storage::{FileStorage, Storage};
use serde_json::{json, Value};
use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::sync::{Arc, OnceLock};
use std::time::Duration;

fn rt() -> &'static tokio::runtime::Runtime {
    static RT: OnceLock<tokio::runtime::Runtime> = OnceLock::new();
    RT.get_or_init(|| {
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .expect("tokio runtime")
    })
}

fn text<'a>(req: &'a Value, key: &str) -> Result<&'a str, String> {
    req[key]
        .as_str()
        .filter(|s| !s.is_empty())
        .ok_or_else(|| format!("缺少 {}", key))
}

async fn open(req: &Value) -> Result<(AgentKernel, String), String> {
    let dir = text(req, "data_dir")?;
    let sid = text(req, "session_id")?.to_string();
    let p = &req["provider"];
    let config = ProviderConfig {
        protocol: Protocol::OpenAI,
        base_url: p["base_url"].as_str().unwrap_or("").to_string(),
        api_key: p["api_key"].as_str().unwrap_or("").to_string(),
        model: p["model"].as_str().unwrap_or("").to_string(),
        max_tokens: p["max_tokens"].as_u64().unwrap_or(4096),
        supports_image: p["supports_image"].as_bool().unwrap_or(false),
        ..Default::default()
    };
    let storage: Arc<dyn Storage> = Arc::new(FileStorage::new(dir.to_string()));
    let kernel = AgentKernel::with_storage(config, storage);
    kernel.load_session_state(&sid).await?;
    kernel.session_mgr.get_or_create(&sid).await?;
    Ok((kernel, sid))
}

/// 说一句，等模型回完。上下文的裁剪和摘要注入都交给内核。
async fn chat(req: &Value) -> Result<Value, String> {
    let (k, sid) = open(req).await?;

    let system = req["system_prompt"].as_str().unwrap_or("");
    if k.session_mgr.get_system_prompt(&sid).as_deref() != Some(system) {
        k.session_mgr.set_system_prompt(&sid, system.to_string()).await?;
    }

    // 裁剪：活跃消息超过 trigger 条，就只留最近 retain 轮；更早的不再发给模型（原文仍在消息日志里）
    if let (Some(trigger), Some(retain)) = (req["trim"]["trigger"].as_u64(), req["trim"]["retain"].as_u64()) {
        let same = k
            .context_mgr
            .get_context(&sid)
            .map(|c| {
                c.rules.trim.mode == TrimMode::Checkpoint
                    && c.rules.trim.trigger_max_context_messages == Some(trigger)
                    && c.rules.trim.retain_recent_turns == Some(retain)
            })
            .unwrap_or(false);
        if !same {
            let ctx = k.context_mgr.set_trim_policy(
                &sid,
                TrimPolicy {
                    mode: TrimMode::Checkpoint,
                    trigger_max_context_messages: Some(trigger),
                    retain_recent_turns: Some(retain),
                    ..Default::default()
                },
            );
            k.storage.save_context_state(&ctx).await?;
        }
    }

    // 摘要：被裁掉的那部分对话，靠这段摘要留在上下文里。传 null 或空串就清掉
    if let Some(seed) = req.get("seed") {
        match seed.as_str().map(str::trim).filter(|s| !s.is_empty()) {
            Some(s) => {
                k.context_mgr.set_seed_by_kind(
                    &sid,
                    ContextSeed {
                        seed_id: "summary".to_string(),
                        session_id: sid.clone(),
                        kind: SeedKind::CompactionSummary,
                        content: s.to_string(),
                        enabled: true,
                        priority: 0,
                    },
                );
            }
            None => {
                k.context_mgr.clear_seeds(&sid, Some(SeedKind::CompactionSummary));
            }
        }
        k.storage.save_seeds(&sid, &k.context_mgr.get_seeds(&sid)).await?;
    }

    let opts = ChatOptions {
        session_id: sid.clone(),
        message: req["message"].as_str().unwrap_or("").to_string(),
        images: req["images"]
            .as_array()
            .map(|a| a.iter().filter_map(|v| v.as_str().map(String::from)).collect())
            .unwrap_or_default(),
        ..Default::default()
    };
    let secs = req["timeout_s"].as_u64().unwrap_or(120);
    let resp = match tokio::time::timeout(Duration::from_secs(secs), k.chat_with_options(opts)).await {
        Err(_) => return Err(format!("模型 {} 秒没有回完", secs)),
        Ok(Err(e)) => return Err(format!("{}（{}）", e.message, e.stage)),
        Ok(Ok(r)) => r,
    };

    Ok(json!({
        "content": resp.content,
        "finish_reason": resp.traces.last().map(|t| t.finish_reason.clone()).unwrap_or_default(),
        "input_tokens": resp.usage.input_tokens,
        "output_tokens": resp.usage.output_tokens,
        "context_messages": k.context_mgr.build_context_view(&sid).len(),
        "total_messages": k.context_mgr.get_all_messages(&sid).len(),
    }))
}

/// 把最后一条助手消息换成用户示范的说法：旧的那条从上下文里排除，新的追加进去。
async fn replace_last_assistant(req: &Value) -> Result<Value, String> {
    let (k, sid) = open(req).await?;
    let content = text(req, "content")?;
    let all = k.context_mgr.get_all_messages(&sid);
    if let Some(last) = all.iter().rev().find(|m| m.role == Role::Assistant) {
        let ctx = k.context_mgr.exclude_range(&sid, &last.message_id, &last.message_id);
        k.storage.save_context_state(&ctx).await?;
    }
    let msg = Message::new(&sid, Role::Assistant, vec![ContentBlock::text(content)]);
    k.context_mgr.add_message(&sid, msg.clone());
    k.storage.save_message(&msg).await?;
    Ok(json!({}))
}

async fn delete_session(req: &Value) -> Result<Value, String> {
    let dir = text(req, "data_dir")?;
    let sid = text(req, "session_id")?;
    FileStorage::new(dir.to_string()).delete_session_data(sid).await?;
    Ok(json!({}))
}

fn dispatch(input: &str) -> Value {
    let req: Value = match serde_json::from_str(input) {
        Ok(v) => v,
        Err(e) => return json!({"ok": false, "error": format!("请求不是合法的 JSON：{}", e)}),
    };
    let op = req["op"].as_str().unwrap_or("").to_string();
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        rt().block_on(async {
            match op.as_str() {
                "version" => Ok(json!({"version": env!("CARGO_PKG_VERSION"), "kernel": "AgentKernel"})),
                "chat" => chat(&req).await,
                "replace_last_assistant" => replace_last_assistant(&req).await,
                "delete_session" => delete_session(&req).await,
                other => Err(format!("不认识的操作：{}", other)),
            }
        })
    }));
    match result {
        Ok(Ok(mut v)) => {
            v["ok"] = json!(true);
            v
        }
        Ok(Err(e)) => json!({"ok": false, "error": e}),
        Err(_) => json!({"ok": false, "error": "内核内部出错"}),
    }
}

/// 请求和返回都是 UTF-8 的 JSON 字符串。返回的指针用 `di_ak_free` 释放。
///
/// # Safety
/// `req` 必须是以 0 结尾的有效字符串，或者是空指针。
#[no_mangle]
pub unsafe extern "C" fn di_ak_call(req: *const c_char) -> *mut c_char {
    let out = if req.is_null() {
        json!({"ok": false, "error": "空请求"})
    } else {
        dispatch(&CStr::from_ptr(req).to_string_lossy())
    };
    CString::new(out.to_string().replace('\0', ""))
        .map(CString::into_raw)
        .unwrap_or(std::ptr::null_mut())
}

/// # Safety
/// `p` 必须是 `di_ak_call` 返回的指针，且只能释放一次。
#[no_mangle]
pub unsafe extern "C" fn di_ak_free(p: *mut c_char) {
    if !p.is_null() {
        drop(CString::from_raw(p));
    }
}
