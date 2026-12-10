// 业务逻辑：树洞、答题、后台分析、导出。界面只调这里，不直接碰模型。
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'db.dart';
import 'kernel.dart';
import 'llm.dart';

const dims = {
  'A': '表达习惯', 'B': '对不同的人', 'C': '嘴上和心里', 'D': '做决定',
  'E': '情绪', 'F': '价值和取舍', 'G': '经历和故事', 'H': '状态和声音', 'I': '行为和肢体',
};
const modeNames = {'treehole': '树洞', 'daily': '每日一问', 'behavior': '行为', 'dubbing': '配音', 'variant': '多种语气', 'screenshot': '截图', 'correction': '纠正分身'};

class Clip {
  Clip(this.audioId, [this.label]);
  final String audioId;
  Map? label;
  Map toJson() => {'audio_id': audioId, 'label': label};
  static Clip fromJson(Map m) => Clip(m['audio_id'] as String, m['label'] as Map?);
}

class Engine {
  Engine(this.store, this.cfg);
  final Store store;
  final Settings cfg;
  List<Json> questions = [];

  Future<void> init() async {
    final raw = jsonDecode(await rootBundle.loadString('assets/questions.json')) as List;
    questions = raw.map((e) => Json.from(e as Map)).toList();
  }

  // ---------- 语音转文字 ----------

  /// 没配置转写服务时返回 null；已有转写直接返回。
  Future<String?> transcribe(String audioId) async {
    final a = await store.getAudio(audioId);
    if (a == null) return null;
    if (a['transcript'] is String) return a['transcript'] as String;
    if (!cfg.hasAsr) return null;
    final text = await transcribeFile(cfg, store.audioFile(a));
    await store.setTranscript(audioId, text, cfg.asrModel);
    return text;
  }

  // ---------- 情境：心情、状态、场景 ----------
  // 同一句话，累的时候和开心的时候说出来不一样。记录和扮演都要带上当时的情境，否则以后没法还原。
  // 情境是一个 Map：mood（心情）、state（身体和精力状态）、scene（场景或背景），三项都可以没有。

  static List<String> _ctxList(Object? v) => [
        for (final x in (v is List ? v : [v]))
          if (x != null && x.toString().trim().isNotEmpty) x.toString().trim()
      ];

  /// 写全的说法：「心情：烦｜状态：很累｜场景：加班到十点，在地铁上」
  static String ctxText(Map? c, {String sep = '｜'}) {
    if (c == null) return '';
    final mood = _ctxList(c['mood']), state = _ctxList(c['state']), scene = _ctxList(c['scene']);
    return [
      if (scene.isNotEmpty) '场景：${scene.join('，')}',
      if (mood.isNotEmpty) '心情：${mood.join('、')}',
      if (state.isNotEmpty) '状态：${state.join('、')}',
    ].join(sep);
  }

  /// 短标签：「烦 · 很累 · 加班到十点，在地铁上」
  static String ctxShort(Map? c, {int sceneMax = 24}) {
    if (c == null) return '';
    final scene = _ctxList(c['scene']).join('，');
    return [
      ..._ctxList(c['mood']),
      ..._ctxList(c['state']),
      if (scene.isNotEmpty) scene.length > sceneMax ? '${scene.substring(0, sceneMax)}…' : scene,
    ].join(' · ');
  }

  static Json? _ctxClean(Map? c) {
    if (c == null) return null;
    final out = <String, dynamic>{
      for (final k in const ['mood', 'state', 'scene'])
        if (_ctxList(c[k]).isNotEmpty) k: k == 'scene' ? _ctxList(c[k]).join('，') : _ctxList(c[k]),
    };
    return out.isEmpty ? null : out;
  }

  /// 一条记录带的情境：题目或分身设定的情境优先，其次是记录时用户自己标的"此刻"。
  static Map? entryCtx(Json e) {
    final m = e['meta'];
    if (m is! Map) return null;
    final own = _ctxClean(m);
    return own ?? (m['now'] is Map ? m['now'] as Map : null);
  }

  static const _nowTtlMs = 3 * 60 * 60 * 1000;

  /// 用户标的"此刻"：心情、状态、在哪。三小时内有效，过了就当没标，免得旧状态一直挂着。
  Future<Json?> now() async {
    final s = await store.kvGet('now');
    if (s == null) return null;
    final m = Json.from(jsonDecode(s) as Map);
    if (DateTime.now().millisecondsSinceEpoch - (m['at'] as int? ?? 0) > _nowTtlMs) return null;
    return _ctxClean(m);
  }

  Future<void> setNow(Map? ctx) async {
    final c = _ctxClean(ctx);
    await store.kvSet('now', c == null ? null : jsonEncode({...c, 'at': DateTime.now().millisecondsSinceEpoch}));
  }

  // ---------- 对象：对面是谁、多亲、什么性格 ----------
  // 同样是朋友，有亲有疏，性格也各不相同，他对每个人说话的方式都不一样。
  // 对象是一个 Map：name、relation、closeness（1 最生疏 – 10 最亲）、personality（列表）、note（和他怎么聊）。

  static String closenessText(Object? c) {
    final n = c is num ? c.round() : int.tryParse('$c');
    if (n == null) return '';
    return n <= 2 ? '很生疏' : n <= 4 ? '不太熟' : n <= 6 ? '一般熟' : n <= 8 ? '很熟' : '最亲近的那种';
  }

