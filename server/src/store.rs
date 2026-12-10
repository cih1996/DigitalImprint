//! 分片存储。
//!
//! 目录布局（一个用户一个目录，删除用户等于删除目录）：
//!
//! ```text
//! <root>/system.db                      用户表、题库
//! <root>/users/<uid>/meta.db            同意记录、答题日志
//! <root>/users/<uid>/raw/<年份>.db      原始层，按年分片：entries、audio、voice_labels
//! <root>/users/<uid>/derived.db         提取层，可整库删除后重算
//! <root>/users/<uid>/audio/<年>/<月>/   音频原件，不进数据库
//! ```
//!
//! 所有 id 都是 ULID，自带时间，按 id 的年份就能定位它在哪个分片。

use anyhow::{anyhow, bail, Result};
use chrono::{DateTime, Datelike, Utc};
use rusqlite::{params, types::ValueRef, Connection};
use serde_json::{json, Map, Value};
use std::collections::HashMap;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use ulid::Ulid;

pub type Db = Arc<Mutex<Connection>>;

const SYSTEM_DDL: &str = "
CREATE TABLE IF NOT EXISTS users(id TEXT PRIMARY KEY, name TEXT NOT NULL, created_at TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS questions(
  id TEXT PRIMARY KEY, dimension TEXT NOT NULL, kind TEXT NOT NULL, voice INTEGER NOT NULL DEFAULT 0,
  text TEXT NOT NULL, source TEXT NOT NULL DEFAULT 'seed', language TEXT NOT NULL DEFAULT 'zh');
";

const META_DDL: &str = "
CREATE TABLE IF NOT EXISTS consents(id TEXT PRIMARY KEY, item TEXT NOT NULL, granted INTEGER NOT NULL, created_at TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS question_log(
  id TEXT PRIMARY KEY, question_id TEXT NOT NULL, entry_id TEXT, skipped INTEGER NOT NULL DEFAULT 0, created_at TEXT NOT NULL);
CREATE INDEX IF NOT EXISTS idx_qlog_q ON question_log(question_id);
";

const RAW_DDL: &str = "
CREATE TABLE IF NOT EXISTS entries(
  id TEXT PRIMARY KEY, created_at TEXT NOT NULL, mode TEXT NOT NULL, role TEXT NOT NULL DEFAULT 'user',
  session_id TEXT, question_id TEXT, prompt_text TEXT, said_text TEXT, thought_text TEXT,
  input_type TEXT NOT NULL DEFAULT 'text', audio_ids TEXT NOT NULL DEFAULT '[]',
  skipped INTEGER NOT NULL DEFAULT 0, model TEXT, app_version TEXT);
CREATE INDEX IF NOT EXISTS idx_entries_session ON entries(session_id);
CREATE TABLE IF NOT EXISTS audio(
  id TEXT PRIMARY KEY, created_at TEXT NOT NULL, entry_id TEXT, path TEXT NOT NULL, mime TEXT, bytes INTEGER,
  duration_ms INTEGER, sample_rate INTEGER, channels INTEGER, device TEXT,
  transcript TEXT, asr_model TEXT, variant_group_id TEXT);
CREATE TABLE IF NOT EXISTS voice_labels(
  id TEXT PRIMARY KEY, created_at TEXT NOT NULL, audio_id TEXT NOT NULL, source TEXT NOT NULL,
  confirmed INTEGER NOT NULL DEFAULT 0, label TEXT NOT NULL, schema_version INTEGER NOT NULL DEFAULT 1, model TEXT);
CREATE INDEX IF NOT EXISTS idx_labels_audio ON voice_labels(audio_id);
";

const DERIVED_DDL: &str = "
CREATE TABLE IF NOT EXISTS episodes(session_id TEXT PRIMARY KEY, updated_at TEXT NOT NULL, data TEXT NOT NULL, model TEXT);
CREATE TABLE IF NOT EXISTS tags(entry_id TEXT PRIMARY KEY, updated_at TEXT NOT NULL, data TEXT NOT NULL, model TEXT);
CREATE TABLE IF NOT EXISTS people(
  name TEXT PRIMARY KEY, relation TEXT, first_seen TEXT NOT NULL, last_seen TEXT NOT NULL, mentions INTEGER NOT NULL DEFAULT 1);
CREATE TABLE IF NOT EXISTS jobs(entry_id TEXT PRIMARY KEY, status TEXT NOT NULL, error TEXT, updated_at TEXT NOT NULL);
";

pub const APP_VERSION: &str = env!("CARGO_PKG_VERSION");
pub const CONSENT_ITEMS: [&str; 3] = ["text_collection", "voice_storage", "voice_cloning"];

pub fn now() -> String {
    Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Millis, true)
}

pub fn new_id() -> String {
    Ulid::new().to_string()
}

pub fn id_time(id: &str) -> Result<DateTime<Utc>> {
    let u = Ulid::from_string(id).map_err(|_| anyhow!("无效的 id: {id}"))?;
    Ok(DateTime::<Utc>::from(u.datetime()))
}

fn id_year(id: &str) -> Result<i32> {
    Ok(id_time(id)?.year())
}

fn row_json(row: &rusqlite::Row) -> rusqlite::Result<Value> {
    let names: Vec<String> = row.as_ref().column_names().iter().map(|s| s.to_string()).collect();
    let mut m = Map::new();
    for (i, name) in names.into_iter().enumerate() {
        let v = match row.get_ref(i)? {
            ValueRef::Null | ValueRef::Blob(_) => Value::Null,
            ValueRef::Integer(n) => json!(n),
            ValueRef::Real(f) => json!(f),
            ValueRef::Text(t) => {
                let s = String::from_utf8_lossy(t).to_string();
                if matches!(name.as_str(), "audio_ids" | "label" | "data") {
                    serde_json::from_str(&s).unwrap_or(Value::String(s))
                } else {
                    Value::String(s)
                }
            }
        };
        m.insert(name, v);
    }
    Ok(Value::Object(m))
}

fn query(db: &Db, sql: &str, p: impl rusqlite::Params) -> Result<Vec<Value>> {
    let c = db.lock().unwrap();
    let mut st = c.prepare(sql)?;
    let rows = st.query_map(p, row_json)?.collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

fn exec(db: &Db, sql: &str, p: impl rusqlite::Params) -> Result<usize> {
    Ok(db.lock().unwrap().execute(sql, p)?)
}

#[derive(Default)]
pub struct NewEntry<'a> {
    pub mode: &'a str,
    pub role: &'a str,
    pub session_id: Option<&'a str>,
    pub question_id: Option<&'a str>,
    pub prompt_text: Option<&'a str>,
    pub said_text: Option<&'a str>,
    pub thought_text: Option<&'a str>,
    pub input_type: &'a str,
    pub audio_ids: &'a [String],
    pub skipped: bool,
    pub model: Option<&'a str>,
}

pub struct Store {
    root: PathBuf,
    conns: Mutex<HashMap<PathBuf, Db>>,
}

impl Store {
    pub fn new(root: impl Into<PathBuf>) -> Result<Self> {
        let root = root.into();
        std::fs::create_dir_all(&root)?;
        Ok(Self { root, conns: Mutex::new(HashMap::new()) })
    }

    // ---------- 分片定位 ----------

    fn open(&self, path: PathBuf, ddl: &str) -> Result<Db> {
        let mut map = self.conns.lock().unwrap();
        if let Some(c) = map.get(&path) {
            return Ok(c.clone());
        }
        if let Some(p) = path.parent() {
            std::fs::create_dir_all(p)?;
        }
        let conn = Connection::open(&path)?;
        conn.execute_batch("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;")?;
        conn.execute_batch(ddl)?;
        let db = Arc::new(Mutex::new(conn));
        map.insert(path, db.clone());
        Ok(db)
    }

    fn system(&self) -> Result<Db> {
        self.open(self.root.join("system.db"), SYSTEM_DDL)
    }

    fn user_dir(&self, uid: &str) -> Result<PathBuf> {
        if uid.is_empty() || !uid.chars().all(|c| c.is_ascii_alphanumeric()) {
            bail!("无效的用户 id");
        }
        Ok(self.root.join("users").join(uid))
    }

    /// 用户目录下的相对路径转绝对路径，拒绝跳出用户目录。
    pub fn user_path(&self, uid: &str, rel: &str) -> Result<PathBuf> {
        if rel.is_empty() || rel.starts_with('/') || rel.split('/').any(|p| p == "..") {
            bail!("无效的路径");
        }
        Ok(self.user_dir(uid)?.join(rel))
    }

    fn meta(&self, uid: &str) -> Result<Db> {
        self.open(self.user_dir(uid)?.join("meta.db"), META_DDL)
    }

    fn derived(&self, uid: &str) -> Result<Db> {
        self.open(self.user_dir(uid)?.join("derived.db"), DERIVED_DDL)
    }

    /// 写入用：按年份打开分片，不存在就建。
    fn raw(&self, uid: &str, year: i32) -> Result<Db> {
        self.open(self.user_dir(uid)?.join("raw").join(format!("{year}.db")), RAW_DDL)
    }

    /// 读取用：分片不存在返回 None，避免为不存在的 id 建空分片。
    fn raw_of(&self, uid: &str, id: &str) -> Result<Option<Db>> {
        let year = id_year(id)?;
        let path = self.user_dir(uid)?.join("raw").join(format!("{year}.db"));
        if !path.exists() {
            return Ok(None);
        }
        Ok(Some(self.raw(uid, year)?))
    }

    /// 已有的年份分片，新的在前。
    pub fn raw_years(&self, uid: &str) -> Result<Vec<i32>> {
        let dir = self.user_dir(uid)?.join("raw");
        let mut years: Vec<i32> = vec![];
        if dir.exists() {
            for f in std::fs::read_dir(dir)? {
                let p = f?.path();
                if p.extension().and_then(|e| e.to_str()) == Some("db") {
                    if let Some(y) = p.file_stem().and_then(|s| s.to_str()).and_then(|s| s.parse().ok()) {
                        years.push(y);
                    }
                }
            }
        }
        years.sort_unstable_by(|a, b| b.cmp(a));
        Ok(years)
    }

    // ---------- 用户和题库 ----------

    /// 个人使用阶段只有一个用户：没有就建，有就返回第一个。
    pub fn ensure_user(&self, name: &str) -> Result<String> {
        let db = self.system()?;
        if let Some(u) = query(&db, "SELECT id FROM users ORDER BY created_at LIMIT 1", [])?.first() {
            return Ok(u["id"].as_str().unwrap_or_default().to_string());
        }
        let id = new_id();
        exec(&db, "INSERT INTO users(id,name,created_at) VALUES(?1,?2,?3)", params![id, name, now()])?;
        // 自己部署、自己使用，文字采集默认开启并留下记录；语音相关的两项默认关闭，需要本人手动打开。
        self.set_consent(&id, "text_collection", true)?;
        Ok(id)
    }

    /// 从题库 Markdown 的表格行导入题目（文档是唯一来源，改文档后重启即更新）。
    pub fn seed_questions(&self, md: &Path) -> Result<usize> {
        let text = std::fs::read_to_string(md).map_err(|e| anyhow!("读取题库 {} 失败: {e}", md.display()))?;
        let db = self.system()?;
        let c = db.lock().unwrap();
        let mut n = 0;
        for line in text.lines() {
            let cells: Vec<&str> = line.split('|').map(|s| s.trim()).collect();
            if cells.len() < 5 {
                continue;
            }
            let id = cells[1];
            let b = id.as_bytes();
            if b.len() != 3 || !b[0].is_ascii_uppercase() || !b[1].is_ascii_digit() || !b[2].is_ascii_digit() {
                continue;
            }
            let kind = cells[2].split_whitespace().next().unwrap_or("");
            let voice = cells[2].split_whitespace().any(|k| k == "声");
            n += c.execute(
                "INSERT INTO questions(id,dimension,kind,voice,text) VALUES(?1,?2,?3,?4,?5)
                 ON CONFLICT(id) DO UPDATE SET kind=excluded.kind, voice=excluded.voice, text=excluded.text",
                params![id, &id[..1], kind, voice, cells[3]],
            )?;
        }
        Ok(n)
    }

    pub fn questions(&self) -> Result<Vec<Value>> {
        query(&self.system()?, "SELECT * FROM questions ORDER BY id", [])
    }

    pub fn get_question(&self, id: &str) -> Result<Option<Value>> {
        Ok(query(&self.system()?, "SELECT * FROM questions WHERE id=?1", params![id])?.into_iter().next())
    }

    /// 选下一题：没答过的题里，先出答得最少的维度；全答过了就重测最久没答的。
    pub fn next_question(&self, uid: &str) -> Result<Option<Value>> {
        let qs = self.questions()?;
        let logs = query(
            &self.meta(uid)?,
            "SELECT question_id, COUNT(*) AS n, MAX(created_at) AS last FROM question_log GROUP BY question_id",
            [],
        )?;
        let mut last: HashMap<String, String> = HashMap::new();
        let mut dim_n: HashMap<String, i64> = HashMap::new();
        for l in &logs {
            let qid = l["question_id"].as_str().unwrap_or_default().to_string();
            *dim_n.entry(qid.chars().take(1).collect()).or_default() += l["n"].as_i64().unwrap_or(0);
            last.insert(qid, l["last"].as_str().unwrap_or_default().to_string());
        }
        let sid = |q: &Value| q["id"].as_str().unwrap_or_default().to_string();
        let fresh = qs
            .iter()
            .filter(|q| !last.contains_key(&sid(q)))
            .min_by_key(|q| (dim_n.get(q["dimension"].as_str().unwrap_or("")).copied().unwrap_or(0), sid(q)));
        if let Some(q) = fresh {
            let mut q = q.clone();
            q["retest"] = json!(false);
            return Ok(Some(q));
        }
        let oldest = qs.iter().min_by_key(|q| last.get(&sid(q)).cloned().unwrap_or_default());
        Ok(oldest.map(|q| {
            let mut q = q.clone();
            q["retest"] = json!(true);
            q
        }))
    }

    pub fn log_question(&self, uid: &str, qid: &str, entry_id: &str, skipped: bool) -> Result<()> {
        exec(
            &self.meta(uid)?,
            "INSERT INTO question_log(id,question_id,entry_id,skipped,created_at) VALUES(?1,?2,?3,?4,?5)",
            params![new_id(), qid, entry_id, skipped, now()],
        )?;
        Ok(())
    }

    // ---------- 同意记录 ----------

    pub fn set_consent(&self, uid: &str, item: &str, granted: bool) -> Result<()> {
        if !CONSENT_ITEMS.contains(&item) {
            bail!("未知的同意项: {item}");
        }
        exec(
            &self.meta(uid)?,
            "INSERT INTO consents(id,item,granted,created_at) VALUES(?1,?2,?3,?4)",
            params![new_id(), item, granted, now()],
        )?;
        Ok(())
    }

    pub fn consents(&self, uid: &str) -> Result<Value> {
        let rows = query(
            &self.meta(uid)?,
            "SELECT item, granted FROM consents c WHERE id=(SELECT MAX(id) FROM consents WHERE item=c.item)",
            [],
        )?;
        let mut m = Map::new();
        for item in CONSENT_ITEMS {
            m.insert(item.to_string(), json!(false));
        }
        for r in rows {
            if let Some(k) = r["item"].as_str() {
                m.insert(k.to_string(), json!(r["granted"].as_i64() == Some(1)));
            }
        }
        Ok(Value::Object(m))
    }

    pub fn consent(&self, uid: &str, item: &str) -> Result<bool> {
        Ok(self.consents(uid)?[item].as_bool().unwrap_or(false))
    }

    // ---------- 原始层 ----------

    pub fn insert_entry(&self, uid: &str, e: &NewEntry) -> Result<String> {
        let id = new_id();
        let db = self.raw(uid, id_year(&id)?)?;
        exec(
            &db,
            "INSERT INTO entries(id,created_at,mode,role,session_id,question_id,prompt_text,said_text,thought_text,
               input_type,audio_ids,skipped,model,app_version)
             VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14)",
            params![
                id, now(), e.mode, e.role, e.session_id, e.question_id, e.prompt_text, e.said_text, e.thought_text,
                e.input_type, serde_json::to_string(e.audio_ids)?, e.skipped, e.model, APP_VERSION
            ],
        )?;
        Ok(id)
    }

    pub fn get_entry(&self, uid: &str, id: &str) -> Result<Option<Value>> {
        let Some(db) = self.raw_of(uid, id)? else { return Ok(None) };
        Ok(query(&db, "SELECT * FROM entries WHERE id=?1", params![id])?.into_iter().next())
    }

    /// 一次树洞对话的全部消息，按时间正序。对话可能跨年，所以查起始年和下一年两个分片。
    pub fn session_entries(&self, uid: &str, session_id: &str) -> Result<Vec<Value>> {
        let y = id_year(session_id)?;
        let mut out = vec![];
        for year in [y, y + 1] {
            if self.raw_years(uid)?.contains(&year) {
                out.extend(query(
                    &self.raw(uid, year)?,
                    "SELECT * FROM entries WHERE session_id=?1 ORDER BY id",
                    params![session_id],
                )?);
            }
        }
        Ok(out)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn save_audio(
        &self,
        uid: &str,
        data: &[u8],
        ext: &str,
        mime: &str,
        duration_ms: Option<i64>,
        sample_rate: Option<i64>,
        channels: Option<i64>,
        device: Option<&str>,
    ) -> Result<String> {
        let id = new_id();
        let t = id_time(&id)?;
        let rel = format!("audio/{}/{:02}/{}.{}", t.year(), t.month(), id, ext);
        let abs = self.user_path(uid, &rel)?;
        std::fs::create_dir_all(abs.parent().unwrap())?;
        std::fs::write(&abs, data)?;
        exec(
            &self.raw(uid, t.year())?,
            "INSERT INTO audio(id,created_at,path,mime,bytes,duration_ms,sample_rate,channels,device)
             VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9)",
            params![id, now(), rel, mime, data.len() as i64, duration_ms, sample_rate, channels, device],
        )?;
        Ok(id)
    }

    pub fn get_audio(&self, uid: &str, id: &str) -> Result<Option<Value>> {
        let Some(db) = self.raw_of(uid, id)? else { return Ok(None) };
        Ok(query(&db, "SELECT * FROM audio WHERE id=?1", params![id])?.into_iter().next())
    }

    pub fn attach_audio(&self, uid: &str, audio_id: &str, entry_id: &str, group: Option<&str>) -> Result<()> {
        if let Some(db) = self.raw_of(uid, audio_id)? {
            exec(&db, "UPDATE audio SET entry_id=?2, variant_group_id=?3 WHERE id=?1", params![audio_id, entry_id, group])?;
        }
        Ok(())
    }

    pub fn set_transcript(&self, uid: &str, audio_id: &str, text: &str, model: &str) -> Result<()> {
        if let Some(db) = self.raw_of(uid, audio_id)? {
            exec(&db, "UPDATE audio SET transcript=?2, asr_model=?3 WHERE id=?1", params![audio_id, text, model])?;
        }
        Ok(())
    }

    /// 标注只追加：AI 预填和用户确认各存一条，都保留。
    pub fn add_label(&self, uid: &str, audio_id: &str, source: &str, confirmed: bool, label: &Value, model: Option<&str>) -> Result<String> {
        let db = self.raw_of(uid, audio_id)?.ok_or_else(|| anyhow!("音频不存在"))?;
        let id = new_id();
        exec(
            &db,
            "INSERT INTO voice_labels(id,created_at,audio_id,source,confirmed,label,model) VALUES(?1,?2,?3,?4,?5,?6,?7)",
            params![id, now(), audio_id, source, confirmed, serde_json::to_string(label)?, model],
        )?;
        Ok(id)
    }

    pub fn labels(&self, uid: &str, audio_id: &str) -> Result<Vec<Value>> {
        let Some(db) = self.raw_of(uid, audio_id)? else { return Ok(vec![]) };
        query(&db, "SELECT * FROM voice_labels WHERE audio_id=?1 ORDER BY id", params![audio_id])
    }

    fn expand_audio(&self, uid: &str, e: &mut Value) -> Result<()> {
        let mut audios = vec![];
        for id in e["audio_ids"].as_array().cloned().unwrap_or_default() {
            if let Some(id) = id.as_str() {
                if let Some(mut a) = self.get_audio(uid, id)? {
                    a["labels"] = json!(self.labels(uid, id)?);
                    audios.push(a);
                }
            }
        }
        e["audios"] = json!(audios);
        Ok(())
    }

    /// 时间线：跨年份分片，从新到旧取 limit 条；before 是上一页最后一条的 id。
    pub fn timeline(&self, uid: &str, before: Option<&str>, limit: usize) -> Result<Vec<Value>> {
        let mut out: Vec<Value> = vec![];
        for y in self.raw_years(uid)? {
            if out.len() >= limit {
                break;
            }
            let db = self.raw(uid, y)?;
            let rest = (limit - out.len()) as i64;
            out.extend(match before {
                Some(b) => query(&db, "SELECT * FROM entries WHERE id < ?1 ORDER BY id DESC LIMIT ?2", params![b, rest])?,
                None => query(&db, "SELECT * FROM entries ORDER BY id DESC LIMIT ?1", params![rest])?,
            });
        }
        for e in out.iter_mut() {
            self.expand_audio(uid, e)?;
        }
        Ok(out)
    }

    /// 用户删除一条记录：连同它的音频文件、标注和提取结果一起彻底删除。
    pub fn delete_entry(&self, uid: &str, id: &str) -> Result<bool> {
        let Some(e) = self.get_entry(uid, id)? else { return Ok(false) };
        for a in e["audio_ids"].as_array().cloned().unwrap_or_default() {
            let Some(aid) = a.as_str() else { continue };
            if let Some(au) = self.get_audio(uid, aid)? {
                if let Some(rel) = au["path"].as_str() {
                    let p = self.user_path(uid, rel)?;
                    if p.exists() {
                        std::fs::remove_file(p)?;
                    }
                }
            }
            if let Some(db) = self.raw_of(uid, aid)? {
                exec(&db, "DELETE FROM voice_labels WHERE audio_id=?1", params![aid])?;
                exec(&db, "DELETE FROM audio WHERE id=?1", params![aid])?;
            }
        }
        if let Some(db) = self.raw_of(uid, id)? {
            exec(&db, "DELETE FROM entries WHERE id=?1", params![id])?;
        }
        let d = self.derived(uid)?;
        exec(&d, "DELETE FROM tags WHERE entry_id=?1", params![id])?;
        exec(&d, "DELETE FROM jobs WHERE entry_id=?1", params![id])?;
        Ok(true)
    }

    // ---------- 提取层 ----------

    pub fn get_episode(&self, uid: &str, session_id: &str) -> Result<Option<Value>> {
        Ok(query(&self.derived(uid)?, "SELECT * FROM episodes WHERE session_id=?1", params![session_id])?.into_iter().next())
    }

    pub fn upsert_episode(&self, uid: &str, session_id: &str, data: &Value, model: &str) -> Result<()> {
        exec(
            &self.derived(uid)?,
            "INSERT INTO episodes(session_id,updated_at,data,model) VALUES(?1,?2,?3,?4)
             ON CONFLICT(session_id) DO UPDATE SET updated_at=excluded.updated_at, data=excluded.data, model=excluded.model",
            params![session_id, now(), serde_json::to_string(data)?, model],
        )?;
        Ok(())
    }

    pub fn upsert_tags(&self, uid: &str, entry_id: &str, data: &Value, model: &str) -> Result<()> {
        exec(
            &self.derived(uid)?,
            "INSERT INTO tags(entry_id,updated_at,data,model) VALUES(?1,?2,?3,?4)
             ON CONFLICT(entry_id) DO UPDATE SET updated_at=excluded.updated_at, data=excluded.data, model=excluded.model",
            params![entry_id, now(), serde_json::to_string(data)?, model],
        )?;
        Ok(())
    }

    /// people 是 [{name, relation}] 数组。
    pub fn touch_people(&self, uid: &str, people: &Value) -> Result<()> {
        let db = self.derived(uid)?;
        for p in people.as_array().cloned().unwrap_or_default() {
            let Some(name) = p["name"].as_str().map(str::trim).filter(|s| !s.is_empty()) else { continue };
            exec(
                &db,
                "INSERT INTO people(name,relation,first_seen,last_seen) VALUES(?1,?2,?3,?3)
                 ON CONFLICT(name) DO UPDATE SET last_seen=excluded.last_seen, mentions=mentions+1,
                   relation=COALESCE(excluded.relation, relation)",
                params![name, p["relation"].as_str(), now()],
            )?;
        }
        Ok(())
    }

    pub fn set_job(&self, uid: &str, entry_id: &str, status: &str, error: Option<&str>) -> Result<()> {
        exec(
            &self.derived(uid)?,
            "INSERT INTO jobs(entry_id,status,error,updated_at) VALUES(?1,?2,?3,?4)
             ON CONFLICT(entry_id) DO UPDATE SET status=excluded.status, error=excluded.error, updated_at=excluded.updated_at",
            params![entry_id, status, error, now()],
        )?;
        Ok(())
    }

    pub fn open_jobs(&self, uid: &str) -> Result<Vec<Value>> {
        query(&self.derived(uid)?, "SELECT * FROM jobs WHERE status!='done' ORDER BY entry_id", [])
    }

    // ---------- 统计和导出 ----------

    fn all_raw(&self, uid: &str, sql: &str) -> Result<Vec<Value>> {
        let mut out = vec![];
        let mut years = self.raw_years(uid)?;
        years.reverse();
        for y in years {
            out.extend(query(&self.raw(uid, y)?, sql, [])?);
        }
        Ok(out)
    }

    pub fn stats(&self, uid: &str) -> Result<Value> {
        let entries = self.all_raw(uid, "SELECT mode, question_id, skipped FROM entries WHERE role='user'")?;
        let mut by_mode: HashMap<String, i64> = HashMap::new();
        let mut by_dim: HashMap<String, i64> = HashMap::new();
        for e in &entries {
            *by_mode.entry(e["mode"].as_str().unwrap_or("").to_string()).or_default() += 1;
            if let (Some(q), Some(0)) = (e["question_id"].as_str(), e["skipped"].as_i64()) {
                *by_dim.entry(q.chars().take(1).collect()).or_default() += 1;
            }
        }
        let audios = self.all_raw(uid, "SELECT id, duration_ms, bytes FROM audio")?;
        let labels = self.all_raw(uid, "SELECT audio_id, source, label FROM voice_labels ORDER BY id")?;
        // 每段音频取一条标注：用户标的优先，其次 AI 的；同来源取最新。
        let mut pick: HashMap<String, (bool, Value)> = HashMap::new();
        for l in labels {
            let aid = l["audio_id"].as_str().unwrap_or("").to_string();
            let user = l["source"].as_str() == Some("user");
            if user || !pick.get(&aid).map(|p| p.0).unwrap_or(false) {
                pick.insert(aid, (user, l["label"].clone()));
            }
        }
        let mut cover: HashMap<(String, String), (i64, i64)> = HashMap::new();
        let (mut total_ms, mut total_bytes, mut labeled) = (0i64, 0i64, 0i64);
        for a in &audios {
            let ms = a["duration_ms"].as_i64().unwrap_or(0);
            total_ms += ms;
            total_bytes += a["bytes"].as_i64().unwrap_or(0);
            let Some((_, label)) = pick.get(a["id"].as_str().unwrap_or("")) else { continue };
            labeled += 1;
            let who = label["addressee"].as_str().unwrap_or("未标").to_string();
            for m in label["mood"].as_array().cloned().unwrap_or_default() {
                if let Some(m) = m.as_str() {
                    let c = cover.entry((m.to_string(), who.clone())).or_default();
                    c.0 += 1;
                    c.1 += ms;
                }
            }
        }
        let coverage: Vec<Value> = cover
            .into_iter()
            .map(|((mood, addressee), (clips, ms))| json!({"mood": mood, "addressee": addressee, "clips": clips, "ms": ms}))
            .collect();
        let d = self.derived(uid)?;
        let mut shards = vec![];
        for y in self.raw_years(uid)? {
            let p = self.user_dir(uid)?.join("raw").join(format!("{y}.db"));
            shards.push(json!({"year": y, "bytes": std::fs::metadata(&p).map(|m| m.len()).unwrap_or(0)}));
        }
        Ok(json!({
            "entries": entries.len(),
            "by_mode": by_mode,
            "by_dimension": by_dim,
            "audio": {"clips": audios.len(), "ms": total_ms, "bytes": total_bytes, "labeled": labeled},
            "coverage": coverage,
            "people": query(&d, "SELECT * FROM people ORDER BY mentions DESC LIMIT 50", [])?,
            "episodes": query(&d, "SELECT COUNT(*) AS n FROM episodes", [])?[0]["n"],
            "open_jobs": self.open_jobs(uid)?.len(),
            "shards": shards,
        }))
    }

    /// 导出全部数据为一个压缩包：纯文本 JSONL 加音频原件，不依赖本程序就能读。
    pub fn export(&self, uid: &str) -> Result<PathBuf> {
        let dir = self.user_dir(uid)?.join("exports");
        if dir.exists() {
            std::fs::remove_dir_all(&dir)?;
        }
        std::fs::create_dir_all(&dir)?;
        let path = dir.join(format!("imprint-export-{}.zip", Utc::now().format("%Y%m%d-%H%M%S")));
        let mut z = zip::ZipWriter::new(std::fs::File::create(&path)?);
        let text = zip::write::FileOptions::default().compression_method(zip::CompressionMethod::Deflated).large_file(true);
        let stored = zip::write::FileOptions::default().compression_method(zip::CompressionMethod::Stored).large_file(true);

        let audio = self.all_raw(uid, "SELECT * FROM audio ORDER BY id")?;
        let d = self.derived(uid)?;
        let m = self.meta(uid)?;
        let files: Vec<(&str, Vec<Value>)> = vec![
            ("entries.jsonl", self.all_raw(uid, "SELECT * FROM entries ORDER BY id")?),
            ("audio.jsonl", audio.clone()),
            ("voice_labels.jsonl", self.all_raw(uid, "SELECT * FROM voice_labels ORDER BY id")?),
            ("episodes.jsonl", query(&d, "SELECT * FROM episodes ORDER BY session_id", [])?),
            ("tags.jsonl", query(&d, "SELECT * FROM tags ORDER BY entry_id", [])?),
            ("people.jsonl", query(&d, "SELECT * FROM people ORDER BY name", [])?),
            ("consents.jsonl", query(&m, "SELECT * FROM consents ORDER BY id", [])?),
            ("question_log.jsonl", query(&m, "SELECT * FROM question_log ORDER BY id", [])?),
            ("questions.jsonl", self.questions()?),
        ];
        let mut counts = Map::new();
        for (name, rows) in &files {
            z.start_file(*name, text)?;
            for r in rows {
                z.write_all(serde_json::to_string(r)?.as_bytes())?;
                z.write_all(b"\n")?;
            }
            counts.insert(name.to_string(), json!(rows.len()));
        }
        let mut missing = vec![];
        for a in &audio {
            let Some(rel) = a["path"].as_str() else { continue };
            let p = self.user_path(uid, rel)?;
            if !p.exists() {
                missing.push(rel.to_string());
                continue;
            }
            z.start_file(rel, stored)?;
            std::io::copy(&mut std::fs::File::open(p)?, &mut z)?;
        }
        z.start_file("manifest.json", text)?;
        let manifest = json!({"format_version": 1, "exported_at": now(), "app_version": APP_VERSION,
            "counts": counts, "missing_audio_files": missing});
        z.write_all(serde_json::to_string_pretty(&manifest)?.as_bytes())?;
        z.start_file("README.md", text)?;
        z.write_all(EXPORT_README.as_bytes())?;
        z.finish()?;
        Ok(path)
    }
}

