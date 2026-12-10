use crate::llm::{classify_prompt, extract_prompt, treehole_prompt, Asr, Llm};
use crate::store::{id_time, new_id, NewEntry, Store};
use anyhow::anyhow;
use axum::body::{Body, Bytes};
use axum::extract::{DefaultBodyLimit, Path, Query, Request, State};
use axum::http::{header, HeaderMap, HeaderValue, StatusCode};
use axum::middleware::Next;
use axum::response::{IntoResponse, Response};
use axum::routing::{delete, get, post};
use axum::{Json, Router};
use serde::Deserialize;
use serde_json::{json, Value};
use std::sync::Arc;
use tower::ServiceExt;
use tower_http::services::ServeFile;

pub struct App {
    pub store: Store,
    pub llm: Option<Llm>,
    pub asr: Option<Asr>,
    pub uid: String,
    pub token: Option<String>,
}

type S = State<Arc<App>>;

pub struct ApiErr(pub StatusCode, pub String);

impl IntoResponse for ApiErr {
    fn into_response(self) -> Response {
        (self.0, Json(json!({"error": self.1}))).into_response()
    }
}

impl<E: Into<anyhow::Error>> From<E> for ApiErr {
    fn from(e: E) -> Self {
        let e = e.into();
        eprintln!("[error] {e:#}");
        ApiErr(StatusCode::INTERNAL_SERVER_ERROR, format!("{e:#}"))
    }
}

type R<T = Json<Value>> = Result<T, ApiErr>;

fn bad(msg: &str) -> ApiErr {
    ApiErr(StatusCode::BAD_REQUEST, msg.to_string())
}

fn not_found() -> ApiErr {
    ApiErr(StatusCode::NOT_FOUND, "不存在".to_string())
}

fn need_text_consent(app: &App) -> Result<(), ApiErr> {
    if app.store.consent(&app.uid, "text_collection")? {
        return Ok(());
    }
    Err(ApiErr(StatusCode::FORBIDDEN, "文字采集已关闭，请先在「我的印记」里打开".into()))
}

fn clean(s: &Option<String>) -> Option<String> {
    s.as_deref().map(str::trim).filter(|s| !s.is_empty()).map(String::from)
}

pub fn router(app: Arc<App>) -> Router {
    Router::new()
        .route("/status", get(status))
        .route("/treehole/message", post(treehole))
        .route("/daily/next", get(daily_next))
        .route("/daily/answer", post(daily_answer))
        .route("/audio", post(upload_audio).layer(DefaultBodyLimit::max(512 * 1024 * 1024)))
        .route("/audio/:id", get(get_audio))
        .route("/audio/:id/labels", post(add_label))
        .route("/timeline", get(timeline))
        .route("/entries/:id", delete(delete_entry))
        .route("/profile", get(profile))
        .route("/consents", get(get_consents).post(set_consent))
        .route("/reprocess", post(reprocess))
        .route("/export", get(export))
        .layer(axum::middleware::from_fn_with_state(app.clone(), auth))
        .with_state(app)
}

/// 口令校验：请求头 Authorization: Bearer <口令>；音频和导出这类由浏览器直接取的地址也接受 ?token=。
async fn auth(State(app): S, req: Request, next: Next) -> Response {
    if let Some(t) = &app.token {
        let by_header = req
            .headers()
            .get(header::AUTHORIZATION)
            .and_then(|v| v.to_str().ok())
            .map(|v| v == format!("Bearer {t}"))
            .unwrap_or(false);
        let by_query = req.uri().query().map(|q| q.split('&').any(|kv| kv == format!("token={t}"))).unwrap_or(false);
        if !by_header && !by_query {
            return ApiErr(StatusCode::UNAUTHORIZED, "需要访问口令".into()).into_response();
        }
    }
    next.run(req).await
}

async fn status(State(app): S) -> R {
    Ok(Json(json!({
        "version": crate::store::APP_VERSION,
        "llm": app.llm.as_ref().map(|l| l.model.clone()),
        "asr": app.asr.as_ref().map(|a| a.model.clone()),
        "consents": app.store.consents(&app.uid)?,
    })))
}

// ---------- 音频 ----------

#[derive(Deserialize)]
struct AudioQ {
    duration_ms: Option<i64>,
    sample_rate: Option<i64>,
    channels: Option<i64>,
    device: Option<String>,
}

