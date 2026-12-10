'use strict';

// =============== 基础 ===============

const $ = (id) => document.getElementById(id);
const chat = $('chat');
let token = localStorage.getItem('di_token') || '';
let status = { consents: {}, llm: null, asr: null };

function h(tag, attrs, ...kids) {
  const el = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs || {})) {
    if (k === 'class') el.className = v;
    else if (k === 'html') el.innerHTML = v;
    else if (k.startsWith('on')) el.addEventListener(k.slice(2), v);
    else if (v === true) el.setAttribute(k, '');
    else if (v !== false && v != null) el.setAttribute(k, v);
  }
  for (const kid of kids.flat()) if (kid != null && kid !== false) el.append(kid.nodeType ? kid : String(kid));
  return el;
}

function toast(msg, ms = 2200) {
  const t = $('toast');
  t.textContent = msg;
  t.hidden = false;
  clearTimeout(toast.timer);
  toast.timer = setTimeout(() => { t.hidden = true; }, ms);
}

async function api(path, opts = {}) {
  const headers = {};
  if (token) headers.Authorization = 'Bearer ' + token;
  let body = opts.body;
  if (body && !(body instanceof Blob)) { body = JSON.stringify(body); headers['Content-Type'] = 'application/json'; }
  const res = await fetch('/api' + path, { method: opts.method || 'GET', headers, body });
  if (res.status === 401) {
    const t = prompt('请输入访问口令');
    if (!t) throw new Error('需要访问口令');
    token = t.trim();
    localStorage.setItem('di_token', token);
    return api(path, opts);
  }
  const data = await res.json().catch(() => ({}));
  if (!res.ok) throw new Error(data.error || '请求失败 ' + res.status);
  return data;
}
const withToken = (url) => (token ? url + (url.includes('?') ? '&' : '?') + 'token=' + encodeURIComponent(token) : url);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const pick = (arr) => arr[Math.floor(Math.random() * arr.length)];

const ICON = {
  voice: '<svg viewBox="0 0 28 28" fill="none" stroke="#191919" stroke-width="1.6"><circle cx="14" cy="14" r="12"/><path d="M11 10.5a5 5 0 0 1 0 7M14.5 8a8.5 8.5 0 0 1 0 12" stroke-linecap="round"/><circle cx="8.5" cy="14" r="1" fill="#191919"/></svg>',
  keyboard: '<svg viewBox="0 0 28 28" fill="none" stroke="#191919" stroke-width="1.6"><circle cx="14" cy="14" r="12"/><rect x="7.5" y="10" width="13" height="8.5" rx="1.5"/><path d="M10 13h.01M12.7 13h.01M15.3 13h.01M18 13h.01M11 16h6" stroke-linecap="round" stroke-width="1.8"/></svg>',
  plus: '<svg viewBox="0 0 28 28" fill="none" stroke="#191919" stroke-width="1.6"><circle cx="14" cy="14" r="12"/><path d="M14 8.5v11M8.5 14h11" stroke-linecap="round"/></svg>',
  wave: '<svg class="voice-ico" viewBox="0 0 18 18" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round"><path d="M6 6.5a3.5 3.5 0 0 1 0 5M9 4a7 7 0 0 1 0 10M12 1.8a10 10 0 0 1 0 14.4"/><circle cx="3" cy="9" r=".9" fill="currentColor"/></svg>',
  q: '<svg viewBox="0 0 28 28" fill="none" stroke="#07c160" stroke-width="1.8" stroke-linecap="round"><circle cx="14" cy="14" r="11"/><path d="M11 11a3 3 0 1 1 4.2 2.8c-.8.4-1.2 1-1.2 1.9v.5"/><circle cx="14" cy="19.6" r=".6" fill="#07c160"/></svg>',
  heart: '<svg viewBox="0 0 28 28" fill="none" stroke="#7a62d6" stroke-width="1.8" stroke-linejoin="round"><path d="M14 22s-8-4.9-8-11a4.5 4.5 0 0 1 8-2.8A4.5 4.5 0 0 1 22 11c0 6.1-8 11-8 11z"/></svg>',
  dub: '<svg viewBox="0 0 28 28" fill="none" stroke="#e6873a" stroke-width="1.8" stroke-linecap="round"><rect x="10.5" y="4" width="7" height="12" rx="3.5"/><path d="M7 13a7 7 0 0 0 14 0M14 20v4"/></svg>',
  multi: '<svg viewBox="0 0 28 28" fill="none" stroke="#3a8ee6" stroke-width="1.8" stroke-linecap="round"><path d="M5 10h3M5 14h6M5 18h3M14 8v12M18 11v6M22 9v10"/></svg>',
  me: '<svg viewBox="0 0 28 28" fill="none" stroke="#5b8c7a" stroke-width="1.8" stroke-linecap="round"><path d="M6 22V12M11 22V6M16 22v-7M21 22v-11"/></svg>',
  lock: '<svg viewBox="0 0 28 28" fill="none" stroke="#666" stroke-width="1.8"><rect x="7" y="12.5" width="14" height="10" rx="2"/><path d="M10 12.5V9.5a4 4 0 0 1 8 0v3"/></svg>',
  down: '<svg viewBox="0 0 28 28" fill="none" stroke="#666" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M14 5v12M9 12.5l5 5 5-5M6 22h16"/></svg>',
  fresh: '<svg viewBox="0 0 28 28" fill="none" stroke="#666" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M21.5 11A8 8 0 0 0 7 9.5M6.5 17A8 8 0 0 0 21 18.5"/><path d="M7 5v4.5h4.5M21 23v-4.5h-4.5"/></svg>',
};