const EXPORT_README: &str = "# 数字印记导出包

每个 .jsonl 文件一行一条 JSON 记录。所有 id 是 ULID，按字典序即时间序。

- entries.jsonl      原始记录。role=user 是本人说的，role=assistant 是 AI 的回复。
                     said_text 是说出口的话，thought_text 是心里想的，prompt_text 是当时的题目。
                     mode: treehole 树洞 / daily 每日一问 / dubbing 文字配音 / variant 同句多版本。
- audio.jsonl        音频元数据，path 指向本包内的音频原件，transcript 是转写。
- voice_labels.jsonl 语音标注。source=ai 是模型预填，source=user 是本人确认或填写。
                     label 内含 mood 心情、intensity 强度、addressee 对象、context 场合、
                     delivery 说话方式、authenticity（live 当场真实 / reenact 事后重现 / acted 演绎）。
- episodes.jsonl     从树洞对话里提取的一件事：发生了什么、说了什么、心情、心里想法。模型生成，可重算。
- tags.jsonl         每条记录的分类标签。模型生成，可重算。
- people.jsonl       提到过的人。
- consents.jsonl     同意开关的变更历史。
- question_log.jsonl 答题和跳过记录。
- questions.jsonl    题库。
- audio/             音频原件，未做降噪等处理。
";
