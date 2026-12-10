// 本机存储。所有数据都在手机里：一个 SQLite 文件加按年月存放的音频原件。
//
// 表分三类，和服务器版的数据模型一致，导出包格式也一致：
// - 原始层（资产，只追加）：entries、audio、voice_labels、consents、question_log
// - 提取层（模型算出来的，可以重算）：episodes、tags、people、jobs
// - 界面用：chat（聊天窗口里显示过的每一条）、kv（设置）
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';

const appVersion = '0.1.0';

typedef Json = Map<String, dynamic>;

String nowIso() => DateTime.now().toUtc().toIso8601String();

const _b32 = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';
final _rnd = Random.secure();
int _lastT = 0;

/// ULID：前 10 位是毫秒时间，按字典序就是时间序。同一毫秒内连续生成时把时间加一，保证有序。
String newId() {
  var t = DateTime.now().millisecondsSinceEpoch;
  if (t <= _lastT) t = _lastT + 1;
  _lastT = t;
  final c = List.filled(26, '');
  for (var i = 9; i >= 0; i--) {
    c[i] = _b32[t % 32];
    t ~/= 32;
  }
  for (var i = 10; i < 26; i++) {
    c[i] = _b32[_rnd.nextInt(32)];
  }
  return c.join();
}

const _ddl = [
  '''CREATE TABLE entries(
    id TEXT PRIMARY KEY, created_at TEXT NOT NULL, mode TEXT NOT NULL, role TEXT NOT NULL DEFAULT 'user',
    session_id TEXT, question_id TEXT, prompt_text TEXT, said_text TEXT, thought_text TEXT,
    input_type TEXT NOT NULL DEFAULT 'text', audio_ids TEXT NOT NULL DEFAULT '[]',
    skipped INTEGER NOT NULL DEFAULT 0, model TEXT, app_version TEXT, meta TEXT)''',
  'CREATE INDEX idx_entries_session ON entries(session_id)',
  '''CREATE TABLE audio(
    id TEXT PRIMARY KEY, created_at TEXT NOT NULL, entry_id TEXT, path TEXT NOT NULL, mime TEXT, bytes INTEGER,
    duration_ms INTEGER, sample_rate INTEGER, channels INTEGER, device TEXT,
    transcript TEXT, asr_model TEXT, variant_group_id TEXT)''',
  '''CREATE TABLE voice_labels(
    id TEXT PRIMARY KEY, created_at TEXT NOT NULL, audio_id TEXT NOT NULL, source TEXT NOT NULL,
    confirmed INTEGER NOT NULL DEFAULT 0, label TEXT NOT NULL, schema_version INTEGER NOT NULL DEFAULT 1, model TEXT)''',
  'CREATE INDEX idx_labels_audio ON voice_labels(audio_id)',
  'CREATE TABLE consents(id TEXT PRIMARY KEY, item TEXT NOT NULL, granted INTEGER NOT NULL, created_at TEXT NOT NULL)',
  '''CREATE TABLE question_log(
    id TEXT PRIMARY KEY, question_id TEXT NOT NULL, entry_id TEXT, skipped INTEGER NOT NULL DEFAULT 0, created_at TEXT NOT NULL)''',
  'CREATE TABLE episodes(session_id TEXT PRIMARY KEY, updated_at TEXT NOT NULL, data TEXT NOT NULL, model TEXT)',
  'CREATE TABLE tags(entry_id TEXT PRIMARY KEY, updated_at TEXT NOT NULL, data TEXT NOT NULL, model TEXT)',
  '''CREATE TABLE people(
    name TEXT PRIMARY KEY, relation TEXT, first_seen TEXT NOT NULL, last_seen TEXT NOT NULL, mentions INTEGER NOT NULL DEFAULT 1,
    closeness INTEGER, personality TEXT, note TEXT)''',
  'CREATE TABLE jobs(entry_id TEXT PRIMARY KEY, status TEXT NOT NULL, error TEXT, updated_at TEXT NOT NULL)',
  '''CREATE TABLE chat(
    id INTEGER PRIMARY KEY AUTOINCREMENT, t INTEGER NOT NULL, who TEXT NOT NULL, kind TEXT NOT NULL,
    text TEXT, audio_id TEXT, meta TEXT)''',
  'CREATE TABLE kv(k TEXT PRIMARY KEY, v TEXT)',
  _behaviorsDdl,
  _evalsDdl,
  _factsDdl,
  _imagesDdl,
];