async fn upload_audio(State(app): S, Query(q): Query<AudioQ>, headers: HeaderMap, body: Bytes) -> R {
    if !app.store.consent(&app.uid, "voice_storage")? {
        return Err(ApiErr(StatusCode::FORBIDDEN, "语音保存未开启，请先在「我的印记」里打开".into()));
    }
    if body.is_empty() {
        return Err(bad("音频为空"));
    }
    let mime = headers.get(header::CONTENT_TYPE).and_then(|v| v.to_str().ok()).unwrap_or("application/octet-stream").to_string();
    let ext = match mime.as_str() {
        m if m.contains("wav") => "wav",
        m if m.contains("webm") => "webm",
        m if m.contains("ogg") => "ogg",
        m if m.contains("mp4") => "m4a",
        m if m.contains("flac") => "flac",
        _ => "bin",
    };
    let id = app.store.save_audio(&app.uid, &body, ext, &mime, q.duration_ms, q.sample_rate, q.channels, q.device.as_deref())?;
    Ok(Json(json!({"id": id})))
}

async fn serve(path: std::path::PathBuf, req: Request) -> Response {
    match ServeFile::new(path).oneshot(req).await {
        Ok(res) => res.map(Body::new),
        Err(e) => match e {},
    }
}

async fn get_audio(State(app): S, Path(id): Path<String>, req: Request) -> R<Response> {
    let a = app.store.get_audio(&app.uid, &id).map_err(|_| not_found())?.ok_or_else(not_found)?;
    let path = app.store.user_path(&app.uid, a["path"].as_str().unwrap_or(""))?;
    Ok(serve(path, req).await)
}

async fn add_label(State(app): S, Path(id): Path<String>, Json(label): Json<Value>) -> R {
    if !label.is_object() {
        return Err(bad("标注必须是对象"));
    }
    app.store.get_audio(&app.uid, &id).map_err(|_| not_found())?.ok_or_else(not_found)?;
    let lid = app.store.add_label(&app.uid, &id, "user", true, &label, None)?;
    Ok(Json(json!({"id": lid})))
}

async fn transcribe(app: &App, audio_id: &str) -> anyhow::Result<Option<String>> {
    let Some(asr) = &app.asr else { return Ok(None) };
    let a = app.store.get_audio(&app.uid, audio_id)?.ok_or_else(|| anyhow!("音频不存在"))?;
    if let Some(t) = a["transcript"].as_str() {
        return Ok(Some(t.to_string()));
    }
    let path = app.store.user_path(&app.uid, a["path"].as_str().unwrap_or(""))?;
    let data = tokio::fs::read(&path).await?;
    let name = path.file_name().and_then(|n| n.to_str()).unwrap_or("audio.wav").to_string();
    let text = asr.transcribe(data, name, a["mime"].as_str().unwrap_or("audio/wav")).await?;
    app.store.set_transcript(&app.uid, audio_id, &text, &asr.model)?;
    Ok(Some(text))
}

// ---------- 树洞 ----------

#[derive(Deserialize)]
struct TreeMsg {
    session_id: Option<String>,
    text: Option<String>,
    audio_id: Option<String>,
    /// 这条是心里话（没说出口的想法），存进 thought_text。
    #[serde(default)]
    thought: bool,
}

/// 把一次树洞对话整理成发给模型的消息列表。
fn session_messages(app: &App, sid: &str) -> anyhow::Result<Vec<Value>> {
    Ok(app
        .store
        .session_entries(&app.uid, sid)?
        .iter()
        .filter_map(|e| {
            let role = if e["role"].as_str() == Some("assistant") { "assistant" } else { "user" };
            if let Some(t) = e["said_text"].as_str() {
                return Some(json!({"role": role, "content": t}));
            }
            let t = e["thought_text"].as_str()?;
            Some(json!({"role": role, "content": format!("（心里话，没说出口）{t}")}))
        })
        .collect())
}