// =============== 消息渲染 ===============

let lastTime = 0;
function fmtTime(d) {
  const now = new Date();
  const hm = d.toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' });
  if (d.toDateString() === now.toDateString()) return hm;
  const y = new Date(now); y.setDate(now.getDate() - 1);
  if (d.toDateString() === y.toDateString()) return '昨天 ' + hm;
  return `${d.getMonth() + 1}月${d.getDate()}日 ${hm}`;
}
function timeSep(into, t) {
  if (t - into._last > 5 * 60 * 1000 || !into._last) into.append(h('div', { class: 'time' }, fmtTime(new Date(t))));
  into._last = t;
}
function nearBottom() { return chat.scrollHeight - chat.scrollTop - chat.clientHeight < 160; }
function toBottom() { requestAnimationFrame(() => { chat.scrollTop = chat.scrollHeight; }); }

function row(who, content, into = chat, t = Date.now()) {
  timeSep(into, t);
  const el = h('div', { class: 'msg ' + who }, h('div', { class: 'avatar ' + who }, who === 'ai' ? '印' : '我'), h('div', { class: 'stack' }, content));
  into.append(el);
  if (into === chat) toBottom();
  return el;
}
function sys(text, into = chat) {
  const el = h('div', { class: 'sys' }, h('span', {}, text));
  into.append(el);
  if (into === chat) toBottom();
  return el;
}
/** AI 说一句话，可带快捷回复。 */
function ai(text, chips, opts = {}) {
  const kids = [h('div', { class: 'bubble' }, text)];
  if (chips) kids.push(chipRow(chips));
  return row('ai', kids, opts.into, opts.t);
}
function aiCard(card, chips, opts = {}) {
  return row('ai', [card, chips ? chipRow(chips) : null], opts.into, opts.t);
}
/** 快捷回复：点了就当作你发了这句话。对话往下走以后，旧的快捷回复全部收起，免得点到过期的选项。 */
function chipRow(chips) {
  const el = h('div', { class: 'chips' });
  for (const [text, fn] of chips) {
    el.append(h('button', { class: 'chip', onclick: () => { clearChips(); meText(text); fn(); } }, text));
  }
  return el;
}
function clearChips() { chat.querySelectorAll('.chips').forEach((c) => c.remove()); }
function meText(text, opts = {}) {
  const b = h('div', { class: 'bubble' + (opts.thought ? ' thought' : '') + (opts.pending ? ' pending' : '') }, text);
  const kids = opts.thought ? [h('div', { class: 'thought-tag' }, '心里话'), b] : [b];
  const el = row('me', kids, opts.into, opts.t);
  el.bubble = b;
  return el;
}
async function typing(ms = 700) {
  const el = row('ai', h('div', { class: 'bubble typing' }, '···'));
  await sleep(ms);
  el.remove();
}

// ---- 语音气泡 ----
const player = new Audio();
let playingEl = null;
player.onended = player.onpause = () => { if (playingEl) playingEl.classList.remove('playing'); playingEl = null; };

function meVoice(a, opts = {}) {
  const secs = Math.max(1, Math.round((a.duration_ms || 0) / 1000));
  const b = h('div', { class: 'bubble voice' + (opts.thought ? ' thought' : ''), style: `width:${Math.min(80 + secs * 6, 220)}px` },
    h('span', { html: ICON.wave }), h('span', {}, secs + '"'));
  b.onclick = () => {
    if (playingEl === b) { player.pause(); return; }
    player.src = withToken('/api/audio/' + a.id);
    player.play().catch((e) => toast('播放失败：' + e.message));
    if (playingEl) playingEl.classList.remove('playing');
    playingEl = b; b.classList.add('playing');
  };
  const trans = h('div', { class: 'transcript' });
  trans.hidden = !opts.transcript;
  trans.textContent = opts.transcript || '';
  const labs = h('div', { class: 'labels' });
  const el = row('me', [opts.thought ? h('div', { class: 'thought-tag' }, '心里话') : null, b, trans, labs], opts.into, opts.t);
  el.audioId = a.id;
  el.setTranscript = (t) => { trans.textContent = t; trans.hidden = !t; };
  el.setLabel = (label, source) => drawLabels(labs, a.id, label, source, opts.defaultAuth);
  const ls = a.labels || [];
  const best = ls.filter((l) => l.source === 'user').pop() || ls[ls.length - 1];
  el.setLabel(best ? best.label : null, best ? best.source : null);
  return el;
}

const AUTH_NAME = { live: '当场真实', reenact: '事后重现', acted: '演绎' };
function drawLabels(box, audioId, label, source, defaultAuth) {
  box.replaceChildren();
  const edit = () => openLabelSheet(audioId, Object.assign({ authenticity: defaultAuth || 'live' }, label || {}), (l) => drawLabels(box, audioId, l, 'user', defaultAuth));
  if (!label) {
    box.append(h('button', { class: 'lab-act', onclick: edit }, '标一下语气'));
    return;
  }
  const parts = [...(label.mood || []), label.intensity ? '强度' + label.intensity : null, label.addressee ? '对' + label.addressee : null,
    label.context, ...(label.delivery || []), AUTH_NAME[label.authenticity], ...(label.custom_tags || [])].filter(Boolean);
  const isAi = source === 'ai';
  if (isAi) box.append(h('span', { class: 'desc', style: 'font-size:11px;color:#999' }, 'AI 猜'));
  box.append(...parts.map((p) => h('span', { class: 'lab' + (isAi ? ' ai' : '') }, p)));
  if (isAi) {
    box.append(h('button', { class: 'lab-act', onclick: async () => {
      const l = Object.assign({ authenticity: defaultAuth || 'live' }, label);
      try { await api('/audio/' + audioId + '/labels', { method: 'POST', body: l }); drawLabels(box, audioId, l, 'user', defaultAuth); } catch (e) { toast(e.message); }
    } }, '对'));
  }
  box.append(h('button', { class: 'lab-act', onclick: edit }, '改'));
}