// 档案：关于这个人的一条条事实（基本信息、喜好、习惯、观点、关系、技能、目标等）。模型提取，可重算。
const _factsDdl = '''CREATE TABLE facts(
    id TEXT PRIMARY KEY, source_id TEXT NOT NULL, created_at TEXT NOT NULL, category TEXT, content TEXT NOT NULL,
    about TEXT, model TEXT)''';

// 截图原件（聊天记录截图等）。文件在 images/年/月/ 下，这里只存路径。
const _imagesDdl = '''CREATE TABLE images(
    id TEXT PRIMARY KEY, created_at TEXT NOT NULL, entry_id TEXT, path TEXT NOT NULL, bytes INTEGER)''';

// 分身测试：AI 扮演本人回的每一句，以及本人的评价（像不像）和改写。
const _evalsDdl = '''CREATE TABLE evals(
    id TEXT PRIMARY KEY, created_at TEXT NOT NULL, role TEXT, incoming TEXT NOT NULL, reply TEXT NOT NULL, inner TEXT,
    liked INTEGER, correction TEXT, model TEXT, context TEXT)''';

// 行为印记：某种状态下的动作、表情、姿态、习惯。由模型从原话里提取，可重算。
// source_id 是来源记录的编号（树洞里是整段对话的编号）。
const _behaviorsDdl = '''CREATE TABLE behaviors(
    id TEXT PRIMARY KEY, source_id TEXT NOT NULL, created_at TEXT NOT NULL, state TEXT, action TEXT NOT NULL,
    category TEXT, body_part TEXT, situation TEXT, model TEXT)''';

const _jsonCols = {'audio_ids', 'label', 'data', 'meta', 'context', 'personality'};

Json _decode(Map<String, Object?> r) {
  final m = Json.from(r);
  for (final k in _jsonCols) {
    final v = m[k];
    if (v is String) {
      try {
        m[k] = jsonDecode(v);
      } catch (_) {}
    }
  }
  return m;
}

class Store {
  late Database db;
  late Directory root;

  /// dir 只在测试里传，用来把数据放到临时目录。
  Future<void> open({Directory? dir}) async {
    root = dir ?? await getApplicationDocumentsDirectory();
    db = await openDatabase(
      p.join(root.path, 'imprint.db'),
      version: 6,
      onCreate: (d, v) async {
        for (final s in _ddl) {
          await d.execute(s);
        }
      },
      onUpgrade: (d, from, to) async {
        if (from < 2) {
          await d.execute('ALTER TABLE entries ADD COLUMN meta TEXT');
          await d.execute(_behaviorsDdl);
        }
        if (from < 3) await d.execute(_evalsDdl);
        if (from < 4) {
          await d.execute(_factsDdl);
          await d.execute(_imagesDdl);
        }
        // 第 5 版：分身的每句回复记下当时设定的情境（背景、心情、状态）
        if (from >= 3 && from < 5) await d.execute('ALTER TABLE evals ADD COLUMN context TEXT');
        // 第 6 版：人物加上亲近程度（1 最生疏 – 10 最亲）、性格、和他怎么聊
        if (from < 6) {
          await d.execute('ALTER TABLE people ADD COLUMN closeness INTEGER');
          await d.execute('ALTER TABLE people ADD COLUMN personality TEXT');
          await d.execute('ALTER TABLE people ADD COLUMN note TEXT');
        }
      },
    );
  }

