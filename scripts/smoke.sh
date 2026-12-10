#!/usr/bin/env bash
# 冒烟测试：用临时数据目录起服务，走一遍主要接口。不碰真实数据，不调真实模型。
# 用法：scripts/smoke.sh
set -euo pipefail
cd "$(dirname "$0")/.."
BIN=server/target/debug/digital-imprint
cargo build --manifest-path server/Cargo.toml 2>&1 | tail -1
TMP=$(mktemp -d)
PORT=18787; MOCK=18790
B="http://127.0.0.1:$PORT/api"
PIDS=()
cleanup() { for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null || true; done; rm -rf "$TMP"; }
trap cleanup EXIT

fail() { echo "失败: $1"; exit 1; }
# check <说明> <实际> <期望>
check() { [ "$2" == "$3" ] && echo "  通过  $1" || fail "$1：期望 [$3]，实际 [$2]"; }
jq_() { python3 -c "import sys,json; d=json.load(sys.stdin); print($1)"; }
start() { DI_DATA="$TMP/data" DI_BIND="127.0.0.1:$PORT" "$@" "$BIN" >"$TMP/server.log" 2>&1 & PIDS+=($!); SERVER=$!
  for _ in $(seq 50); do curl -s -o /dev/null "$B/status" 2>/dev/null && return; sleep 0.1; done; cat "$TMP/server.log"; fail "服务没起来"; }
post() { curl -s -X POST "$B$1" -H 'Content-Type: application/json' -d "$2"; }

# 一段 0.5 秒的 48k 单声道 WAV
python3 - "$TMP/a.wav" <<'EOF'
import sys, wave, math, struct
w = wave.open(sys.argv[1], 'wb'); w.setnchannels(1); w.setsampwidth(2); w.setframerate(48000)
w.writeframes(b''.join(struct.pack('<h', int(8000*math.sin(i/20))) for i in range(24000))); w.close()
EOF
upload() { curl -s -X POST "$B/audio?duration_ms=500&sample_rate=48000&channels=1&device=smoke" -H 'Content-Type: audio/wav' --data-binary @"$TMP/a.wav"; }

echo "== 安全：对外监听必须有口令 =="
if DI_DATA="$TMP/x" DI_BIND="0.0.0.0:$PORT" "$BIN" >/dev/null 2>&1; then fail "无口令对外监听应当拒绝启动"; else echo "  通过  拒绝启动"; fi

