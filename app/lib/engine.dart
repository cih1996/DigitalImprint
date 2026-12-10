// 业务逻辑：树洞、答题、后台分析、导出。界面只调这里，不直接碰模型。
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'db.dart';
import 'llm.dart';

const dims = {
  'A': '表达习惯', 'B': '对不同的人', 'C': '嘴上和心里', 'D': '做决定',
  'E': '情绪', 'F': '价值和取舍', 'G': '经历和故事', 'H': '状态和声音', 'I': '行为和肢体',
};
const modeNames = {'treehole': '树洞', 'daily': '每日一问', 'behavior': '行为', 'dubbing': '配音', 'variant': '多种语气'};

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

  // ---------- 树洞 ----------

  Future<List<Map<String, String>>> _sessionMessages(String sid) async {
    final out = <Map<String, String>>[];
    for (final e in await store.sessionEntries(sid)) {
      final role = e['role'] == 'assistant' ? 'assistant' : 'user';
      if (e['said_text'] is String) {
        out.add({'role': role, 'content': e['said_text'] as String});
      } else if (e['thought_text'] is String) {
        out.add({'role': role, 'content': '（心里话，没说出口）${e['thought_text']}'});
      }
    }
    return out;
  }

  /// 树洞里说一句。记录一定先落盘；模型不可用时如实返回原因，不编造回复。
  /// 返回：session_id、entry_id、text（文字或转写）、reply、reason、asr_error、ai_label、crisis。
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
    final eid = await store.insertEntry(
      mode: 'treehole',
      sessionId: sid,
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

    final prev = await store.getEpisode(sid);
    final followups = (prev?['data'] is Map ? (prev!['data'] as Map)['followups'] as int? : null) ?? 0;
    try {
      final v = await chatJson(cfg, treeholePrompt(followups), await _sessionMessages(sid));
      final reply = (v['reply'] ?? '').toString().trim();
      if (reply.isEmpty) throw Exception('模型返回里没有 reply');
      await store.insertEntry(mode: 'treehole', role: 'assistant', sessionId: sid, saidText: reply, model: cfg.llmModel);
      final ep = v['episode'] is Map ? Map<String, dynamic>.from(v['episode'] as Map) : <String, dynamic>{};
      ep['followups'] = followups + (v['asked_followup'] == true ? 1 : 0);
      ep['crisis'] = v['crisis'] == true;
      await store.upsertEpisode(sid, ep, cfg.llmModel);
      await store.touchPeople(ep['people']);
      await store.replaceBehaviors(sid, v['behaviors'], cfg.llmModel);
      if (audioId != null && v['label'] is Map) {
        await store.addLabel(audioId, 'ai', false, v['label'] as Map, model: cfg.llmModel);
        out['ai_label'] = v['label'];
      }
      await store.setJob(eid, 'done');
      out['reply'] = reply;
      out['crisis'] = ep['crisis'];
    } catch (e) {
      await store.setJob(eid, 'error', '$e');
      out['reason'] = 'llm_error';
      out['error'] = '$e';
    }
    return out;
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
    final q = questionId == null ? null : questions.firstWhere((x) => x['id'] == questionId);
    final m = mode ?? (q?['kind'] == '配音' ? 'dubbing' : q?['kind'] == '多版本' ? 'variant' : 'daily');
    final hasText = (said ?? '').isNotEmpty || (thought ?? '').isNotEmpty;
    final ids = clips.map((c) => c.audioId).toList();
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
    if (mode == 'treehole') {
      final sid = e['session_id'] as String?;
      if (sid == null) return null;
      final msgs = await _sessionMessages(sid);
      if (e['said_text'] == null && e['thought_text'] == null) {
        msgs.addAll(transcripts.map((t) => {'role': 'user', 'content': t}));
      }
      if (msgs.isEmpty) return null;
      final convo = msgs.map((m) => '${m['role'] == 'user' ? '用户' : 'AI'}：${m['content']}').join('\n');
      final v = await chatJson(cfg, extractPrompt(), [
        {'role': 'user', 'content': convo}
      ]);
      final ep = v['episode'] is Map ? Map<String, dynamic>.from(v['episode'] as Map) : Map<String, dynamic>.from(v);
      ep['crisis'] = v['crisis'] == true;
      final prev = await store.getEpisode(sid);
      ep['followups'] = (prev?['data'] is Map ? (prev!['data'] as Map)['followups'] : null) ?? 0;
      await store.upsertEpisode(sid, ep, cfg.llmModel);
      await store.touchPeople(ep['people']);
      await store.replaceBehaviors(sid, v['behaviors'] ?? ep['behaviors'], cfg.llmModel);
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

  // ---------- 导出 ----------

  /// 导出全部数据为一个压缩包：纯文本 JSONL 加音频原件。密钥不在其中。
  Future<File> export() async {
    final tmp = await getTemporaryDirectory();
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
    await addTable('consents.jsonl', await store.dump('consents', 'id'));
    await addTable('question_log.jsonl', await store.dump('question_log', 'id'));
    await addTable('questions.jsonl', questions);
    final missing = <String>[];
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
          'missing_audio_files': missing,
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
                     mode: treehole 树洞 / daily 每日一问 / behavior 行为描述 / dubbing 文字配音 / variant 同句多种语气。
- audio.jsonl        音频元数据，path 指向本包内的音频原件，transcript 是转写。
- voice_labels.jsonl 语音标注。source=ai 是模型预填，source=user 是本人确认或填写。
                     label 内含 mood 心情、intensity 强度、addressee 对象、context 场合、
                     delivery 说话方式、authenticity（live 当场真实 / reenact 事后重现 / acted 演绎）。
- episodes.jsonl     从树洞对话里提取的一件事：发生了什么、说了什么、心情、心里想法。模型生成，可重算。
- tags.jsonl         每条记录的分类标签（维度、情绪、主题、口头禅、嘴上和心里的差别）。模型生成，可重算。
- people.jsonl       提到过的人。
- behaviors.jsonl    行为印记：某种状态（state）下的动作（action），含类别、身体部位、触发情境。模型生成，可重算。
                     用户亲口描述的原话在 entries.jsonl 里 mode=behavior 的记录中，meta.state 是他选的状态。
- consents.jsonl     同意开关的变更历史。
- question_log.jsonl 答题和跳过记录。
- questions.jsonl    题库。
- audio/             音频原件，未做降噪等处理。
''';