  static Json? personClean(Map? p) {
    if (p == null) return null;
    final c = p['closeness'];
    final n = c is num ? c.round() : int.tryParse('$c');
    final out = <String, dynamic>{
      for (final k in const ['name', 'relation', 'note'])
        if ((p[k] ?? '').toString().trim().isNotEmpty) k: p[k].toString().trim(),
      if (n != null) 'closeness': n.clamp(1, 10),
      if (_ctxList(p['personality']).isNotEmpty) 'personality': _ctxList(p['personality']),
    };
    return out.isEmpty ? null : out;
  }

  /// 写全：「小李，朋友，亲近程度 8/10（很熟）；性格：爱开玩笑、嘴损；和他聊天：互损」
  static String personText(Map? p) {
    final c = personClean(p);
    if (c == null) return '';
    return [
      [
        if (c['name'] != null) c['name'],
        if (c['relation'] != null) c['relation'],
        if (c['closeness'] != null) '亲近程度 ${c['closeness']}/10（${closenessText(c['closeness'])}）',
      ].join('，'),
      if (c['personality'] != null) '性格：${(c['personality'] as List).join('、')}',
      if (c['note'] != null) '和他聊天：${c['note']}',
    ].where((s) => s.isNotEmpty).join('；');
  }

  /// 短标签：「朋友小李（亲近 8/10、爱开玩笑）」
  static String personBrief(Map? p) {
    final c = personClean(p);
    if (c == null) return '别人';
    final head = '${c['relation'] ?? ''}${c['name'] ?? ''}';
    final tail = [
      if (c['closeness'] != null) '亲近 ${c['closeness']}/10',
      ...(c['personality'] as List? ?? const []).take(3),
    ].join('、');
    return '${head.isEmpty ? '别人' : head}${tail.isEmpty ? '' : '（$tail）'}';
  }

  Future<void> savePerson(Map? p) async {
    final c = personClean(p);
    if (c != null) await store.upsertPerson(c);
  }

  // ---------- AI 出题 ----------

  /// 让模型按已有的数据出一道带情境的题：场面、设定的心情和状态、问他会怎么回。
  /// 没配模型返回 null；模型出错会抛出，调用方退回题库。
  Future<Json?> aiQuestion() async {
    if (!cfg.hasLlm) return null;
    final dimN = <String, int>{};
    for (final l in await store.questionLogAgg()) {
      final q = l['question_id'] as String;
      dimN[q[0]] = (dimN[q[0]] ?? 0) + (l['n'] as int);
    }
    final recent = [
      for (final e in await store.entries(limit: 40))
        if (e['prompt_text'] is String && e['mode'] != 'correction') (e['prompt_text'] as String).replaceAll('\n', ' ')
    ].take(15).toList();
    final facts = (await store.facts()).take(25).map((f) => '${f['content']}').toList();
    final people = (await store.people()).take(12).map(personBrief).toList();
    final v = await chatJson(cfg, questionPrompt(), [
      {
        'role': 'user',
        'content': '已答题数：${dims.entries.map((e) => '${e.key} ${e.value} ${dimN[e.key] ?? 0}').join('；')}\n'
            '关于他已知的事实：${facts.isEmpty ? '（还没有）' : facts.join('；')}\n'
            '他生活里的人：${people.isEmpty ? '（还没有）' : people.join('、')}\n'
            '最近问过的题：${recent.isEmpty ? '（还没有）' : recent.map((r) => '\n- ${_clip(r)}').join()}'
      }
    ]);
    final text = (v['question'] ?? '').toString().trim();
    final scene = (v['scene'] ?? '').toString().trim();
    if (text.isEmpty || scene.isEmpty) throw Exception('模型没出成题');
    var dim = (v['dimension'] ?? '').toString().trim().toUpperCase();
    dim = dim.isEmpty ? '' : dim[0];
    if (!dims.containsKey(dim)) {
      dim = (dims.keys.toList()..sort((a, b) => (dimN[a] ?? 0).compareTo(dimN[b] ?? 0))).first;
    }
    final ctx = _ctxClean({'scene': scene, 'mood': v['mood'], 'state': v['state']})!;
    return {
      'id': '$dim-ai-${newId()}',
      'dimension': dim,
      'kind': '情境',
      'voice': false,
      'retest': false,
      'ai': true,
      'text': text,
      ...ctx,
    };
  }

  // ---------- 多轮对话：上下文的裁剪和压缩 ----------

  static const _clipChars = 800; // 单条消息发给模型时最多带这么多字
  static const _extractKeep = 30; // 后台整理时最多看最近这么多条

  /// 最近一轮对话里，内核实际发给模型的消息数和会话总消息数（没走内核时为 null）。
  List<int>? lastContext;

  Future<void> _bg = Future.value();

  /// 等后台的整理做完。界面一般不用等；测试和需要马上读结果的地方用。
  Future<void> idle() => _bg;

  Directory get kernelDir => Directory(p.join(store.root.path, 'kernel'));

  String _clip(String s) => s.length > _clipChars ? '${s.substring(0, _clipChars)}…' : s;