  Future<List<Json>> _q(String sql, [List<Object?> args = const []]) async =>
      (await db.rawQuery(sql, args)).map(_decode).toList();

  // ---------- 设置 ----------

  Future<String?> kvGet(String k) async {
    final r = await db.query('kv', where: 'k=?', whereArgs: [k]);
    return r.isEmpty ? null : r.first['v'] as String?;
  }

  Future<void> kvSet(String k, String? v) =>
      db.insert('kv', {'k': k, 'v': v}, conflictAlgorithm: ConflictAlgorithm.replace);

  // ---------- 同意记录（只追加，保留变更历史） ----------

  Future<void> setConsent(String item, bool granted) => db.insert(
      'consents', {'id': newId(), 'item': item, 'granted': granted ? 1 : 0, 'created_at': nowIso()});

  Future<Map<String, bool>> consents() async {
    final rows = await _q(
        'SELECT item, granted FROM consents c WHERE id=(SELECT MAX(id) FROM consents WHERE item=c.item)');
    return {for (final r in rows) r['item'] as String: r['granted'] == 1};
  }

  // ---------- 原始层 ----------

  Future<String> insertEntry({
    required String mode,
    String role = 'user',
    String? sessionId,
    String? questionId,
    String? promptText,
    String? saidText,
    String? thoughtText,
    String inputType = 'text',
    List<String> audioIds = const [],
    bool skipped = false,
    String? model,
    Map? meta,
  }) async {
    final id = newId();
    await db.insert('entries', {
      'id': id,
      'created_at': nowIso(),
      'mode': mode,
      'role': role,
      'session_id': sessionId,
      'question_id': questionId,
      'prompt_text': promptText,
      'said_text': saidText,
      'thought_text': thoughtText,
      'input_type': inputType,
      'audio_ids': jsonEncode(audioIds),
      'skipped': skipped ? 1 : 0,
      'model': model,
      'app_version': appVersion,
      'meta': meta == null ? null : jsonEncode(meta),
    });
    return id;
  }

  Future<Json?> getEntry(String id) async {
    final r = await _q('SELECT * FROM entries WHERE id=?', [id]);
    return r.isEmpty ? null : r.first;
  }

  Future<List<Json>> sessionEntries(String sid) =>
      _q('SELECT * FROM entries WHERE session_id=? ORDER BY id', [sid]);

  /// 记录列表，新的在前，带上音频和标注。mode 为空表示全部。
  Future<List<Json>> entries({String? mode, String? beforeId, int limit = 50, bool userOnly = true}) async {
    final where = <String>[];
    final args = <Object?>[];
    if (userOnly) where.add("role='user'");
    if (mode != null) {
      where.add('mode=?');
      args.add(mode);
    }
    if (beforeId != null) {
      where.add('id<?');
      args.add(beforeId);
    }
    final rows = await _q(
        'SELECT * FROM entries ${where.isEmpty ? '' : 'WHERE ${where.join(' AND ')}'} ORDER BY id DESC LIMIT ?',
        [...args, limit]);
    for (final e in rows) {
      await expandAudio(e);
    }
    return rows;
  }

  Future<void> expandAudio(Json e) async {
    final out = <Json>[];
    for (final id in (e['audio_ids'] as List? ?? const [])) {
      final a = await getAudio(id as String);
      if (a != null) {
        a['labels'] = await labels(id);
        out.add(a);
      }
    }
    e['audios'] = out;
  }

