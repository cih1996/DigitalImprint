mod api;
mod llm;
mod store;

use anyhow::{bail, Context, Result};
use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::Arc;
use tower_http::services::ServeDir;

fn env_or(key: &str, default: &str) -> String {
    std::env::var(key).ok().filter(|s| !s.trim().is_empty()).unwrap_or_else(|| default.to_string())
}

#[tokio::main]
async fn main() -> Result<()> {
    let data = PathBuf::from(env_or("DI_DATA", "./data"));
    let web = PathBuf::from(env_or("DI_WEB", "./web"));
    let questions = PathBuf::from(env_or("DI_QUESTIONS", "./docs/题库-v0.md"));
    let bind: SocketAddr = env_or("DI_BIND", "127.0.0.1:8787").parse().context("DI_BIND 格式应为 地址:端口")?;
    let token = std::env::var("DI_TOKEN").ok().map(|s| s.trim().to_string()).filter(|s| !s.is_empty());

    // 档案里是心里话和原声。对外网开放却不设口令，等于把它们公开，直接拒绝启动。
    if !bind.ip().is_loopback() && token.is_none() {
        bail!("监听地址 {bind} 不是本机回环地址，必须同时设置 DI_TOKEN 访问口令");
    }

    let store = store::Store::new(&data)?;
    let uid = store.ensure_user("me")?;
    let n = store.seed_questions(&questions)?;
    let app = Arc::new(api::App { store, llm: llm::Llm::from_env(), asr: llm::Asr::from_env(), uid, token });

    println!("数字印记 v{}", store::APP_VERSION);
    println!("  数据目录  {}", data.display());
    println!("  题库      {n} 题");
    println!("  对话模型  {}", app.llm.as_ref().map(|l| l.model.as_str()).unwrap_or("未配置（只记录，不回应、不分类）"));
    println!("  语音转写  {}", app.asr.as_ref().map(|a| a.model.as_str()).unwrap_or("未配置（音频照存，暂不转写）"));
    println!("  访问口令  {}", if app.token.is_some() { "已设置" } else { "未设置（仅本机可访问）" });
    println!("  地址      http://{bind}");

    let router = axum::Router::new().nest("/api", api::router(app)).fallback_service(ServeDir::new(web));
    let listener = tokio::net::TcpListener::bind(bind).await?;
    axum::serve(listener, router)
        .with_graceful_shutdown(async {
            let _ = tokio::signal::ctrl_c().await;
        })
        .await?;
    Ok(())
}