  /// 一轮对话。优先交给内核 AgentKernel：消息日志它全留着，发给模型的只有最近 retain 轮，
  /// 更早的靠 summary 这段摘要带着。内核用不了时，自己按同样的办法裁剪后直接请求。
  /// history 是到目前为止的完整往来，最后一条是这次的话。
  Future<Json> _converse({
    required String session,
    required String system,
    required List<Map<String, String>> history,
    String? summary,
    int trigger = 16,
    int retain = 5,
  }) async {
    final base = Kernel.baseFor(cfg.llmBase);
    if (base != null && await Kernel.ready()) {
      final r = await Kernel.call({
        'op': 'chat',
        'data_dir': kernelDir.path,
        'session_id': session,
        'provider': {'base_url': base, 'api_key': cfg.llmKey, 'model': cfg.llmModel},
        'system_prompt': system,
        'message': history.last['content'],
        'seed': summary,
        'trim': {'trigger': trigger, 'retain': retain},
        'timeout_s': 90,
      });
      if (r['ok'] != true) throw Exception('${r['error']}');
      lastContext = [r['context_messages'] as int? ?? 0, r['total_messages'] as int? ?? 0];
      final content = (r['content'] ?? '').toString().trim();
      try {
        return parseModelJson(content);
      } on FormatException {
        // 模型没按 JSON 回、直接说了话：就把这段话当回复用，不让对话断掉
        if (content.isEmpty || content.startsWith('{')) throw Exception('模型这次没回完整，再发一次试试');
        return {'_text': content};
      }
    }
    lastContext = null;
    final keep = retain * 2 + 1;
    final clipped = history.length > keep;
    return chatJson(cfg, system, [
      if (clipped && summary != null) {'role': 'system', 'content': summary},
      ...(clipped ? history.sublist(history.length - keep) : history),
    ]);
  }

  /// 清掉内核里用不着的会话（只留 keep）。树洞换了新话题、分身对话结束时调用。
  Future<void> _dropKernelSessions(String prefix, {String? keep}) async {
    final d = Directory(p.join(kernelDir.path, 'sessions'));
    if (!await d.exists()) return;
    await for (final f in d.list()) {
      final name = p.basename(f.path);
      if (f is Directory && name.startsWith(prefix) && name != keep) await f.delete(recursive: true);
    }
  }

  // ---------- 树洞 ----------

  Future<List<Map<String, String>>> _sessionMessages(String sid) async {
    final out = <Map<String, String>>[];
    for (final e in await store.sessionEntries(sid)) {
      final role = e['role'] == 'assistant' ? 'assistant' : 'user';
      if (e['said_text'] is String) {
        out.add({'role': role, 'content': _clip(e['said_text'] as String)});
      } else if (e['thought_text'] is String) {
        out.add({'role': role, 'content': '（心里话，没说出口）${_clip(e['thought_text'] as String)}'});
      }
    }
    return out;
  }

  /// 一段树洞对话到目前为止整理出的要素，写成几行字。对话被裁短以后靠它带着前文。
  String? _episodeSummary(Json? ep) {
    final d = ep?['data'];
    if (d is! Map) return null;
    final lines = <String>[
      for (final (k, name) in const [
        ('what_happened', '发生了什么'),
        ('what_i_said', '他说了或做了什么'),
        ('feeling', '当时的心情'),
        ('inner_thought', '心里其实怎么想'),
        ('setting', '场合'),
      ])
        if (d[k] is String && (d[k] as String).trim().isNotEmpty) '$name：${d[k]}',
    ];
    final people = [
      for (final x in (d['people'] as List? ?? const []))
        if (x is Map && x['name'] != null) '${x['name']}${x['relation'] != null ? '（${x['relation']}）' : ''}',
    ];
    if (people.isNotEmpty) lines.add('提到的人：${people.join('、')}');
    return lines.isEmpty ? null : '到目前为止整理出的要素（是更早的对话的摘要）：\n${lines.join('\n')}';
  }

  /// 树洞里说一句。记录一定先落盘；模型不可用时如实返回原因，不编造回复。
  /// 回复只管聊天，尽快回来；事件要素、行为、事实、语气标注放到后台整理（idle() 可以等它做完）。
  /// 返回：session_id、entry_id、text（文字或转写）、reply、reason、asr_error、crisis。
  Future<Json> treehole({String? sessionId, String? text, String? audioId, bool thought = false}) async {
    final out = <String, dynamic>{'reply': null};
    final typed = text != null && text.trim().isNotEmpty;
    String? content = typed ? text.trim() : null;
    if (audioId != null && content == null) {
      try {
        content = await transcribe(audioId);
      } catch (e) {
        out['asr_error'] = '$e';
      }
    }
    final sid = sessionId ?? newId();
    final nowCtx = await now();
    final eid = await store.insertEntry(
      mode: 'treehole',
      sessionId: sid,
      meta: nowCtx == null ? null : {'now': nowCtx},
      saidText: thought ? null : content,
      thoughtText: thought ? content : null,
      inputType: audioId == null ? 'text' : (typed ? 'text_with_voice' : 'voice'),
      audioIds: [?audioId],
    );
    if (audioId != null) await store.attachAudio(audioId, eid);
    await store.setJob(eid, 'pending');
    out.addAll({'session_id': sid, 'entry_id': eid, 'text': content});
    if (content == null) return out..['reason'] = 'no_transcript';
    if (!cfg.hasLlm) return out..['reason'] = 'llm_not_configured';

    if (sessionId == null) await _dropKernelSessions('th_', keep: 'th_$sid');
    final prev = await store.getEpisode(sid);
    final followups = (prev?['data'] is Map ? (prev!['data'] as Map)['followups'] as int? : null) ?? 0;
    try {
      final v = await _converse(
        session: 'th_$sid',
        system: treeholePrompt(followups, now: ctxText(nowCtx, sep: '；')),
        history: await _sessionMessages(sid),
        summary: _episodeSummary(prev),
      );
      final reply = (v['reply'] ?? v['_text'] ?? '').toString().trim();
      if (reply.isEmpty) throw Exception('模型返回里没有 reply');
      await store.insertEntry(mode: 'treehole', role: 'assistant', sessionId: sid, saidText: reply, model: cfg.llmModel);
      final asked = v['asked_followup'] == true || (v['_text'] != null && RegExp(r'[?？]\s*$').hasMatch(reply));
      // 后台的整理可能刚写过这条，重新读出来只动这两个字段
      final cur = await store.getEpisode(sid);
      final ep = cur?['data'] is Map ? Json.from(cur!['data'] as Map) : <String, dynamic>{};
      ep['followups'] = followups + (asked ? 1 : 0);
      ep['crisis'] = v['crisis'] == true || ep['crisis'] == true;
      await store.upsertEpisode(sid, ep, cfg.llmModel);
      out['reply'] = reply;
      out['crisis'] = v['crisis'] == true;
    } catch (e) {
      await store.setJob(eid, 'error', '$e');
      out['reason'] = 'llm_error';
      out['error'] = '$e';
      return out;
    }
    _bg = _bg.then((_) async {
      try {
        await _extractSession(sid, audioId: audioId);
        await store.setJob(eid, 'done');
      } catch (e) {
        await store.setJob(eid, 'error', '$e');
      }
    });
    return out;
  }