  /// 把刚录好的临时文件收进档案：audio/年/月/编号.wav。
  Future<String> saveAudio(File tmp, {required int durationMs, int? sampleRate, int? channels, String? device}) async {
    final id = newId();
    final now = DateTime.now().toUtc();
    final rel = 'audio/${now.year}/${now.month.toString().padLeft(2, '0')}/$id.wav';
    final dest = File(p.join(root.path, rel));
    await dest.parent.create(recursive: true);
    await tmp.copy(dest.path);
    await tmp.delete();
    await db.insert('audio', {
      'id': id,
      'created_at': nowIso(),
      'path': rel,
      'mime': 'audio/wav',
      'bytes': await dest.length(),
      'duration_ms': durationMs,
      'sample_rate': sampleRate,
      'channels': channels,
      'device': device,
    });
    return id;
  }

  Future<Json?> getAudio(String id) async {
    final r = await _q('SELECT * FROM audio WHERE id=?', [id]);
    return r.isEmpty ? null : r.first;
  }

  File audioFile(Json a) => File(p.join(root.path, a['path'] as String));

  Future<void> attachAudio(String audioId, String entryId, {String? group}) => db.update(
      'audio', {'entry_id': entryId, 'variant_group_id': group},
      where: 'id=?', whereArgs: [audioId]);

  Future<void> setTranscript(String audioId, String text, String model) =>
      db.update('audio', {'transcript': text, 'asr_model': model}, where: 'id=?', whereArgs: [audioId]);

  /// 标注只追加：AI 预填和本人确认各存一条，都保留。
  Future<void> addLabel(String audioId, String source, bool confirmed, Map label, {String? model}) =>
      db.insert('voice_labels', {
        'id': newId(),
        'created_at': nowIso(),
        'audio_id': audioId,
        'source': source,
        'confirmed': confirmed ? 1 : 0,
        'label': jsonEncode(label),
        'model': model,
      });

  Future<List<Json>> labels(String audioId) =>
      _q('SELECT * FROM voice_labels WHERE audio_id=? ORDER BY id', [audioId]);

  /// 一段音频当前生效的标注：本人标的优先，其次 AI 猜的；同来源取最新。
  static Json? bestLabel(List<Json> ls) {
    Json? best;
    for (final l in ls) {
      if (l['source'] == 'user' || best == null || best['source'] != 'user') best = l;
    }
    return best;
  }

  /// 彻底删除一条记录：连同音频文件、标注和提取结果。
  Future<void> deleteEntry(String id) async {
    final e = await getEntry(id);
    if (e == null) return;
    for (final aid in (e['audio_ids'] as List? ?? const [])) {
      final a = await getAudio(aid as String);
      if (a != null) {
        final f = audioFile(a);
        if (await f.exists()) await f.delete();
      }
      await db.delete('voice_labels', where: 'audio_id=?', whereArgs: [aid]);
      await db.delete('audio', where: 'id=?', whereArgs: [aid]);
    }
    await db.delete('entries', where: 'id=?', whereArgs: [id]);
    await db.delete('tags', where: 'entry_id=?', whereArgs: [id]);
    await db.delete('jobs', where: 'entry_id=?', whereArgs: [id]);
    await db.delete('behaviors', where: 'source_id=?', whereArgs: [id]);
    await db.delete('facts', where: 'source_id=?', whereArgs: [id]);
    for (final im in await _q('SELECT * FROM images WHERE entry_id=?', [id])) {
      final f = imageFile(im);
      if (await f.exists()) await f.delete();
    }
    await db.delete('images', where: 'entry_id=?', whereArgs: [id]);
    await db.delete('question_log', where: 'entry_id=?', whereArgs: [id]);
    await db.rawDelete("DELETE FROM chat WHERE json_extract(meta,'\$.entry_id')=?", [id]);
    // 内核里这段对话的上下文也一起删，删掉的话不再发给模型
    if (e['session_id'] != null) {
      final k = Directory(p.join(root.path, 'kernel', 'sessions', 'th_${e['session_id']}'));
      if (await k.exists()) await k.delete(recursive: true);
    }
  }

  // ---------- 答题日志 ----------