echo "== 第一阶段：不配置模型 =="
start env
check "题库导入 92 题" "$(curl -s "$B/profile" | jq_ "d['questions_total']")" 92
check "默认关闭语音保存时拒绝上传" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$B/audio" -H 'Content-Type: audio/wav' --data-binary @"$TMP/a.wav")" 403
post /consents '{"item":"voice_storage","granted":true}' >/dev/null
R=$(post /treehole/message '{"text":"今天被领导气死了"}')
check "树洞：无模型时只记录并说明原因" "$(echo "$R" | jq_ "str(d['reply'])+'|'+d['reason']")" "None|llm_not_configured"
SID=$(echo "$R" | jq_ "d['session_id']")
A1=$(upload | jq_ "d['id']")
R=$(post /treehole/message "{\"session_id\":\"$SID\",\"audio_id\":\"$A1\"}")
check "树洞：纯语音且无转写" "$(echo "$R" | jq_ "d['reason']")" "no_transcript"
check "音频可取回且字节一致" "$(curl -s "$B/audio/$A1" | cmp - "$TMP/a.wav" && echo same)" same
check "音频支持分段读取" "$(curl -s -o /dev/null -w '%{http_code}' -H 'Range: bytes=0-99' "$B/audio/$A1")" 206
check "空内容被拒绝" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$B/treehole/message" -H 'Content-Type: application/json' -d '{"text":"  "}')" 400
check "第一题是 A01" "$(curl -s "$B/daily/next" | jq_ "d['question']['id']")" A01
A2=$(upload | jq_ "d['id']"); A3=$(upload | jq_ "d['id']")
R=$(post /daily/answer "{\"question_id\":\"H08\",\"said_text\":\"行吧\",\"audios\":[{\"audio_id\":\"$A2\",\"label\":{\"mood\":[\"无奈\"],\"addressee\":\"同事\",\"authenticity\":\"acted\"}},{\"audio_id\":\"$A3\",\"label\":{\"mood\":[\"不耐烦\"],\"addressee\":\"同事\",\"authenticity\":\"acted\"}}]}")
E_VAR=$(echo "$R" | jq_ "d['entry_id']")
R=$(post /daily/answer '{"question_id":"A01","said_text":"哈哈哈哈 行吧","thought_text":"其实没那么好笑"}')
E_A01=$(echo "$R" | jq_ "d['entry_id']")
check "答完 A01 后换维度出 B01" "$(echo "$R" | jq_ "d['next']['id']")" B01
check "跳过后出下一题 C01" "$(post /daily/answer '{"question_id":"B01","skipped":true}' | jq_ "d['next']['id']")" C01
TL=$(curl -s "$B/timeline?limit=50")
check "时间线 5 条，最新在前" "$(echo "$TL" | jq_ "str(len(d['items']))+'|'+d['items'][0]['question_id']")" "5|B01"
check "多版本两段录音同组并带用户标注" "$(echo "$TL" | jq_ "[ (len(e['audios']), e['audios'][0]['variant_group_id']==e['id'], e['audios'][1]['labels'][0]['label']['mood'][0], e['mode']) for e in d['items'] if e['id']=='$E_VAR'][0]")" "(2, True, '不耐烦', 'variant')"
check "分页 before 生效" "$(curl -s "$B/timeline?limit=50&before=$E_A01" | jq_ "len(d['items'])")" 3
P=$(curl -s "$B/profile")
check "统计：记录数、树洞数、音频数、已标注数、待分析数" "$(echo "$P" | jq_ "(d['entries'], d['by_mode']['treehole'], d['audio']['clips'], d['audio']['labeled'], d['open_jobs'])")" "(5, 2, 3, 2, 4)"
check "语音覆盖表" "$(echo "$P" | jq_ "sorted((c['mood'],c['addressee'],c['clips']) for c in d['coverage'])")" "[('不耐烦', '同事', 1), ('无奈', '同事', 1)]"
check "分片文件按年建立" "$(ls "$TMP/data/users/"*/raw/ | grep -c "^$(date -u +%Y).db$")" 1
check "音频按年月存放" "$(find "$TMP/data/users" -path "*/audio/$(date -u +%Y)/$(date -u +%m)/*.wav" | wc -l | tr -d ' ')" 3
kill $SERVER; wait $SERVER 2>/dev/null || true

echo "== 第二阶段：接模拟的模型和语音转文字，数据沿用 =="
node scripts/mock_llm.js $MOCK & PIDS+=($!)
# 等假模型服务真的起来再继续，否则后面的补跑会全部失败
for _ in $(seq 50); do curl -s -o /dev/null "http://127.0.0.1:$MOCK/" 2>/dev/null && break; sleep 0.1; done
start env DEEPSEEK_API_KEY=test-key DEEPSEEK_BASE_URL="http://127.0.0.1:$MOCK" ASR_BASE_URL="http://127.0.0.1:$MOCK" ASR_API_KEY=test-key ASR_MODEL=mock-asr
check "重启后数据还在" "$(curl -s "$B/profile" | jq_ "d['entries']")" 5
R=$(post /reprocess '{}')
check "补跑之前攒下的 4 条分析" "$(echo "$R" | jq_ "(d['tried'], d['failed'], d['still_open'])")" "(4, 0, 0)"
P=$(curl -s "$B/profile")
check "补跑后有事件和人物" "$(echo "$P" | jq_ "(d['episodes'], sorted(p['name'] for p in d['people']))")" "(1, ['小李', '王总'])"
check "补跑时补上了转写" "$(curl -s "$B/timeline?limit=50" | jq_ "[a['transcript'] for e in d['items'] for a in e['audios'] if a['id']=='$A1'][0]")" "今天被王总当众说了一顿"
A4=$(upload | jq_ "d['id']")
R=$(post /treehole/message "{\"audio_id\":\"$A4\"}")
check "树洞语音：转写、回应、AI 预填标注" "$(echo "$R" | jq_ "(d['text'], d['reply'][:6], d['ai_label']['mood'][0], d['episode']['followups'])")" "('今天被王总当众说了一顿', '这也太气人了', '生气', 1)"
SID2=$(echo "$R" | jq_ "d['session_id']")
R=$(post /treehole/message "{\"session_id\":\"$SID2\",\"text\":\"他说我方案做得像实习生\"}")
check "补问次数累计" "$(echo "$R" | jq_ "d['episode']['followups']")" 2
check "用户确认标注" "$(post "/audio/$A4/labels" '{"mood":["生气","委屈"],"intensity":4,"addressee":"自言自语","context":"吐槽","authenticity":"live"}' | jq_ "len(d['id'])")" 26
check "覆盖表以用户标注为准" "$(curl -s "$B/profile" | jq_ "sorted(c['mood'] for c in d['coverage'] if c['addressee']=='自言自语')")" "['委屈', '生气']"

echo "== 对话式界面用到的新接口 =="
R=$(post /treehole/message '{"text":"其实我根本不想去","thought":true}')
check "树洞心里话存进 thought_text" "$(curl -s "$B/timeline?limit=50" | jq_ "[(e['said_text'], e['thought_text']) for e in d['items'] if e['id']=='$(echo "$R" | jq_ "d['entry_id']")'][0]")" "(None, '其实我根本不想去')"
A5=$(upload | jq_ "d['id']")
R=$(post /daily/answer "{\"mode\":\"dubbing\",\"said_text\":\"行，你说了算\",\"audios\":[{\"audio_id\":\"$A5\"}]}")
check "自由配音不需要题号" "$(curl -s "$B/timeline?limit=50" | jq_ "[(e['mode'], e['question_id']) for e in d['items'] if e['id']=='$(echo "$R" | jq_ "d['entry_id']")'][0]")" "('dubbing', None)"
check "无题号也无合法 mode 时拒绝" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$B/daily/answer" -H 'Content-Type: application/json' -d '{"said_text":"x"}')" 400

echo "== 导出和删除 =="
curl -s -o "$TMP/e.zip" "$B/export"
check "导出包内容" "$(python3 - "$TMP/e.zip" <<'EOF'
import sys, zipfile, json
z = zipfile.ZipFile(sys.argv[1]); n = z.namelist(); m = json.loads(z.read('manifest.json'))
print(len([x for x in n if x.startswith('audio/')]), m['counts']['entries.jsonl'], m['counts']['voice_labels.jsonl'], m['missing_audio_files'], 'README.md' in n)
EOF
)" "5 12 5 [] True"
check "删除记录" "$(curl -s -X DELETE "$B/entries/$E_VAR" | jq_ "d['deleted']")" True
check "删除后音频文件也没了" "$(find "$TMP/data/users" -name '*.wav' | wc -l | tr -d ' ')" 3
check "删除后取不到音频" "$(curl -s -o /dev/null -w '%{http_code}' "$B/audio/$A2")" 404
kill $SERVER; wait $SERVER 2>/dev/null || true

echo "== 口令 =="
start env DI_TOKEN=secret123
check "无口令 401" "$(curl -s -o /dev/null -w '%{http_code}' "$B/profile")" 401
check "请求头口令 200" "$(curl -s -o /dev/null -w '%{http_code}' -H 'Authorization: Bearer secret123' "$B/profile")" 200
check "地址栏口令 200" "$(curl -s -o /dev/null -w '%{http_code}' "$B/profile?token=secret123")" 200
check "错误口令 401" "$(curl -s -o /dev/null -w '%{http_code}' "$B/profile?token=nope")" 401
check "网页可访问" "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/")" 200
echo "全部通过"