  /// 整理一段树洞对话：事件要素、行为、事实，以及最新这条语音的语气标注。
  /// 对话太长时只看最近的部分，更早的内容用上次整理的结果带着（这就是压缩）。
  /// 没有可整理的内容时返回 false。
  Future<bool> _extractSession(String sid, {List<String> extra = const [], String? audioId}) async {
    final all = await _sessionMessages(sid)
      ..addAll(extra.map((t) => {'role': 'user', 'content': _clip(t)}));
    if (all.isEmpty) return false;
    final clipped = all.length > _extractKeep;
    final msgs = clipped ? all.sublist(all.length - _extractKeep) : all;
    var content = msgs.map((m) => '${m['role'] == 'user' ? '用户' : 'AI'}：${m['content']}').join('\n');
    if (clipped) {
      final prev = await store.getEpisode(sid);
      final d = prev?['data'] is Map ? prev!['data'] as Map : const {};
      final known = {
        'episode': {
          for (final k in const ['what_happened', 'what_i_said', 'feeling', 'inner_thought', 'people', 'setting'])
            if (d[k] != null) k: d[k],
        },
        'behaviors': [
          for (final b in await store.behaviors())
            if (b['source_id'] == sid)
              {'state': b['state'], 'action': b['action'], 'category': b['category'], 'body_part': b['body_part'], 'trigger': b['trigger']},
        ],
        'facts': [
          for (final f in await store.facts())
            if (f['source_id'] == sid) {'category': f['category'], 'content': f['content'], 'about': f['about']},
        ],
      };
      content = '之前已整理出的内容：\n${jsonEncode(known)}\n\n最近的对话：\n$content';
    }
    final v = await chatJson(cfg, extractPrompt(), [
      {'role': 'user', 'content': content}
    ]);
    final ep = v['episode'] is Map ? Map<String, dynamic>.from(v['episode'] as Map) : Map<String, dynamic>.from(v);
    // 聊天那边可能刚更新过补问次数，以库里最新的为准
    final cur = await store.getEpisode(sid);
    final curData = cur?['data'] is Map ? cur!['data'] as Map : const {};
    ep['followups'] = curData['followups'] ?? 0;
    ep['crisis'] = v['crisis'] == true || curData['crisis'] == true;
    await store.upsertEpisode(sid, ep, cfg.llmModel);
    await store.touchPeople(ep['people']);
    await store.replaceBehaviors(sid, v['behaviors'] ?? ep['behaviors'], cfg.llmModel);
    await store.replaceFacts(sid, v['facts'], cfg.llmModel);
    if (audioId != null && v['label'] is Map && !(await store.labels(audioId)).any((l) => l['source'] == 'ai')) {
      await store.addLabel(audioId, 'ai', false, v['label'] as Map, model: cfg.llmModel);
    }
    return true;
  }

  // ---------- 每日一问 ----------

  /// 选下一题：没答过的题里先出答得最少的方面；全答过了就重问最久没答的。
  Future<Json?> nextQuestion() async {
    if (questions.isEmpty) return null;
    final last = <String, String>{};
    final dimN = <String, int>{};
    for (final l in await store.questionLogAgg()) {
      final q = l['question_id'] as String;
      dimN[q[0]] = (dimN[q[0]] ?? 0) + (l['n'] as int);
      last[q] = l['last'] as String;
    }
    final fresh = questions.where((q) => !last.containsKey(q['id'])).toList();
    if (fresh.isNotEmpty) {
      fresh.sort((a, b) {
        final c = (dimN[a['dimension']] ?? 0).compareTo(dimN[b['dimension']] ?? 0);
        return c != 0 ? c : (a['id'] as String).compareTo(b['id'] as String);
      });
      return {...fresh.first, 'retest': false};
    }
    final all = [...questions]..sort((a, b) => last[a['id']]!.compareTo(last[b['id']]!));
    return {...all.first, 'retest': true};
  }