// =============== 语气标注弹层 ===============

const L = {
  mood: ['开心', '兴奋', '平静', '无奈', '不耐烦', '生气', '委屈', '焦虑', '难过', '疲惫', '尴尬', '敷衍', '撒娇'],
  addressee: ['自言自语', '伴侣', '父母', '孩子', '朋友', '同事', '上司', '客户', '陌生人'],
  context: ['闲聊', '吐槽', '争执', '安慰人', '求人', '拒绝', '汇报', '开玩笑', '撒娇', '训人'],
  delivery: ['正常', '压低声音', '提高音量', '语速快', '有气无力', '带笑', '带哭腔', '阴阳怪气'],
  authenticity: [['live', '当场真实'], ['reenact', '事后重现'], ['acted', '演绎']],
};
function chipGroup(options, value, multi) {
  const set = new Set(multi ? value || [] : value != null ? [value] : []);
  const el = h('div', { class: 'chips' });
  options.forEach((o) => {
    const [val, text] = Array.isArray(o) ? o : [o, o];
    const c = h('button', { class: 'chip' + (set.has(val) ? ' on' : '') }, text);
    c.onclick = () => {
      if (set.has(val)) set.delete(val); else { if (!multi) { set.clear(); el.querySelectorAll('.chip').forEach((x) => x.classList.remove('on')); } set.add(val); }
      c.classList.toggle('on', set.has(val));
    };
    el.append(c);
  });
  el.value = () => (multi ? [...set] : [...set][0] ?? null);
  return el;
}
function closeSheet() { $('sheet-mask').hidden = true; }
$('sheet-mask').addEventListener('click', (e) => { if (e.target.id === 'sheet-mask') closeSheet(); });

function openLabelSheet(audioId, init, onSaved) {
  const g = {
    mood: chipGroup(L.mood, init.mood, true), intensity: chipGroup([1, 2, 3, 4, 5], init.intensity, false),
    addressee: chipGroup(L.addressee, init.addressee, false), context: chipGroup(L.context, init.context, false),
    delivery: chipGroup(L.delivery, init.delivery, true), authenticity: chipGroup(L.authenticity, init.authenticity, false),
  };
  const custom = h('input', { type: 'text', placeholder: '自己的标签，空格分隔，如：对我妈专用的不耐烦', value: (init.custom_tags || []).join(' ') });
  const note = h('input', { type: 'text', placeholder: '备注（可不填）', value: init.note || '' });
  const f = (name, el) => [h('div', { class: 'field' }, name), el];
  $('sheet').replaceChildren(
    h('h4', {}, '这句话是什么语气'),
    f('心情（可多选）', g.mood), f('强度', g.intensity), f('对谁说的', g.addressee), f('场合', g.context),
    f('说话方式（可多选）', g.delivery), f('这段录音是', g.authenticity), f('自定义标签', custom), f('备注', note),
    h('div', { class: 'actions' },
      h('button', { onclick: closeSheet }, '取消'),
      h('button', { class: 'green', onclick: async () => {
        const l = { mood: g.mood.value(), intensity: g.intensity.value(), addressee: g.addressee.value(), context: g.context.value(),
          delivery: g.delivery.value(), authenticity: g.authenticity.value(),
          custom_tags: custom.value.trim().split(/\s+/).filter(Boolean), note: note.value.trim() || null };
        if (!l.mood.length && !l.custom_tags.length) return toast('至少选一个心情');
        try { await api('/audio/' + audioId + '/labels', { method: 'POST', body: l }); closeSheet(); onSaved(l); } catch (e) { toast(e.message); }
      } }, '保存')));
  $('sheet-mask').hidden = false;
}

// =============== 录音（原始采样存无损 WAV，不做降噪和增益） ===============