  Future<void> logQuestion(String qid, String entryId, bool skipped) => db.insert('question_log', {
        'id': newId(),
        'question_id': qid,
        'entry_id': entryId,
        'skipped': skipped ? 1 : 0,
        'created_at': nowIso(),
      });

  Future<List<Json>> questionLogAgg() =>
      _q('SELECT question_id, COUNT(*) AS n, MAX(created_at) AS last FROM question_log GROUP BY question_id');

  // ---------- 提取层 ----------

  Future<Json?> getEpisode(String sid) async {
    final r = await _q('SELECT * FROM episodes WHERE session_id=?', [sid]);
    return r.isEmpty ? null : r.first;
  }

  Future<void> upsertEpisode(String sid, Map data, String model) => db.insert(
      'episodes', {'session_id': sid, 'updated_at': nowIso(), 'data': jsonEncode(data), 'model': model},
      conflictAlgorithm: ConflictAlgorithm.replace);

  Future<List<Json>> episodes() => _q('SELECT * FROM episodes ORDER BY session_id DESC');

  Future<void> upsertTags(String entryId, Map data, String model) => db.insert(
      'tags', {'entry_id': entryId, 'updated_at': nowIso(), 'data': jsonEncode(data), 'model': model},
      conflictAlgorithm: ConflictAlgorithm.replace);

  Future<Json?> tagsFor(String entryId) async {
    final r = await _q('SELECT * FROM tags WHERE entry_id=?', [entryId]);
    return r.isEmpty ? null : r.first;
  }

  Future<List<Json>> allTags() => _q('SELECT * FROM tags ORDER BY entry_id');

  Future<void> touchPeople(dynamic people) async {
    if (people is! List) return;
    for (final x in people) {
      if (x is! Map) continue;
      final name = (x['name'] ?? '').toString().trim();
      if (name.isEmpty) continue;
      final rel = x['relation']?.toString();
      final now = nowIso();
      final n = await db.rawUpdate(
          'UPDATE people SET last_seen=?, mentions=mentions+1, relation=COALESCE(?, relation) WHERE name=?',
          [now, rel, name]);
      if (n == 0) {
        await db.insert('people', {'name': name, 'relation': rel, 'first_seen': now, 'last_seen': now});
      }
    }
  }

  Future<List<Json>> people() => _q('SELECT * FROM people ORDER BY mentions DESC');

  /// 用户亲手填的人物信息：关系、亲近程度、性格、怎么聊。只覆盖这次填了的项。
  Future<void> upsertPerson(Map p) async {
    final name = (p['name'] ?? '').toString().trim();
    if (name.isEmpty) return;
    final now = nowIso();
    final personality = p['personality'] is List && (p['personality'] as List).isNotEmpty ? jsonEncode(p['personality']) : null;
    final n = await db.rawUpdate(
        'UPDATE people SET last_seen=?, relation=COALESCE(?, relation), closeness=COALESCE(?, closeness), '
        'personality=COALESCE(?, personality), note=COALESCE(?, note) WHERE name=?',
        [now, p['relation'], p['closeness'], personality, p['note'], name]);
    if (n == 0) {
      await db.insert('people', {
        'name': name,
        'relation': p['relation'],
        'first_seen': now,
        'last_seen': now,
        'closeness': p['closeness'],
        'personality': personality,
        'note': p['note'],
      });
    }
  }

  /// 用新的提取结果替换某个来源下的行为条目。list 是 [{state, action, category, body_part, trigger}]。
  Future<void> replaceBehaviors(String sourceId, dynamic list, String model, {String? defaultState}) async {
    if (list is! List) return;
    await db.delete('behaviors', where: 'source_id=?', whereArgs: [sourceId]);
    for (final b in list) {
      if (b is! Map) continue;
      final action = (b['action'] ?? '').toString().trim();
      if (action.isEmpty) continue;
      String? str(String k) {
        final v = b[k]?.toString().trim();
        return v == null || v.isEmpty || v == 'null' ? null : v;
      }

      await db.insert('behaviors', {
        'id': newId(),
        'source_id': sourceId,
        'created_at': nowIso(),
        'state': str('state') ?? defaultState,
        'action': action,
        'category': str('category'),
        'body_part': str('body_part'),
        'situation': str('trigger'),
        'model': model,
      });
    }
  }