  /// 存一条回答（或跳过）。questionId 为空时是自由配音 / 多种语气，用 mode 指明。
  /// 配了模型时顺带分析并返回模型的一句回应（reply），否则 reply 为 null。
  Future<Json> answer({
    String? questionId,
    String? mode,
    String? promptText,
    String? said,
    String? thought,
    List<Clip> clips = const [],
    bool skipped = false,
    Map? meta,
  }) async {
    final q = questionId == null ? null : questions.where((x) => x['id'] == questionId).firstOrNull; // AI 出的题不在题库里
    final m = mode ?? (q?['kind'] == '配音' ? 'dubbing' : q?['kind'] == '多版本' ? 'variant' : 'daily');
    final hasText = (said ?? '').isNotEmpty || (thought ?? '').isNotEmpty;
    final ids = clips.map((c) => c.audioId).toList();
    final nowCtx = skipped ? null : await now();
    if (nowCtx != null) meta = {...?meta, 'now': nowCtx};
    final eid = await store.insertEntry(
      mode: m,
      questionId: questionId,
      promptText: q?['text'] as String? ?? promptText,
      saidText: (said ?? '').isEmpty ? null : said,
      thoughtText: (thought ?? '').isEmpty ? null : thought,
      inputType: ids.isEmpty ? 'text' : (hasText ? 'text_with_voice' : 'voice'),
      audioIds: ids,
      skipped: skipped,
      meta: meta,
    );
    for (final c in clips) {
      await store.attachAudio(c.audioId, eid, group: clips.length > 1 ? eid : null);
      if (c.label != null) await store.addLabel(c.audioId, 'user', true, c.label!);
    }
    if (questionId != null) await store.logQuestion(questionId, eid, skipped);
    String? reply;
    if (!skipped) {
      await store.setJob(eid, 'pending');
      try {
        reply = await processJob(eid);
      } catch (_) {
        // 分析失败不影响记录本身，任务留着以后补跑
      }
    }
    return {'entry_id': eid, 'reply': reply};
  }

  // ---------- 截图 ----------

  /// 存一组截图和当时的内心想法。只落盘，不等分析；分析由调用方另外触发 processJob。
  Future<String> saveShot(List<String> imageIds, String? thought, {Map? person}) async {
    final who = personClean(person);
    await savePerson(who);
    final eid = await store.insertEntry(
      mode: 'screenshot',
      thoughtText: thought == null || thought.trim().isEmpty ? null : thought.trim(),
      inputType: 'image',
      meta: {'image_ids': imageIds, if (who != null) 'person': who},
    );
    for (final id in imageIds) {
      await store.attachImage(id, eid);
    }
    await store.setJob(eid, 'pending');
    return eid;
  }

  // ---------- 后台分析 ----------

  /// 分析一条记录：补转写，然后分类（答题）或提取要素（树洞）。
  /// 模型没配置时任务保持待处理。答题类返回模型的一句回应。
  Future<String?> processJob(String entryId) async {
    try {
      return await _runJob(entryId);
    } catch (e) {
      await store.setJob(entryId, 'error', '$e');
      rethrow;
    }
  }