async fn treehole(State(app): S, Json(m): Json<TreeMsg>) -> R {
    need_text_consent(&app)?;
    let uid = &app.uid;
    let mut text = clean(&m.text);
    let typed = text.is_some();
    let mut out = json!({"reply": null});
    if let Some(aid) = &m.audio_id {
        app.store.get_audio(uid, aid).map_err(|_| bad("音频 id 无效"))?.ok_or_else(|| bad("音频不存在"))?;
        if text.is_none() {
            match transcribe(&app, aid).await {
                Ok(t) => text = t,
                Err(e) => out["asr_error"] = json!(format!("{e:#}")),
            }
        }
    }
    if text.is_none() && m.audio_id.is_none() {
        return Err(bad("内容为空"));
    }
    let sid = match &m.session_id {
        Some(s) => {
            id_time(s).map_err(|_| bad("session_id 无效"))?;
            s.clone()
        }
        None => new_id(),
    };
    let audio_ids: Vec<String> = m.audio_id.iter().cloned().collect();
    let input_type = match (typed, m.audio_id.is_some()) {
        (true, true) => "text_with_voice",
        (false, true) => "voice",
        _ => "text",
    };
    let eid = app.store.insert_entry(
        uid,
        &NewEntry {
            mode: "treehole",
            role: "user",
            session_id: Some(&sid),
            said_text: if m.thought { None } else { text.as_deref() },
            thought_text: if m.thought { text.as_deref() } else { None },
            input_type,
            audio_ids: &audio_ids,
            ..Default::default()
        },
    )?;
    for a in &audio_ids {
        app.store.attach_audio(uid, a, &eid, None)?;
    }
    app.store.set_job(uid, &eid, "pending", None)?;
    out["session_id"] = json!(sid);
    out["entry_id"] = json!(eid);
    out["text"] = json!(text);

    // 记录已经落盘。下面是模型回应；模型不可用时如实告诉前端，不编造回复。
    if text.is_none() {
        out["reason"] = json!("no_transcript");
        return Ok(Json(out));
    }
    let Some(llm) = &app.llm else {
        out["reason"] = json!("llm_not_configured");
        return Ok(Json(out));
    };
    let prev = app.store.get_episode(uid, &sid)?;
    let followups = prev.as_ref().and_then(|e| e["data"]["followups"].as_i64()).unwrap_or(0);
    let result = match llm.chat_json(&treehole_prompt(followups), session_messages(&app, &sid)?).await {
        Ok(v) if v["reply"].as_str().map(|s| !s.trim().is_empty()).unwrap_or(false) => Ok(v),
        Ok(_) => Err(anyhow!("模型返回里没有 reply")),
        Err(e) => Err(e),
    };
    match result {
        Err(e) => {
            let msg = format!("{e:#}");
            eprintln!("[treehole] {msg}");
            app.store.set_job(uid, &eid, "error", Some(&msg))?;
            out["reason"] = json!(format!("llm_error: {msg}"));
        }
        Ok(v) => {
            let reply = v["reply"].as_str().unwrap_or_default().trim().to_string();
            app.store.insert_entry(
                uid,
                &NewEntry {
                    mode: "treehole",
                    role: "assistant",
                    session_id: Some(&sid),
                    said_text: Some(&reply),
                    input_type: "text",
                    model: Some(&llm.model),
                    ..Default::default()
                },
            )?;
            let mut ep = if v["episode"].is_object() { v["episode"].clone() } else { json!({}) };
            let asked = v["asked_followup"].as_bool().unwrap_or(false);
            ep["followups"] = json!(followups + asked as i64);
            ep["crisis"] = json!(v["crisis"].as_bool().unwrap_or(false));
            app.store.upsert_episode(uid, &sid, &ep, &llm.model)?;
            app.store.touch_people(uid, &ep["people"])?;
            if let (Some(aid), true) = (&m.audio_id, v["label"].is_object()) {
                app.store.add_label(uid, aid, "ai", false, &v["label"], Some(&llm.model))?;
                out["ai_label"] = v["label"].clone();
            }
            app.store.set_job(uid, &eid, "done", None)?;
            out["reply"] = json!(reply);
            out["crisis"] = ep["crisis"].clone();
            out["episode"] = ep;
        }
    }
    Ok(Json(out))
}

// ---------- 每日一问 ----------

async fn daily_next(State(app): S) -> R {
    Ok(Json(json!({"question": app.store.next_question(&app.uid)?})))
}

#[derive(Deserialize)]
struct Clip {
    audio_id: String,
    label: Option<Value>,
}

#[derive(Deserialize)]
struct Answer {
    /// 回答题库里的题时填；配音、多版本这类自由录制不填，改填 mode。
    question_id: Option<String>,
    mode: Option<String>,
    prompt_text: Option<String>,
    said_text: Option<String>,
    thought_text: Option<String>,
    #[serde(default)]
    audios: Vec<Clip>,
    #[serde(default)]
    skipped: bool,
}