const recorder = {
  active: null,
  async start() {
    if (!navigator.mediaDevices || !window.AudioWorkletNode) {
      throw new Error('当前是 http 访问，浏览器不允许用麦克风。需要 https 才能录音');
    }
    const stream = await navigator.mediaDevices.getUserMedia({ audio: { channelCount: 1, echoCancellation: false, noiseSuppression: false, autoGainControl: false } });
    const ctx = new AudioContext();
    await ctx.audioWorklet.addModule('/recorder-worklet.js');
    const src = ctx.createMediaStreamSource(stream);
    const node = new AudioWorkletNode(ctx, 'rec', { numberOfOutputs: 0 });
    const chunks = [];
    node.port.onmessage = (e) => chunks.push(e.data);
    src.connect(node);
    this.active = { stream, ctx, src, chunks };
  },
  async stop() {
    const a = this.active; this.active = null;
    a.src.disconnect(); a.stream.getTracks().forEach((t) => t.stop());
    const rate = a.ctx.sampleRate; await a.ctx.close();
    const n = a.chunks.reduce((s, c) => s + c.length, 0);
    const buf = new ArrayBuffer(44 + n * 2); const dv = new DataView(buf);
    const str = (o, s) => { for (let i = 0; i < s.length; i++) dv.setUint8(o + i, s.charCodeAt(i)); };
    str(0, 'RIFF'); dv.setUint32(4, 36 + n * 2, true); str(8, 'WAVE'); str(12, 'fmt ');
    dv.setUint32(16, 16, true); dv.setUint16(20, 1, true); dv.setUint16(22, 1, true); dv.setUint32(24, rate, true);
    dv.setUint32(28, rate * 2, true); dv.setUint16(32, 2, true); dv.setUint16(34, 16, true); str(36, 'data'); dv.setUint32(40, n * 2, true);
    let o = 44;
    for (const c of a.chunks) for (let i = 0; i < c.length; i++, o += 2) { const s = Math.max(-1, Math.min(1, c[i])); dv.setInt16(o, s < 0 ? s * 0x8000 : s * 0x7fff, true); }
    return { blob: new Blob([buf], { type: 'audio/wav' }), sampleRate: rate, durationMs: Math.round((n / rate) * 1000) };
  },
};
async function uploadAudio(rec) {
  const q = new URLSearchParams({ duration_ms: rec.durationMs, sample_rate: rec.sampleRate, channels: 1, device: navigator.userAgent.slice(0, 160) });
  return (await api('/audio?' + q, { method: 'POST', body: rec.blob })).id;
}

// 按住说话
(function holdToTalk() {
  const btn = $('btn-hold'); const mask = $('rec-mask'); const box = mask.querySelector('.rec-box');
  let startY = 0, cancel = false, pressing = false, timer = null, t0 = 0;
  const setCancel = (c) => { cancel = c; box.classList.toggle('cancel', c); $('rec-tip').textContent = c ? '松开手指，取消发送' : '松开 发送，上滑 取消'; };
  btn.addEventListener('pointerdown', async (e) => {
    e.preventDefault();
    if (!status.consents.voice_storage) { askVoiceConsent(); return; }
    btn.setPointerCapture(e.pointerId);
    pressing = true; startY = e.clientY; setCancel(false);
    btn.classList.add('down'); btn.textContent = '松开 结束';
    try { await recorder.start(); } catch (err) { pressing = false; btn.classList.remove('down'); btn.textContent = '按住 说话'; return toast(err.message, 3500); }
    if (!pressing) { await recorder.stop(); return; } // 授权弹窗期间已经松手
    mask.hidden = false; t0 = Date.now();
    timer = setInterval(() => { $('rec-time').textContent = Math.floor((Date.now() - t0) / 1000) + '"'; }, 200);
  });
  btn.addEventListener('pointermove', (e) => { if (pressing && recorder.active) setCancel(startY - e.clientY > 70); });
  const end = async () => {
    if (!pressing) return;
    pressing = false; btn.classList.remove('down'); btn.textContent = '按住 说话';
    clearInterval(timer); mask.hidden = true; $('rec-time').textContent = '0"';
    if (!recorder.active) return;
    const rec = await recorder.stop();
    if (cancel) return;
    if (rec.durationMs < 600) return toast('说话时间太短');
    onVoice(rec);
  };
  btn.addEventListener('pointerup', end);
  btn.addEventListener('pointercancel', () => { setCancel(true); end(); });
})();

function askVoiceConsent() {
  closePanel();
  ai('录音之前要先征得你同意：你的声音会以原始音质保存在你自己的档案里，以后可以随时删除或导出。现在只是保存，不会拿去做声音克隆。', [
    ['同意，开启语音保存', async () => {
      try { status.consents = await api('/consents', { method: 'POST', body: { item: 'voice_storage', granted: true } }); ai('好了，按住「按住 说话」就能录。'); }
      catch (e) { toast(e.message); }
    }],
    ['先不用', () => {}],
  ]);
}

// =============== 对话流程 ===============
// flow 为空时，你说的话进树洞；否则按当前流程处理（答题、配音、多种语气）。

let flow = JSON.parse(localStorage.getItem('di_flow') || 'null');
let thoughtMode = false;
let sid = null;
let noLlmNoted = false;
function saveFlow() { localStorage.setItem('di_flow', JSON.stringify(flow)); drawHint(); }
function getSid() {
  const s = JSON.parse(localStorage.getItem('di_sid') || 'null');
  if (s && Date.now() - s.at < 30 * 60 * 1000) return s.id; // 半小时没说话就算新话题
  return null;
}
function touchSid(id) { sid = id; localStorage.setItem('di_sid', JSON.stringify({ id, at: Date.now() })); }

function drawHint() {
  const el = $('mode-hint');
  let text = null;
  if (flow && flow.type === 'daily') text = flow.stage === 'thought' ? '正在说：心里真实的想法' : '正在回答今日一问';
  else if (flow && flow.type === 'dubbing') text = flow.stage === 'text' ? '配音：先发要念的文字' : '配音：按住说话，用当时的口气念一遍';
  else if (flow && flow.type === 'variant') text = flow.stage === 'text' ? '多种语气：先发一句你常说的话' : `多种语气：已录 ${flow.clips.length} 段`;
  else if (thoughtMode) text = '心里话模式：接下来说的是没说出口的想法';
  const input = $('input');
  input.classList.toggle('thought', thoughtMode || !!(flow && flow.stage === 'thought'));
  input.placeholder = thoughtMode || (flow && flow.stage === 'thought') ? '心里其实怎么想…' : '';
  if (!text) { el.hidden = true; return; }
  const btns = [];
  if (flow && flow.type === 'variant' && flow.stage === 'clips') btns.push(h('button', { onclick: finishVariant }, '完成'));
  btns.push(h('button', { onclick: () => {
    if (flow) { flow = null; saveFlow(); ai(pick(['好，不聊这个了。', '行，那先放一放。'])); }
    thoughtMode = false; drawHint();
  } }, flow ? '不答了' : '退出'));
  el.replaceChildren(h('b', {}, text), h('span', {}, ...btns));
  el.hidden = false;
}