  Future<String?> _runJob(String entryId) async {
    final e = await store.getEntry(entryId);
    if (e == null) {
      await store.setJob(entryId, 'done', '记录已删除');
      return null;
    }
    final audioIds = (e['audio_ids'] as List).cast<String>();
    final transcripts = <String>[];
    for (final aid in audioIds) {
      final t = await transcribe(aid);
      if (t != null) transcripts.add(t);
    }
    if (!cfg.hasLlm) return null;
    final mode = e['mode'] as String;
    String? reply;
    if (mode == 'screenshot') {
      // 把截图和他补充的想法一起发给能看图的模型
      final ids = ((e['meta'] as Map?)?['image_ids'] as List? ?? const []).cast<String>();
      final parts = <Map<String, dynamic>>[
        {'type': 'text', 'text': '他补充的内心想法：${e['thought_text'] ?? '（没有补充）'}'}
      ];
      final who = personClean((e['meta'] as Map?)?['person'] as Map?);
      if (who != null) parts[0]['text'] = '${parts[0]['text']}\n对方是（用户自己选的，以此为准）：${personText(who)}';
      for (final id in ids) {
        final im = await store.getImage(id);
        if (im == null) continue;
        final f = store.imageFile(im);
        if (!await f.exists()) continue;
        final mime = f.path.toLowerCase().endsWith('.png') ? 'image/png' : 'image/jpeg';
        parts.add({
          'type': 'image_url',
          'image_url': {'url': 'data:$mime;base64,${base64Encode(await f.readAsBytes())}'}
        });
      }
      if (parts.length == 1) {
        await store.setJob(entryId, 'done', '截图文件已不存在');
        return null;
      }
      final model = cfg.visionModelOrDefault;
      final v = await chatJson(cfg, screenshotPrompt(), [
        {'role': 'user', 'content': parts}
      ], model: model);
      final r = (v.remove('reply') ?? '').toString().trim();
      if (who != null) v['counterpart'] = {...(v['counterpart'] is Map ? v['counterpart'] as Map : const {}), ...who};
      await store.upsertTags(entryId, v, model);
      final cp = v['counterpart'];
      await store.touchPeople([if (cp is Map && cp['name'] != null) cp, ...(v['people'] as List? ?? const [])]);
      await store.replaceBehaviors(entryId, v['behaviors'], model);
      await store.replaceFacts(entryId, v['facts'], model);
      await store.setJob(entryId, 'done');
      return r.isEmpty ? null : r;
    }
    if (mode == 'treehole') {
      final sid = e['session_id'] as String?;
      if (sid == null) return null;
      final hasText = e['said_text'] != null || e['thought_text'] != null;
      if (!await _extractSession(sid, extra: hasText ? const [] : transcripts)) return null;
    } else {
      final said = e['said_text'] as String? ?? (transcripts.isEmpty ? null : transcripts.join('\n'));
      if (said == null && e['thought_text'] == null) return null; // 只有音频且没有转写
      final state = e['meta'] is Map ? ((e['meta'] as Map)['state'] as List?)?.join('、') : null;
      final content = '题目：${e['prompt_text'] ?? ''}\n${state == null ? '' : '状态：$state\n'}'
          '${mode == 'behavior' ? '用户的描述' : '说出口的话'}：${said ?? '（未填）'}\n心里想的：${e['thought_text'] ?? '（未填）'}';
      final v = await chatJson(cfg, classifyPrompt(), [
        {'role': 'user', 'content': content}
      ]);
      final r = (v.remove('reply') ?? '').toString().trim();
      if (r.isNotEmpty) reply = r;
      await store.upsertTags(entryId, v, cfg.llmModel);
      await store.touchPeople(v['people']);
      await store.replaceBehaviors(entryId, v['behaviors'], cfg.llmModel, defaultState: state);
      await store.replaceFacts(entryId, v['facts'], cfg.llmModel);
      // 多种语气的每段语气不同，文字分不出来，不做 AI 预填
      if (mode != 'variant' && v['label'] is Map) {
        for (final aid in audioIds) {
          if (!(await store.labels(aid)).any((l) => l['source'] == 'ai')) {
            await store.addLabel(aid, 'ai', false, v['label'] as Map, model: cfg.llmModel);
          }
        }
      }
    }
    await store.setJob(entryId, 'done');
    return reply;
  }

  /// 补跑所有没完成的分析。返回 [尝试数, 失败数, 剩余数]。
  Future<List<int>> reprocess() async {
    final jobs = await store.openJobs();
    var failed = 0;
    for (final j in jobs) {
      try {
        await processJob(j['entry_id'] as String);
      } catch (_) {
        failed++;
      }
    }
    return [jobs.length, failed, (await store.openJobs()).length];
  }

  // ---------- 标签汇总（印记页用） ----------

  /// 把所有分类结果汇总成词频：口头禅、情绪、主题。
  Future<Map<String, Map<String, int>>> tagCounts() async {
    final out = {'phrases': <String, int>{}, 'emotions': <String, int>{}, 'topics': <String, int>{}, 'dimensions': <String, int>{}};
    for (final t in await store.allTags()) {
      final d = t['data'];
      if (d is! Map) continue;
      for (final k in out.keys) {
        for (final x in (d[k] as List? ?? const [])) {
          final s = x.toString().trim();
          if (s.isNotEmpty) out[k]![s] = (out[k]![s] ?? 0) + 1;
        }
      }
    }
    return out;
  }

  // ---------- 分身：用采集到的数据扮演本人 ----------