  Future<List<Json>> behaviors() => _q('SELECT * FROM behaviors ORDER BY id DESC');

  // ---------- 档案 ----------

  /// 用新的提取结果替换某个来源下的档案条目。list 是 [{category, content, about}]。
  Future<void> replaceFacts(String sourceId, dynamic list, String model) async {
    if (list is! List) return;
    await db.delete('facts', where: 'source_id=?', whereArgs: [sourceId]);
    for (final x in list) {
      if (x is! Map) continue;
      final content = (x['content'] ?? '').toString().trim();
      if (content.isEmpty) continue;
      final about = x['about']?.toString().trim();
      await db.insert('facts', {
        'id': newId(),
        'source_id': sourceId,
        'created_at': nowIso(),
        'category': x['category']?.toString(),
        'content': content,
        'about': about == null || about.isEmpty || about == 'null' ? null : about,
        'model': model,
      });
    }
  }

  Future<List<Json>> facts() => _q('SELECT * FROM facts ORDER BY id DESC');

  // ---------- 截图 ----------

  /// 把选好的图片收进档案：images/年/月/编号.jpg。
  Future<String> saveImage(File src) async {
    final id = newId();
    final now = DateTime.now().toUtc();
    final ext = p.extension(src.path).isEmpty ? '.jpg' : p.extension(src.path).toLowerCase();
    final rel = 'images/${now.year}/${now.month.toString().padLeft(2, '0')}/$id$ext';
    final dest = File(p.join(root.path, rel));
    await dest.parent.create(recursive: true);
    await src.copy(dest.path);
    await db.insert('images', {'id': id, 'created_at': nowIso(), 'path': rel, 'bytes': await dest.length()});
    return id;
  }

  Future<Json?> getImage(String id) async {
    final r = await _q('SELECT * FROM images WHERE id=?', [id]);
    return r.isEmpty ? null : r.first;
  }

  File imageFile(Json im) => File(p.join(root.path, im['path'] as String));

  Future<void> attachImage(String imageId, String entryId) =>
      db.update('images', {'entry_id': entryId}, where: 'id=?', whereArgs: [imageId]);

  // ---------- 分身测试 ----------

  Future<String> addEval(
      {required String role, required String incoming, required String reply, String? inner, String? model, Map? context}) async {
    final id = newId();
    await db.insert('evals', {
      'id': id,
      'created_at': nowIso(),
      'role': role,
      'incoming': incoming,
      'reply': reply,
      'inner': inner,
      'model': model,
      'context': context == null ? null : jsonEncode(context),
    });
    return id;
  }

  Future<Json?> getEval(String id) async {
    final r = await _q('SELECT * FROM evals WHERE id=?', [id]);
    return r.isEmpty ? null : r.first;
  }

  Future<void> rateEval(String id, bool liked, {String? correction}) => db.update(
      'evals', {'liked': liked ? 1 : 0, if (correction != null) 'correction': correction},
      where: 'id=?', whereArgs: [id]);

  /// [评过的条数, 其中像我的条数]
  Future<List<int>> evalScore() async {
    final r = (await _q('SELECT COUNT(liked) AS n, COALESCE(SUM(liked),0) AS y FROM evals')).first;
    return [r['n'] as int, r['y'] as int];
  }

  Future<void> setJob(String entryId, String status, [String? error]) => db.insert(
      'jobs', {'entry_id': entryId, 'status': status, 'error': error, 'updated_at': nowIso()},
      conflictAlgorithm: ConflictAlgorithm.replace);