// ---- 今日一问 ----
const DIMS = { A: '表达习惯', B: '对不同的人', C: '嘴上和心里', D: '做决定', E: '情绪', F: '价值和取舍', G: '经历和故事', H: '状态和声音', I: '行为和肢体' };
function questionCard(q) {
  return h('div', { class: 'card' },
    h('div', {}, h('span', { class: 'ctag' }, DIMS[q.dimension] || '问题'), q.voice ? h('span', { class: 'ctag gray' }, '适合用语音答') : null, q.retest ? h('span', { class: 'ctag gray' }, '隔了一段时间再问') : null),
    h('div', { class: 'q' }, q.text));
}
async function askDaily(intro) {
  closePanel();
  let q;
  try { q = (await api('/daily/next')).question; } catch (e) { return toast(e.message); }
  if (!q) return ai('题库空了。');
  await typing(500);
  if (intro) ai(intro);
  if (q.kind === '多版本') {
    flow = { type: 'variant', stage: 'clips', q, text: q.text, clips: [] };
    saveFlow();
    aiCard(questionCard(q), [['跳过', skipDaily], ['换一题', () => skipDaily(true)]]);
    ai('每录一段，我问你是什么语气。录完点上面的「完成」。');
    setVoiceMode(true);
    return;
  }
  flow = { type: 'daily', stage: 'said', q, said: [], audios: [] };
  saveFlow();
  aiCard(questionCard(q), [['跳过', skipDaily], ['换一题', () => skipDaily(true)]]);
  if (q.kind === '配音') setVoiceMode(false);
}
async function skipDaily(another) {
  if (!flow || !flow.q) return;
  const q = flow.q; flow = null; saveFlow();
  try { await api('/daily/answer', { method: 'POST', body: { question_id: q.id, skipped: true } }); } catch (e) { return toast(e.message); }
  if (another === true) askDaily();
  else ai(pick(['好，这题跳过。', '没事，不想答就不答。']));
}
const SCENE = ['情境', '配音'];
async function dailyInput(text, audio) {
  if (flow.stage === 'said') {
    if (text) flow.said.push(text);
    if (audio) flow.audios.push(audio);
    saveFlow();
    if (SCENE.includes(flow.q.kind)) {
      flow.stage = 'thought'; saveFlow();
      await typing();
      ai(pick(['那你心里其实怎么想的？', '嘴上这么说，心里呢？', '那一刻心里真实的想法是什么？']), [
        ['心里也是这么想的', () => submitDaily()], ['不想说', () => submitDaily()]]);
    } else submitDaily();
  } else {
    if (text) flow.thought = (flow.thought ? flow.thought + '\n' : '') + text;
    if (audio) flow.audios.push(audio);
    submitDaily();
  }
}
async function submitDaily() {
  const f = flow; flow = null; saveFlow();
  try {
    await api('/daily/answer', { method: 'POST', body: {
      question_id: f.q.id, said_text: f.said.join('\n') || null, thought_text: f.thought || null, audios: f.audios.map((id) => ({ audio_id: id })) } });
  } catch (e) { return toast('没存上：' + e.message, 4000); }
  await typing(600);
  const gap = f.thought && f.said.length;
  ai(gap ? pick(['嘴上和心里不太一样哈，我都记下了。', '这个反差挺真实的，记住了。']) : pick(['记下了。', '嗯，这很像你，记住了。', '好，收到。']),
    [['再来一题', () => askDaily()], ['先这样', () => ai(pick(['好，有事随时来找我说。', '行，想吐槽了随时来。']))]]);
}

// ---- 配音 ----
function startDubbing() {
  closePanel();
  flow = { type: 'dubbing', stage: 'text' }; saveFlow();
  setVoiceMode(false);
  ai('把你要配音的那句话发给我。可以是今天说过的一句话，或者发出去的一条消息。');
}
async function dubbingInput(text, audio, bubble) {
  if (flow.stage === 'text') {
    if (!text) return toast('先发文字，再录语音');
    flow.text = text; flow.stage = 'voice'; saveFlow();
    await typing(400);
    ai('好。现在按住下面的按钮，用你当时的口气把这句念一遍。');
    setVoiceMode(true);
    return;
  }
  if (!audio) return toast('这一步请按住说话录音');
  const f = flow; flow = null; saveFlow();
  try { await api('/daily/answer', { method: 'POST', body: { mode: 'dubbing', said_text: f.text, audios: [{ audio_id: audio }] } }); }
  catch (e) { return toast('没存上：' + e.message, 4000); }
  setVoiceMode(false);
  ai('收到。当时是什么语气？标一下，以后能还原出你不同情绪下的声音。', [
    ['标语气', () => openLabelSheet(audio, { authenticity: 'reenact' }, (l) => bubble && bubble.setLabel(l, 'user'))], ['不标了', () => {}]]);
}