  /// 把本机数据拼成一份人格档案（纯文字），给模型扮演用。控制在几千字以内。
  Future<String> personaProfile() async {
    String cut(Object? s, [int n = 140]) {
      final t = (s ?? '').toString().replaceAll('\n', ' ').trim();
      return t.length > n ? '${t.substring(0, n)}…' : t;
    }

    final b = StringBuffer();
    final counts = await tagCounts();
    List<String> top(String k, int n) =>
        ((counts[k] ?? {}).entries.toList()..sort((x, y) => y.value.compareTo(x.value))).take(n).map((e) => e.key).toList();
    final phrases = top('phrases', 25);
    if (phrases.isNotEmpty) b.writeln('【口头禅和习惯用语】${phrases.join('、')}');
    final emotions = top('emotions', 10);
    if (emotions.isNotEmpty) b.writeln('【常有的情绪】${emotions.join('、')}');

    final entries = await store.entries(limit: 120);
    final said = <String>[], inner = <String>[], fixes = <String>[];
    for (final e in entries) {
      final s = e['said_text'], t = e['thought_text'];
      var q = e['prompt_text'];
      if (e['mode'] == 'behavior') continue;
      // 当时的心情、状态、场景写在前面，扮演时才能按情境找到该参考的原话
      final c = ctxShort(entryCtx(e), sceneMax: 40);
      if (c.isNotEmpty && e['mode'] != 'correction') q = q == null ? c : '$c；$q';
      if (e['mode'] == 'correction' && s != null) {
        final m = e['meta'] is Map ? e['meta'] as Map : const {};
        final who = m['person'] is Map ? personBrief(m['person'] as Map) : m['addressee'];
        fixes.add('- ${c.isEmpty ? '' : '（$c）'}${who ?? '别人'}说：「${cut(q, 80)}」 他回：「${cut(s)}」');
      } else if (s != null && t != null) {
        inner.add('- ${q == null ? '' : '（${cut(q, 90)}）'}嘴上说：「${cut(s)}」 心里想：「${cut(t)}」');
      } else if (s != null) {
        said.add('- ${q == null ? '' : '（${cut(q, 90)}）'}「${cut(s)}」');
      } else if (t != null) {
        inner.add('- 没说出口的想法：「${cut(t)}」');
      }
    }
    if (fixes.isNotEmpty) b.writeln('【他亲自示范过的回复（最可信）】\n${fixes.take(30).join('\n')}');
    if (said.isNotEmpty) b.writeln('【他的原话】\n${said.take(45).join('\n')}');
    if (inner.isNotEmpty) b.writeln('【嘴上和心里】\n${inner.take(25).join('\n')}');

    final allTags = await store.allTags();
    final known = {for (final x in await store.people()) x['name']: x};
    final shotLines = <String>[];
    for (final t in allTags.reversed) {
      final d = t['data'];
      if (d is! Map || d['my_lines'] is! List) continue;
      final cp = d['counterpart'] is Map ? d['counterpart'] as Map : const {};
      // 对方是记过的人，就带上亲近程度和性格
      final who = personBrief({...?(known[cp['name']] as Map?), for (final e in cp.entries) if (e.value != null) e.key: e.value});
      for (final l in (d['my_lines'] as List).take(8)) {
        shotLines.add('- 对$who说：「${cut(l)}」');
      }
    }
    if (shotLines.isNotEmpty) b.writeln('【他在真实聊天里发的消息（最可信）】\n${shotLines.take(60).join('\n')}');
    final facts = await store.facts();
    if (facts.isNotEmpty) {
      b.writeln('【关于他的事实】\n${facts.take(50).map((x) => '- （${x['category'] ?? '其他'}）${x['content']}').join('\n')}');
    }

    final gaps = <String>[
      for (final t in allTags)
        if (t['data'] is Map && (t['data'] as Map)['gap'] is String) (t['data'] as Map)['gap'] as String
    ];
    if (gaps.isNotEmpty) b.writeln('【说和想的差别】\n${gaps.reversed.take(10).map((g) => '- $g').join('\n')}');

    final beh = await store.behaviors();
    if (beh.isNotEmpty) {
      b.writeln('【行为和肢体习惯】\n${beh.take(30).map((x) => '- ${x['state'] ?? ''}时：${x['action']}').join('\n')}');
    }
    final eps = (await store.episodes()).where((e) => e['data'] is Map).take(8).map((e) {
      final d = e['data'] as Map;
      return '- ${cut(d['what_happened'], 80)}；心情：${cut(d['feeling'], 30)}；心里：${cut(d['inner_thought'], 60)}';
    }).toList();
    if (eps.isNotEmpty) b.writeln('【最近遇到的事】\n${eps.join('\n')}');
    final people = await store.people();
    if (people.isNotEmpty) {
      b.writeln('【他生活里的人】\n${people.take(15).map((x) => '- ${personText(x)}').join('\n')}');
    }
    return b.isEmpty ? '（还没有任何记录）' : b.toString();
  }

  /// 以用户本人的口气回一条消息。history 是这次分身对话到目前为止的往来（user = 对面的人，assistant = 分身），
  /// 最后一条是对面刚发来的。sessionId 是这次分身对话的编号，内核按它记上下文。
  /// 返回 replies（一条或连发的几条）和 inner（心里话）。
  Future<Json> twinReply(String role, List<Map<String, String>> history, {String? sessionId, Map? ctx, Map? person}) async {
    final v = await _converse(
      session: 'tw_${sessionId ?? 'default'}',
      system: twinPrompt(await personaProfile(), role, situation: ctxText(ctx, sep: '\n'), counterpart: personText(person)),
      history: [
        for (final m in history) {'role': m['role']!, 'content': _clip(m['content']!)}
      ],
      trigger: 24,
      retain: 8,
    );
    final raw = v['_text'] != null ? (v['_text'] as String).split('\n') : (v['replies'] as List? ?? const []);
    final replies = [
      for (final r in raw)
        if (r.toString().trim().isNotEmpty) r.toString().trim()
    ];
    if (replies.isEmpty) throw Exception('模型返回里没有回复');
    final inner = v['inner']?.toString().trim();
    return {'replies': replies, 'inner': inner == null || inner.isEmpty || inner == 'null' ? null : inner};
  }

  /// 给分身对话出几个情境（背景、心情、状态）让用户挑。
  Future<List<Json>> twinScenarios(String role, {Map? person}) async {
    final profile = await personaProfile();
    final v = await chatJson(cfg, twinScenePrompt(role), [
      {
        'role': 'user',
        'content': '${person == null ? '' : '来找他的这个人：${personText(person)}\n\n'}他的档案：\n${profile.length > 3000 ? profile.substring(0, 3000) : profile}'
      }
    ]);
    return [
      for (final s in (v['scenarios'] as List? ?? const []))
        if (s is Map && _ctxClean(s)?['scene'] != null) _ctxClean(s)!
    ].take(3).toList();
  }

  /// 用户示范了"我会这么回"：把内核上下文里分身的上一句换成用户的说法，后面的对话照这个接。
  Future<void> twinCorrect(String? sessionId, String text) async {
    final session = 'tw_${sessionId ?? 'default'}';
    if (!await Directory(p.join(kernelDir.path, 'sessions', session)).exists() || !await Kernel.ready()) return;
    await Kernel.call({
      'op': 'replace_last_assistant',
      'data_dir': kernelDir.path,
      'session_id': session,
      'content': jsonEncode({
        'replies': [text],
        'inner': null
      }),
    });
  }