async fn daily_answer(State(app): S, Json(a): Json<Answer>) -> R {
    need_text_consent(&app)?;
    let uid = &app.uid;
    let q = match &a.question_id {
        Some(id) => app.store.get_question(id)?.ok_or_else(|| bad("题目不存在"))?,
        None => match a.mode.as_deref() {
            Some("dubbing") => json!({"kind": "配音", "text": clean(&a.prompt_text)}),
            Some("variant") => json!({"kind": "多版本", "text": clean(&a.prompt_text)}),
            _ => return Err(bad("缺少 question_id，或 mode 不是 dubbing / variant")),
        },
    };
    let (said, thought) = (clean(&a.said_text), clean(&a.thought_text));
    if !a.skipped && said.is_none() && thought.is_none() && a.audios.is_empty() {
        return Err(bad("回答为空；不想答可以跳过"));
    }
    for c in &a.audios {
        app.store.get_audio(uid, &c.audio_id).map_err(|_| bad("音频 id 无效"))?.ok_or_else(|| bad("音频不存在"))?;
    }
    let mode = match q["kind"].as_str() {
        Some("配音") => "dubbing",
        Some("多版本") => "variant",
        _ => "daily",
    };
    let audio_ids: Vec<String> = a.audios.iter().map(|c| c.audio_id.clone()).collect();
    let input_type = match (said.is_some() || thought.is_some(), !audio_ids.is_empty()) {
        (true, true) => "text_with_voice",
        (false, true) => "voice",
        _ => "text",
    };
    let eid = app.store.insert_entry(
        uid,
        &NewEntry {
            mode,
            role: "user",
            question_id: a.question_id.as_deref(),
            prompt_text: q["text"].as_str(),
            said_text: said.as_deref(),
            thought_text: thought.as_deref(),
            input_type,
            audio_ids: &audio_ids,
            skipped: a.skipped,
            ..Default::default()
        },
    )?;
    // 同一题下的多段录音共用一个组号，便于以后把"同一句话的不同语气"放在一起看。
    let group = if audio_ids.len() > 1 { Some(eid.as_str()) } else { None };
    for c in &a.audios {
        app.store.attach_audio(uid, &c.audio_id, &eid, group)?;
        if let Some(l) = c.label.as_ref().filter(|l| l.is_object()) {
            app.store.add_label(uid, &c.audio_id, "user", true, l, None)?;
        }
    }
    if let Some(qid) = &a.question_id {
        app.store.log_question(uid, qid, &eid, a.skipped)?;
    }
    if !a.skipped {
        app.store.set_job(uid, &eid, "pending", None)?;
        let (app2, eid2) = (app.clone(), eid.clone());
        tokio::spawn(async move {
            if let Err(e) = process_job(&app2, &eid2).await {
                eprintln!("[job {eid2}] {e:#}");
            }
        });
    }
    Ok(Json(json!({"entry_id": eid, "next": app.store.next_question(uid)?})))
}

// ---------- 后台分析 ----------

/// 处理一条记录的分析任务：补转写，然后分类（每日一问）或提取要素（树洞）。
/// 模型没配置时任务保持 pending，等配置好以后用 /api/reprocess 补跑。
async fn process_job(app: &App, entry_id: &str) -> anyhow::Result<()> {
    let r = run_job(app, entry_id).await;
    if let Err(e) = &r {
        app.store.set_job(&app.uid, entry_id, "error", Some(&format!("{e:#}")))?;
    }
    r
}