// ---- 多种语气 ----
const VARIANT_MOODS = ['真心', '开心', '不耐烦', '无奈', '生气', '敷衍', '撒娇', '疲惫'];
function startVariant() {
  closePanel();
  flow = { type: 'variant', stage: 'text', clips: [] }; saveFlow();
  setVoiceMode(false);
  ai('发一句你平时常说的话给我，比如「行吧」「好的」「随便」。然后用几种不同的语气各说一遍。');
}
async function variantInput(text, audio, bubble) {
  if (flow.stage === 'text') {
    if (!text) return toast('先发一句文字');
    flow.text = text; flow.stage = 'clips'; saveFlow();
    await typing(400);
    ai(`好，用不同语气说「${text}」。每录一段，我问你是什么语气；录完点上面的「完成」。`);
    setVoiceMode(true);
    return;
  }
  if (!audio) return toast('这一步请按住说话录音');
  const clip = { audio_id: audio, label: null };
  flow.clips.push(clip); saveFlow();
  ai('这段是什么语气？', VARIANT_MOODS.map((m) => [m, () => {
    clip.label = { mood: [m], authenticity: 'acted', custom_tags: [] };
    saveFlow();
    if (bubble) bubble.setLabel(clip.label, 'user');
  }]).concat([['自己标', () => openLabelSheet(audio, { authenticity: 'acted' }, (l) => { clip.label = l; clip.saved = true; saveFlow(); bubble && bubble.setLabel(l, 'user'); })]]));
}
async function finishVariant() {
  const f = flow;
  if (!f.clips.length) return toast('还没录');
  flow = null; saveFlow();
  try {
    // 在弹层里自己标过的，已经单独存过一次；这里只带上快捷选的
    await api('/daily/answer', { method: 'POST', body: {
      question_id: f.q ? f.q.id : null, mode: f.q ? null : 'variant', prompt_text: f.q ? null : `用不同语气说「${f.text}」`,
      said_text: f.q ? null : f.text, audios: f.clips.map((c) => ({ audio_id: c.audio_id, label: c.saved ? null : c.label })) } });
  } catch (e) { return toast('没存上：' + e.message, 4000); }
  setVoiceMode(false);
  ai(`${f.clips.length} 种语气都记下了。同一句话不同语气，是以后还原你声音最好的素材。`);
}

// ---- 树洞（默认） ----
async function treehole(text, audioId, bubble) {
  const thought = thoughtMode;
  sid = getSid();
  const typingEl = row('ai', h('div', { class: 'bubble typing' }, '···'));
  let res;
  try { res = await api('/treehole/message', { method: 'POST', body: { session_id: sid, text, audio_id: audioId, thought } }); }
  catch (e) { typingEl.remove(); if (bubble && bubble.bubble) bubble.bubble.classList.add('pending'); return toast('没发出去：' + e.message, 4000); }
  typingEl.remove();
  touchSid(res.session_id);
  if (bubble && bubble.bubble) bubble.bubble.classList.remove('pending');
  if (audioId && bubble && bubble.setTranscript && res.text && !text) bubble.setTranscript(res.text);
  if (audioId && bubble && bubble.setLabel && res.ai_label) bubble.setLabel(res.ai_label, 'ai');
  if (res.asr_error) sys('语音转文字失败：' + res.asr_error);
  if (res.reply) ai(res.reply);
  else if (!noLlmNoted) {
    noLlmNoted = true;
    sys(res.reason === 'no_transcript' ? '语音已保存。语音转文字还没接入，AI 暂时听不懂语音' : 'AI 还没接入（缺 DeepSeek 密钥），先帮你记下了');
  }
}

// ---- 发送入口 ----
async function onText(text) {
  clearChips();
  const thoughtStyle = thoughtMode || (flow && flow.stage === 'thought');
  const el = meText(text, { thought: thoughtStyle });
  if (!flow) return treehole(text, null, el);
  if (flow.type === 'daily') return dailyInput(text, null);
  if (flow.type === 'dubbing') return dubbingInput(text, null, null);
  if (flow.type === 'variant') return variantInput(text, null, null);
}
async function onVoice(rec) {
  clearChips();
  let id;
  try { id = await uploadAudio(rec); } catch (e) { return toast('录音没存上：' + e.message, 4000); }
  const thoughtStyle = thoughtMode || (flow && flow.stage === 'thought');
  const auth = flow && flow.type === 'variant' ? 'acted' : flow && (flow.type === 'dubbing' || flow.type === 'daily') ? 'reenact' : 'live';
  const el = meVoice({ id, duration_ms: rec.durationMs }, { thought: thoughtStyle, defaultAuth: auth });
  if (!flow) return treehole(null, id, el);
  if (flow.type === 'daily') return dailyInput(null, id);
  if (flow.type === 'dubbing') return dubbingInput(null, id, el);
  if (flow.type === 'variant') return variantInput(null, id, el);
}

// =============== 加号面板里的功能卡片 ===============