  /// 分身对话结束：这段往来不是用户本人的记录，内核里也不留。
  Future<void> twinEnd() => _dropKernelSessions('tw_');

  // ---------- 导出 ----------

  /// 导出全部数据为一个压缩包：纯文本 JSONL 加音频原件。密钥不在其中。
  Future<File> export({Directory? tmpDir}) async {
    final tmp = tmpDir ?? await getTemporaryDirectory();
    final stamp = DateTime.now().toIso8601String().substring(0, 19).replaceAll(RegExp(r'[-:T]'), '');
    final path = p.join(tmp.path, 'imprint-export-$stamp.zip');
    final enc = ZipFileEncoder()..create(path);
    final counts = <String, int>{};
    void addText(String name, String text) {
      final bytes = utf8.encode(text);
      enc.addArchiveFile(ArchiveFile(name, bytes.length, bytes));
    }

    Future<void> addTable(String name, List<Json> rows) async {
      addText(name, rows.map((r) => '${jsonEncode(r)}\n').join());
      counts[name] = rows.length;
    }

    final audio = await store.dump('audio', 'id');
    await addTable('entries.jsonl', await store.dump('entries', 'id'));
    await addTable('audio.jsonl', audio);
    await addTable('voice_labels.jsonl', await store.dump('voice_labels', 'id'));
    await addTable('episodes.jsonl', await store.dump('episodes', 'session_id'));
    await addTable('tags.jsonl', await store.dump('tags', 'entry_id'));
    await addTable('people.jsonl', await store.dump('people', 'name'));
    await addTable('behaviors.jsonl', await store.dump('behaviors', 'id'));
    await addTable('evals.jsonl', await store.dump('evals', 'id'));
    await addTable('facts.jsonl', await store.dump('facts', 'id'));
    final images = await store.dump('images', 'id');
    await addTable('images.jsonl', images);
    await addTable('consents.jsonl', await store.dump('consents', 'id'));
    await addTable('question_log.jsonl', await store.dump('question_log', 'id'));
    await addTable('questions.jsonl', questions);
    final missing = <String>[];
    for (final im in images) {
      final f = store.imageFile(im);
      if (await f.exists()) {
        await enc.addFile(f, im['path'] as String);
      } else {
        missing.add(im['path'] as String);
      }
    }
    for (final a in audio) {
      final f = store.audioFile(a);
      if (await f.exists()) {
        await enc.addFile(f, a['path'] as String);
      } else {
        missing.add(a['path'] as String);
      }
    }
    addText(
        'manifest.json',
        const JsonEncoder.withIndent('  ').convert({
          'format_version': 1,
          'exported_at': nowIso(),
          'app': 'ios',
          'app_version': appVersion,
          'counts': counts,
          'missing_files': missing,
        }));
    addText('README.md', _exportReadme);
    await enc.close();
    return File(path);
  }
}

const _exportReadme = '''# 数字印记导出包

每个 .jsonl 文件一行一条 JSON 记录。所有 id 是 ULID，按字典序即时间序。

- entries.jsonl      原始记录。role=user 是本人说的，role=assistant 是 AI 的回复。
                     said_text 是说出口的话，thought_text 是心里想的，prompt_text 是当时的题目。
                     mode: treehole 树洞 / daily 每日一问 / behavior 行为描述 / screenshot 聊天截图加内心想法 / correction 纠正分身时的示范回复 / dubbing 文字配音 / variant 同句多种语气。
- audio.jsonl        音频元数据，path 指向本包内的音频原件，transcript 是转写。
- voice_labels.jsonl 语音标注。source=ai 是模型预填，source=user 是本人确认或填写。
                     label 内含 mood 心情、intensity 强度、addressee 对象、context 场合、
                     delivery 说话方式、authenticity（live 当场真实 / reenact 事后重现 / acted 演绎）。
- episodes.jsonl     从树洞对话里提取的一件事：发生了什么、说了什么、心情、心里想法。模型生成，可重算。
- tags.jsonl         每条记录的分类标签（维度、情绪、主题、口头禅、嘴上和心里的差别）。模型生成，可重算。
- people.jsonl       提到过的人。
- facts.jsonl        档案：关于本人的一条条事实（基本信息、喜好、习惯、观点、关系、技能、目标等）。模型生成，可重算。
- images.jsonl       截图元数据，path 指向本包内的图片。对应 entries.jsonl 里 mode=screenshot 的记录（meta.image_ids），
                     thought_text 是本人给截图配的内心想法；模型从图里读出的对话在 tags.jsonl（messages、my_lines）。
- evals.jsonl        分身测试：AI 扮演本人回的话（reply）、本人评价（liked：1 像 / 0 不像）、本人的改写（correction）。
                     本人的改写同时作为原话存在 entries.jsonl 里，mode=correction。
- behaviors.jsonl    行为印记：某种状态（state）下的动作（action），含类别、身体部位、触发情境。模型生成，可重算。
                     用户亲口描述的原话在 entries.jsonl 里 mode=behavior 的记录中，meta.state 是他选的状态。
- consents.jsonl     同意开关的变更历史。
- question_log.jsonl 答题和跳过记录。
- questions.jsonl    题库。
- audio/             音频原件，未做降噪等处理。
- images/            截图原件。
''';