async fn run_job(app: &App, entry_id: &str) -> anyhow::Result<()> {
    let uid = &app.uid;
    let Some(e) = app.store.get_entry(uid, entry_id)? else {
        return app.store.set_job(uid, entry_id, "done", Some("记录已删除"));
    };
    let audio_ids: Vec<String> =
        e["audio_ids"].as_array().map(|a| a.iter().filter_map(|v| v.as_str().map(String::from)).collect()).unwrap_or_default();
    let mut transcripts = vec![];
    for aid in &audio_ids {
        if let Some(t) = transcribe(app, aid).await? {
            transcripts.push(t);
        }
    }
    let Some(llm) = &app.llm else { return Ok(()) };
    let mode = e["mode"].as_str().unwrap_or("");
    if mode == "treehole" {
        let Some(sid) = e["session_id"].as_str() else { return Ok(()) };
        let mut msgs = session_messages(app, sid)?;
        if e["said_text"].is_null() && e["thought_text"].is_null() {
            // 纯语音消息当时没转写，现在补上了，把转写并入对话。
            msgs.extend(transcripts.iter().map(|t| json!({"role": "user", "content": t})));
        }
        if msgs.is_empty() {
            return Ok(());
        }
        let convo = msgs
            .iter()
            .map(|m| format!("{}：{}", if m["role"] == "user" { "用户" } else { "AI" }, m["content"].as_str().unwrap_or("")))
            .collect::<Vec<_>>()
            .join("\n");
        let mut ep = llm.chat_json(&extract_prompt(), vec![json!({"role": "user", "content": convo})]).await?;
        let prev = app.store.get_episode(uid, sid)?;
        ep = if ep["episode"].is_object() {
            let crisis = ep["crisis"].clone();
            let mut inner = ep["episode"].clone();
            inner["crisis"] = crisis;
            inner
        } else {
            ep
        };
        ep["followups"] = json!(prev.as_ref().and_then(|p| p["data"]["followups"].as_i64()).unwrap_or(0));
        app.store.upsert_episode(uid, sid, &ep, &llm.model)?;
        app.store.touch_people(uid, &ep["people"])?;
    } else {
        let said = e["said_text"].as_str().map(String::from).or_else(|| (!transcripts.is_empty()).then(|| transcripts.join("\n")));
        let content = format!(
            "题目：{}\n说出口的话：{}\n心里想的：{}",
            e["prompt_text"].as_str().unwrap_or(""),
            said.as_deref().unwrap_or("（未填）"),
            e["thought_text"].as_str().unwrap_or("（未填）")
        );
        if said.is_none() && e["thought_text"].is_null() {
            return Ok(()); // 只有音频且没有转写，等语音转文字配置好再跑
        }
        let v = llm.chat_json(&classify_prompt(), vec![json!({"role": "user", "content": content})]).await?;
        app.store.upsert_tags(uid, entry_id, &v, &llm.model)?;
        app.store.touch_people(uid, &v["people"])?;
        // 多版本录制的每段语气不同，文字分不出来，不做 AI 预填。
        if mode != "variant" && v["label"].is_object() {
            for aid in &audio_ids {
                if !app.store.labels(uid, aid)?.iter().any(|l| l["source"] == "ai") {
                    app.store.add_label(uid, aid, "ai", false, &v["label"], Some(&llm.model))?;
                }
            }
        }
    }
    app.store.set_job(uid, entry_id, "done", None)
}

async fn reprocess(State(app): S) -> R {
    let jobs = app.store.open_jobs(&app.uid)?;
    let (mut ok, mut failed) = (0, 0);
    for j in &jobs {
        let Some(id) = j["entry_id"].as_str() else { continue };
        match process_job(&app, id).await {
            Ok(()) => ok += 1,
            Err(e) => {
                eprintln!("[job {id}] {e:#}");
                failed += 1;
            }
        }
    }
    let still_open = app.store.open_jobs(&app.uid)?.len();
    Ok(Json(json!({"tried": jobs.len(), "ran": ok, "failed": failed, "still_open": still_open,
        "llm": app.llm.is_some(), "asr": app.asr.is_some()})))
}

// ---------- 我的印记 ----------

#[derive(Deserialize)]
struct TimelineQ {
    before: Option<String>,
    limit: Option<usize>,
}

async fn timeline(State(app): S, Query(q): Query<TimelineQ>) -> R {
    let limit = q.limit.unwrap_or(30).clamp(1, 200);
    let items = app.store.timeline(&app.uid, q.before.as_deref(), limit)?;
    Ok(Json(json!({"items": items})))
}

async fn delete_entry(State(app): S, Path(id): Path<String>) -> R {
    if !app.store.delete_entry(&app.uid, &id).map_err(|_| not_found())? {
        return Err(not_found());
    }
    Ok(Json(json!({"deleted": true})))
}

async fn profile(State(app): S) -> R {
    let mut s = app.store.stats(&app.uid)?;
    s["consents"] = app.store.consents(&app.uid)?;
    s["questions_total"] = json!(app.store.questions()?.len());
    Ok(Json(s))
}

async fn get_consents(State(app): S) -> R {
    Ok(Json(app.store.consents(&app.uid)?))
}

#[derive(Deserialize)]
struct ConsentReq {
    item: String,
    granted: bool,
}

async fn set_consent(State(app): S, Json(c): Json<ConsentReq>) -> R {
    if !crate::store::CONSENT_ITEMS.contains(&c.item.as_str()) {
        return Err(bad("未知的同意项"));
    }
    app.store.set_consent(&app.uid, &c.item, c.granted)?;
    Ok(Json(app.store.consents(&app.uid)?))
}

async fn export(State(app): S, req: Request) -> R<Response> {
    let app2 = app.clone();
    let path = tokio::task::spawn_blocking(move || app2.store.export(&app2.uid)).await??;
    let name = path.file_name().and_then(|n| n.to_str()).unwrap_or("export.zip").to_string();
    let mut res = serve(path, req).await;
    res.headers_mut().insert(
        header::CONTENT_DISPOSITION,
        HeaderValue::from_str(&format!("attachment; filename=\"{name}\"")).map_err(|e| anyhow!(e))?,
    );
    Ok(res)
}