function fmtBytes(n) { return n > 1048576 ? (n / 1048576).toFixed(1) + ' MB' : Math.ceil(n / 1024) + ' KB'; }
async function showProfile() {
  closePanel();
  let p;
  try { p = await api('/profile'); } catch (e) { return toast(e.message); }
  const answered = Object.values(p.by_dimension).reduce((a, b) => a + b, 0);
  const cov = p.coverage;
  const moods = [...new Set(cov.map((c) => c.mood))], whos = [...new Set(cov.map((c) => c.addressee))];
  const card = h('div', { class: 'card' },
    h('div', { class: 'ctitle' }, '你的印记'),
    h('div', { class: 'grid3' },
      h('div', {}, h('b', {}, p.entries), h('span', {}, '条记录')),
      h('div', {}, h('b', {}, answered), h('span', {}, `已答题 / ${p.questions_total}`)),
      h('div', {}, h('b', {}, (p.audio.ms / 60000).toFixed(1)), h('span', {}, `分钟语音 · ${p.audio.clips} 段`))),
    h('div', { class: 'desc' }, '各方面答了多少'),
    h('div', { style: 'margin:4px 0 8px' }, Object.entries(DIMS).map(([k, n]) => h('span', { class: 'ctag' + (p.by_dimension[k] ? '' : ' gray') }, `${n} ${p.by_dimension[k] || 0}`))),
    h('div', { class: 'desc' }, '不同心情、对不同人说话的录音'),
    cov.length ? h('table', {}, h('tr', {}, h('th', {}, ''), whos.map((w) => h('th', {}, w))),
      moods.map((m) => h('tr', {}, h('th', {}, m), whos.map((w) => { const c = cov.find((x) => x.mood === m && x.addressee === w); return h('td', { class: c ? 'has' : '' }, c ? c.clips + '段' : ''); }))))
      : h('div', { class: 'desc', style: 'margin:4px 0 8px' }, '还没有标过语气的录音'),
    p.people.length ? [h('div', { class: 'desc', style: 'margin-top:8px' }, '常提到的人'), h('div', {}, p.people.slice(0, 12).map((x) => h('span', { class: 'ctag gray' }, `${x.name} ×${x.mentions}`)))] : null,
    h('div', { class: 'desc', style: 'margin-top:8px' }, `存储：${p.shards.map((s) => s.year + ' 年分片 ' + fmtBytes(s.bytes)).join('，') || '暂无'}；音频 ${fmtBytes(p.audio.bytes)}`),
    p.open_jobs ? h('button', { class: 'btn', onclick: async (e) => {
      e.target.disabled = true; e.target.textContent = '分析中…';
      try { const r = await api('/reprocess', { method: 'POST' }); toast(`处理 ${r.tried} 条，剩 ${r.still_open} 条`); } catch (err) { toast(err.message, 4000); }
      e.target.remove();
    } }, `补跑 AI 分析（${p.open_jobs} 条待处理）`) : null);
  aiCard(card);
}
const CONSENTS = [
  ['text_collection', '文字采集', '记录你打的字'],
  ['voice_storage', '语音保存', '保存录音原件；关掉后不能录音'],
  ['voice_cloning', '将来允许用于声音克隆', '只记下你的意愿，现在不会做任何克隆'],
];
async function showPrivacy() {
  closePanel();
  try { status.consents = await api('/consents'); } catch (e) { return toast(e.message); }
  aiCard(h('div', { class: 'card' }, h('div', { class: 'ctitle' }, '隐私设置'), CONSENTS.map(([k, name, desc]) => {
    const box = h('input', { type: 'checkbox', checked: !!status.consents[k] });
    box.onchange = async () => {
      try { status.consents = await api('/consents', { method: 'POST', body: { item: k, granted: box.checked } }); }
      catch (e) { toast(e.message); box.checked = !box.checked; }
    };
    return h('div', { class: 'row' }, h('div', {}, h('div', {}, name), h('div', { class: 'desc' }, desc)), h('label', { class: 'switch' }, box, h('span')));
  })));
}
function showExport() {
  closePanel();
  aiCard(h('div', { class: 'card' }, h('div', { class: 'ctitle' }, '导出全部数据'),
    h('div', { class: 'desc' }, '一个压缩包：所有文字记录、录音原件、语气标注、AI 整理的结果。纯文本格式，离开这个应用也能读。'),
    h('button', { class: 'btn green', onclick: () => { window.location = withToken('/api/export'); } }, '下载')));
}
function toggleThought() {
  closePanel();
  if (flow) return toast('先把当前这件事做完');
  thoughtMode = !thoughtMode;
  drawHint();
  if (thoughtMode) ai('说吧，这里说的我都当作你没说出口的话。说完点上面的「退出」。');
}
function newTopic() {
  closePanel();
  flow = null; thoughtMode = false; saveFlow();
  localStorage.removeItem('di_sid'); sid = null;
  sys('新话题');
  ai(pick(['好，换个话题。今天还有什么事？', '嗯，说点别的吧。']));
}

const PANEL = [
  ['今日一问', ICON.q, () => askDaily()],
  ['说心里话', ICON.heart, toggleThought],
  ['配音', ICON.dub, startDubbing],
  ['多种语气', ICON.multi, startVariant],
  ['我的印记', ICON.me, showProfile],
  ['隐私设置', ICON.lock, showPrivacy],
  ['导出数据', ICON.down, showExport],
  ['新话题', ICON.fresh, newTopic],
];

// =============== 底栏 ===============

const input = $('input');
let voiceMode = false;
function setVoiceMode(on) {
  voiceMode = on;
  $('btn-voice').innerHTML = on ? ICON.keyboard : ICON.voice;
  input.hidden = on; $('btn-hold').hidden = !on;
  syncSend();
}
function syncSend() {
  const has = !voiceMode && input.value.trim().length > 0;
  $('btn-send').hidden = !has; $('btn-plus').hidden = has;
}
function closePanel() { $('panel').hidden = true; }
function autosize() { input.style.height = 'auto'; input.style.height = Math.min(input.scrollHeight, 120) + 'px'; }

