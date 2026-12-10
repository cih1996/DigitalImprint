//! 模型适配层。对话和分类走 OpenAI 兼容的 chat/completions 接口（默认指向 DeepSeek），
//! 语音转文字走 OpenAI 兼容的 audio/transcriptions 接口。换服务商只改环境变量。

use anyhow::{anyhow, bail, Result};
use serde_json::{json, Value};
use std::time::Duration;

fn env(key: &str) -> Option<String> {
    std::env::var(key).ok().map(|s| s.trim().to_string()).filter(|s| !s.is_empty())
}

pub struct Llm {
    http: reqwest::Client,
    base: String,
    key: String,
    pub model: String,
}

impl Llm {
    pub fn from_env() -> Option<Self> {
        let key = env("DEEPSEEK_API_KEY")?;
        Some(Self {
            http: reqwest::Client::builder().timeout(Duration::from_secs(90)).build().ok()?,
            base: env("DEEPSEEK_BASE_URL").unwrap_or_else(|| "https://api.deepseek.com".into()),
            key,
            model: env("DEEPSEEK_MODEL").unwrap_or_else(|| "deepseek-chat".into()),
        })
    }

    /// 发一轮对话，要求模型返回一个 JSON 对象。
    pub async fn chat_json(&self, system: &str, mut messages: Vec<Value>) -> Result<Value> {
        messages.insert(0, json!({"role": "system", "content": system}));
        let res = self
            .http
            .post(format!("{}/chat/completions", self.base.trim_end_matches('/')))
            .bearer_auth(&self.key)
            .json(&json!({
                "model": self.model,
                "messages": messages,
                "response_format": {"type": "json_object"},
            }))
            .send()
            .await?;
        let status = res.status();
        let body = res.text().await?;
        if !status.is_success() {
            bail!("模型接口返回 {status}: {}", body.chars().take(300).collect::<String>());
        }
        let v: Value = serde_json::from_str(&body)?;
        let content = v["choices"][0]["message"]["content"].as_str().ok_or_else(|| anyhow!("模型返回里没有内容"))?;
        let out: Value = serde_json::from_str(content).map_err(|e| anyhow!("模型返回的不是合法 JSON: {e}"))?;
        if !out.is_object() {
            bail!("模型返回的不是 JSON 对象");
        }
        Ok(out)
    }
}

pub struct Asr {
    http: reqwest::Client,
    base: String,
    key: String,
    pub model: String,
}

impl Asr {
    pub fn from_env() -> Option<Self> {
        Some(Self {
            base: env("ASR_BASE_URL")?,
            key: env("ASR_API_KEY")?,
            model: env("ASR_MODEL")?,
            http: reqwest::Client::builder().timeout(Duration::from_secs(300)).build().ok()?,
        })
    }

    pub async fn transcribe(&self, data: Vec<u8>, filename: String, mime: &str) -> Result<String> {
        let part = reqwest::multipart::Part::bytes(data).file_name(filename).mime_str(mime)?;
        let form = reqwest::multipart::Form::new().text("model", self.model.clone()).part("file", part);
        let res = self
            .http
            .post(format!("{}/audio/transcriptions", self.base.trim_end_matches('/')))
            .bearer_auth(&self.key)
            .multipart(form)
            .send()
            .await?;
        let status = res.status();
        let body = res.text().await?;
        if !status.is_success() {
            bail!("语音转文字接口返回 {status}: {}", body.chars().take(300).collect::<String>());
        }
        let v: Value = serde_json::from_str(&body)?;
        Ok(v["text"].as_str().ok_or_else(|| anyhow!("转写结果里没有 text"))?.trim().to_string())
    }
}

const LABEL_SPEC: &str = r#""label": {"mood": ["从这些里选一到两个：开心、兴奋、平静、无奈、不耐烦、生气、委屈、焦虑、难过、疲惫、尴尬"], "intensity": 1到5的整数, "addressee": "这话是对谁说的：自言自语、伴侣、父母、孩子、朋友、同事、上司、客户、陌生人 之一", "context": "闲聊、吐槽、争执、安慰人、求人、拒绝、汇报、开玩笑、撒娇、训人 之一"}"#;

const EPISODE_SPEC: &str = r#""episode": {"what_happened": "发生了什么", "what_i_said": "用户当时说了什么、做了什么，尽量保留原话", "feeling": "当时的心情", "inner_thought": "心里其实怎么想", "people": [{"name": "称呼", "relation": "和用户的关系"}], "setting": "场合", "missing": ["还没说到的要素，取值为 what_happened、what_i_said、feeling、inner_thought"]}"#;

pub fn treehole_prompt(followups: i64) -> String {
    format!(
        r#"你是"树洞"，用户的一个只负责倾听的朋友。用户会来讲今天遇到的事、吐槽、发泄。

怎么回应：
1. 先接住情绪。不评判，不说教，不讲大道理。用户没开口要建议，就不给建议。
2. 像朋友聊天一样说话：口语，简短，一到三句，不用书面语，不用列表，不用"首先其次"。
3. 用用户所用的语言回复。

同时你要在后台整理这件事的四个要素：发生了什么、用户当时说了什么或做了什么、当时的心情、心里其实怎么想。
- 要素只能来自用户说过的话。用户没说的填 null，不要推测，不要编。
- 如果还有要素没说到，并且已补问次数小于 2，就在回复的最后顺口问一句，一次只问一个，口气要像朋友好奇，不要像做调查。例如"他原话怎么说的？""那你当时怎么回的？"
- 已补问次数达到 2，或者用户明显不想多说，就不要再问，只回应情绪。
- 本次对话已补问次数：{followups}。

安全：如果用户流露出想伤害自己或伤害别人的意思，把 crisis 设为 true，这时不要补问、不要采集，只表达关心，并建议他联系身边信得过的人或当地的紧急求助热线。

只输出一个 JSON 对象，不要输出别的：
{{"reply": "你对用户说的话", "asked_followup": 这次回复里有没有补问（布尔值）, {EPISODE_SPEC}, {LABEL_SPEC}, "crisis": 布尔值}}
其中 label 描述的是用户最新这条消息的语气。"#
    )
}

pub fn extract_prompt() -> String {
    format!(
        r#"下面是用户在"树洞"里的一段倾诉（可能夹有 AI 的回应）。请整理这件事的要素。
要素只能来自用户说过的话。用户没说的填 null，不要推测，不要编。
只输出一个 JSON 对象：
{{{EPISODE_SPEC}, "crisis": 用户是否流露出伤害自己或别人的意思（布尔值）}}"#
    )
}

pub fn classify_prompt() -> String {
    format!(
        r#"下面是用户对一道人格采集题目的回答，包含"说出口的话"和"心里想的"。请做分类，不要评价用户。
只输出一个 JSON 对象：
{{"dimensions": ["涉及的维度，从 表达习惯、对象差异、内外落差、决策、情绪、价值观、经历、当前状态 里选"], "emotions": ["回答里体现的情绪"], "topics": ["主题词，最多三个"], "people": [{{"name": "称呼", "relation": "和用户的关系"}}], "phrases": ["用户原话里出现的、像是个人习惯的口头禅或语气词，必须是原文里有的，没有就空数组"], "gap": "说出口的和心里想的差别在哪，一句话；两者一致或缺少其一则为 null", {LABEL_SPEC}}}
其中 label 描述的是用户"说出口的话"的语气。"#
    )
}