  Future<List<Json>> openJobs() => _q("SELECT * FROM jobs WHERE status!='done' ORDER BY entry_id");

  // ---------- 聊天窗口 ----------

  Future<int> addChat(String who, String kind, {String? text, String? audioId, Map? meta, int? t}) => db.insert('chat', {
        't': t ?? DateTime.now().millisecondsSinceEpoch,
        'who': who,
        'kind': kind,
        'text': text,
        'audio_id': audioId,
        'meta': meta == null ? null : jsonEncode(meta),
      });

  Future<void> updateChatMeta(int id, Map meta) =>
      db.update('chat', {'meta': jsonEncode(meta)}, where: 'id=?', whereArgs: [id]);

  /// 聊天记录，新的在前。
  Future<List<Json>> chatPage({int? beforeId, int limit = 40}) => beforeId == null
      ? _q('SELECT * FROM chat ORDER BY id DESC LIMIT ?', [limit])
      : _q('SELECT * FROM chat WHERE id<? ORDER BY id DESC LIMIT ?', [beforeId, limit]);

  // ---------- 统计 ----------

  Future<Json> stats() async {
    final entries = await _q("SELECT mode, question_id, skipped FROM entries WHERE role='user'");
    final byMode = <String, int>{};
    final byDim = <String, int>{};
    for (final e in entries) {
      byMode[e['mode']] = (byMode[e['mode']] ?? 0) + 1;
      final q = e['question_id'] as String?;
      if (q != null && q.isNotEmpty && e['skipped'] == 0) byDim[q[0]] = (byDim[q[0]] ?? 0) + 1;
    }
    final audios = await _q('SELECT id, duration_ms, bytes FROM audio');
    final ls = await _q('SELECT audio_id, source, label FROM voice_labels ORDER BY id');
    final byAudio = <String, List<Json>>{};
    for (final l in ls) {
      byAudio.putIfAbsent(l['audio_id'] as String, () => []).add(l);
    }
    var ms = 0, bytes = 0, labeled = 0;
    final cover = <String, Map<String, List<int>>>{}; // 心情 -> 对象 -> [段数, 毫秒]
    for (final a in audios) {
      final d = (a['duration_ms'] as int?) ?? 0;
      ms += d;
      bytes += (a['bytes'] as int?) ?? 0;
      final best = bestLabel(byAudio[a['id']] ?? const []);
      if (best == null || best['label'] is! Map) continue;
      labeled++;
      final label = best['label'] as Map;
      final who = (label['addressee'] ?? '未标').toString();
      for (final m in (label['mood'] as List? ?? const [])) {
        final c = cover.putIfAbsent(m.toString(), () => {}).putIfAbsent(who, () => [0, 0]);
        c[0]++;
        c[1] += d;
      }
    }
    return {
      'entries': entries.length,
      'by_mode': byMode,
      'by_dimension': byDim,
      'audio': {'clips': audios.length, 'ms': ms, 'bytes': bytes, 'labeled': labeled},
      'coverage': cover,
      'episodes': (await _q('SELECT COUNT(*) AS n FROM episodes')).first['n'],
      'open_jobs': (await openJobs()).length,
      'db_bytes': await File(db.path).length(),
    };
  }

  // ---------- 导出和清空 ----------

  Future<List<Json>> dump(String table, String order) => _q('SELECT * FROM $table ORDER BY $order');

  Future<void> wipeAll() async {
    for (final t in [
      'entries', 'audio', 'voice_labels', 'consents', 'question_log', 'episodes', 'tags', 'people', 'jobs', 'chat', 'behaviors', 'evals', 'facts', 'images'
    ]) {
      await db.delete(t);
    }
    await db.delete('kv', where: "k IN ('flow','sid','auto_day','now')");
    for (final name in ['audio', 'images', 'kernel']) {
      final d = Directory(p.join(root.path, name));
      if (await d.exists()) await d.delete(recursive: true);
    }
  }
}