$('btn-plus').innerHTML = ICON.plus;
$('panel').append(...PANEL.map(([name, ico, fn]) => h('button', { class: 'p-item', onclick: () => { clearChips(); fn(); } }, h('div', { class: 'p-ico', html: ico }), h('span', {}, name))));
$('btn-voice').onclick = () => { closePanel(); setVoiceMode(!voiceMode); if (!voiceMode) input.focus(); };
$('btn-plus').onclick = () => { const p = $('panel'); p.hidden = !p.hidden; if (!p.hidden) { input.blur(); toBottom(); } };
input.addEventListener('focus', closePanel);
input.addEventListener('input', () => { autosize(); syncSend(); });
const send = () => { const t = input.value.trim(); if (!t) return; input.value = ''; autosize(); syncSend(); onText(t); };
$('btn-send').onclick = () => { send(); input.focus(); };
input.addEventListener('keydown', (e) => {
  if (e.key === 'Enter' && !e.shiftKey && !e.isComposing && window.matchMedia('(pointer:fine)').matches) { e.preventDefault(); send(); }
});
chat.addEventListener('click', closePanel);

// =============== 历史记录 ===============

let oldestId = null, historyDone = false, loadingMore = false;
function renderEntry(e, into) {
  const t = new Date(e.created_at).getTime();
  if (e.role === 'assistant') return ai(e.said_text, null, { into, t });
  if (e.prompt_text) aiCard(e.question_id ? questionCard({ text: e.prompt_text, dimension: e.question_id[0] }) : h('div', { class: 'card' }, h('div', { class: 'q' }, e.mode === 'dubbing' ? '配音：' + e.prompt_text : e.prompt_text)), null, { into, t });
  if (e.skipped) return sys('跳过了这题', into);
  const auth = e.mode === 'variant' ? 'acted' : e.mode === 'treehole' ? 'live' : 'reenact';
  if (e.mode === 'dubbing' && !e.prompt_text && e.said_text) aiCard(h('div', { class: 'card' }, h('div', { class: 'desc' }, '配音'), h('div', { class: 'q' }, e.said_text)), null, { into, t });
  else if (e.said_text) meText(e.said_text, { into, t });
  const audios = e.audios || [];
  for (const a of audios) {
    const tr = a.transcript && a.transcript !== e.said_text && a.transcript !== e.thought_text ? a.transcript : null;
    meVoice(a, { into, t, transcript: tr, defaultAuth: auth, thought: !e.said_text && !!e.thought_text && e.mode === 'treehole' });
  }
  if (e.thought_text && !(audios.length && !e.said_text && e.mode === 'treehole' && e.input_type === 'voice')) meText(e.thought_text, { thought: true, into, t });
}
async function loadHistory(initial) {
  if (historyDone || loadingMore) return;
  loadingMore = true;
  try {
    const items = (await api('/timeline?limit=40' + (oldestId ? '&before=' + oldestId : ''))).items;
    if (items.length < 40) historyDone = true;
    if (!items.length) return;
    oldestId = items[items.length - 1].id;
    const frag = document.createElement('div');
    frag._last = 0;
    items.reverse().forEach((e) => renderEntry(e, frag));
    if (historyDone) frag.prepend(h('div', { class: 'more-hint' }, '没有更早的记录了'));
    const prevH = chat.scrollHeight;
    if (initial) chat._last = frag._last;
    chat.prepend(...frag.childNodes);
    chat.scrollTop = initial ? chat.scrollHeight : chat.scrollHeight - prevH;
  } catch (e) { toast(e.message); } finally { loadingMore = false; }
}
chat.addEventListener('scroll', () => { if (chat.scrollTop < 60) loadHistory(false); });

// =============== 开场 ===============

function greeting() {
  const hr = new Date().getHours();
  return hr < 5 ? '这么晚还没睡？' : hr < 11 ? '早。' : hr < 14 ? '中午好。' : hr < 18 ? '下午好。' : '晚上好。';
}
async function opening() {
  const today = new Date().toDateString();
  const first = !chat.querySelector('.msg');
  if (flow) {
    // 上次没答完的题接着答
    if (flow.q) aiCard(questionCard(flow.q), flow.type === 'daily' ? [['跳过', skipDaily], ['换一题', () => skipDaily(true)]] : null);
    else { flow = null; saveFlow(); }
    if (flow && flow.type === 'variant') setVoiceMode(true);
    return;
  }
  if (first) {
    await typing(500);
    ai('你好，我是你的数字印记。');
    await typing(700);
    ai('我想慢慢认识你：你平时怎么说话、遇到事心里怎么想、不同心情下声音是什么样。时间久了，我就能记住一个很真实的你。');
    await typing(700);
    ai('你可以随时来跟我吐槽今天的事，也可以让我问你问题。点右下角的「+」还有更多玩法。', [['问我一个问题', () => askDaily()], ['我想吐槽', () => ai('说吧，我听着。')]]);
    localStorage.setItem('di_auto', today);
    return;
  }
  if (localStorage.getItem('di_auto') !== today) {
    localStorage.setItem('di_auto', today);
    await typing(600);
    ai(greeting() + pick(['今天过得怎么样？', '今天有什么想说的吗？', '今天遇到什么事了没？']), [
      ['问我一个问题', () => askDaily()], ['我想吐槽', () => ai(pick(['说吧，我听着。', '嗯，你说。']))]]);
  }
}

(async () => {
  setVoiceMode(false);
  drawHint();
  try { status = await api('/status'); } catch (e) { toast(e.message, 4000); }
  if (!status.llm) $('top-sub').textContent = 'AI 未接入 · 先只记录';
  await loadHistory(true);
  opening();
})();
