// 核心逻辑测试：不需要模拟器，直接在电脑上跑。接假模型服务。
//   node ../scripts/mock_llm.js 18790 &
//   flutter test test/engine_test.dart
// 带上内核再跑一遍（先 scripts/build_kernel.sh host）：
//   DI_AK_LIB=$PWD/native/di_ak/target/release/libdi_ak.dylib flutter test test/engine_test.dart
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:digital_imprint/db.dart';
import 'package:digital_imprint/engine.dart';
import 'package:digital_imprint/kernel.dart';
import 'package:digital_imprint/llm.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null; // 测试环境默认拦截网络请求，这里要真的连本机的假模型
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory dir;
  late Store store;
  late Settings cfg;
  late Engine eng;

  setUpAll(() async {
    dir = Directory.systemTemp.createTempSync('di_test');
    Kernel.libPath = Platform.environment['DI_AK_LIB']; // 没给就走不带内核的那条路
    // ignore: avoid_print
    print('对话内核：${await Kernel.ready() ? Kernel.status : '没带，走直连'}');
    store = Store();
    await store.open(dir: dir);
    cfg = Settings(store);
    eng = Engine(store, cfg);
    await eng.init();
  });

  void useMock() {
    cfg
      ..llmBase = 'http://127.0.0.1:18790'
      ..llmKey = 'test-key';
  }

  test('没配置 AI：只记录，如实说明原因', () async {
    final r = await eng.treehole(text: '今天有点烦');
    expect(r['reply'], null);
    expect(r['reason'], 'llm_not_configured');
    expect((await store.openJobs()).length, 1);
    expect(eng.questions.length, 92);
    expect((await eng.nextQuestion())!['id'], 'A01');
  });

  test('树洞：回应、事件、行为、补跑', () async {
    useMock();
    final r = await eng.treehole(text: '今天被王总当众说了一顿');
    expect(r['reply'], '这也太气人了吧。他原话怎么说的？');
    await eng.idle(); // 要素在后台整理
    final ep = (await store.getEpisode(r['session_id'] as String))!['data'] as Map;
    expect(ep['what_happened'], '被领导当众批评');
    expect(ep['followups'], 1);
    expect((await store.openJobs()).where((j) => j['entry_id'] == r['entry_id']), isEmpty);
    expect((await store.behaviors()).map((b) => '${b['state']}:${b['action']}'), contains('生气:攥紧拳头'));
    expect((await store.people()).map((p) => p['name']), contains('王总'));
    final re = await eng.reprocess(); // 第一条当时没配 AI，现在补上
    expect(re[1], 0);
    expect(re[2], 0);
  });

  test('模型回复残缺：包了围栏、回到一半断掉，都能取出内容', () {
    expect(parseModelJson('好的：\n```json\n{"reply": "嗯", "n": 1}\n```')['reply'], '嗯');
    final cut = parseModelJson('{\n  "reply": "这也太气人了",\n  "asked_followup": true,\n  "episode": {\n    "what_h');
    expect(cut['reply'], '这也太气人了');
    expect(cut['asked_followup'], true);
    expect(parseModelJson('{"replies": ["行吧", "你说了')['replies'], ['行吧', '你说了']);
    expect(() => parseModelJson('我不知道'), throwsFormatException);
  });

  test('树洞：模型回到一半断了、包了围栏、没按格式回，都能聊下去', () async {
    for (final t in ['【截断】今天好累', '【围栏】今天好累', if (Kernel.libPath != null) '【直说】今天好累']) {
      final r = await eng.treehole(text: t);
      expect(r['reply'], isNotNull, reason: '$t → ${r['error']}');
    }
    await eng.idle();
  });

  test('长对话：发给模型的只有最近几轮，更早的靠摘要带着', () async {
    String? sid;
    var n = 0;
    for (var i = 0; i < 14; i++) {
      final r = await eng.treehole(sessionId: sid, text: '【条数】第 $i 句');
      sid = r['session_id'] as String;
      expect(r['reply'], startsWith('n='), reason: '${r['error']}');
      n = int.parse((r['reply'] as String).substring(2));
    }
    await eng.idle();
    expect((await store.sessionEntries(sid!)).length, 28); // 记录一条不少
    expect(n, lessThanOrEqualTo(19)); // 28 条往来里只发了最近的一部分（外加提示词和摘要）
    if (Kernel.libPath != null) {
      expect(eng.lastContext![0], lessThan(eng.lastContext![1]));
      expect(Directory('${dir.path}/kernel/sessions/th_$sid').existsSync(), true);
      // 删掉其中一条记录，内核里这段对话的上下文也跟着删
      await store.deleteEntry((await store.sessionEntries(sid)).first['id'] as String);
      expect(Directory('${dir.path}/kernel/sessions/th_$sid').existsSync(), false);
    }
  });

  test('心里话进 thought_text', () async {
    final r = await eng.treehole(text: '其实我想辞职', thought: true);
    final e = await store.getEntry(r['entry_id'] as String);
    expect(e!['said_text'], null);
    expect(e['thought_text'], '其实我想辞职');
  });

  test('答题和记行为：模型回应、标签、状态', () async {
    final a = await eng.answer(questionId: 'A01', said: '哈哈哈 行吧', thought: '没那么好笑');
    expect(a['reply'], '这个很你，记住了。');
    expect((await eng.nextQuestion())!['id'], 'B01');
    final b = await eng.answer(mode: 'behavior', promptText: '紧张时身体会做什么', said: '我会抖腿', meta: {
      'state': ['紧张']
    });
    final e = await store.getEntry(b['entry_id'] as String);
    expect((e!['meta'] as Map)['state'], ['紧张']);
    expect((await store.behaviors()).map((x) => '${x['state']}:${x['action']}'), contains('紧张:抖腿'));
    expect((await eng.tagCounts())['phrases']!['行吧'], isNotNull);
  });

  test('截图：看图模型读出对话，进档案、人物和人格档案', () async {
    final png = File('${dir.path}/t.png')
      ..writeAsBytesSync(base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=='));
    final img = await store.saveImage(png);
    final id = await eng.saveShot([img], '其实不想去');
    expect(await eng.processJob(id), '嘴上说没事，心里其实挺在意的吧。');
    final tags = (await store.tagsFor(id))!['data'] as Map;
    expect(tags['my_lines'], ['看情况吧']);
    expect((await store.facts()).map((f) => f['content']), contains('他周末更想自己待着'));
    expect((await store.people()).map((p) => p['name']), contains('小李'));
    final profile = await eng.personaProfile();
    expect(profile, contains('对朋友小李说：「看情况吧」'));
    expect(profile, contains('他周末更想自己待着'));
    expect(profile, contains('没说出口的想法：「其实不想去」'));
    expect(profile, contains('紧张时：抖腿'));
  });

  test('分身：回复、评价、示范回复进原话', () async {
    final r = await eng.twinReply('朋友', [
      {'role': 'user', 'content': '周末出来吃饭不'}
    ]);
    expect(r['replies'], ['行吧', '你说了算']);
    expect(r['inner'], '懒得争了');
    await eng.twinCorrect(null, '吃啥 我请');
    final r2 = await eng.twinReply('朋友', [
      {'role': 'user', 'content': '周末出来吃饭不'},
      {'role': 'assistant', 'content': '吃啥 我请'},
      {'role': 'user', 'content': '那就周六'},
    ]);
    expect(r2['replies'], ['行吧', '你说了算']);
    if (Kernel.libPath != null) {
      final log = File('${dir.path}/kernel/sessions/tw_default/messages.jsonl').readAsStringSync();
      expect(log, contains('吃啥 我请'));
      expect(log, isNot(contains('test-key'))); // 密钥不落到内核的文件里
    }
    await eng.twinEnd();
    expect(Directory('${dir.path}/kernel/sessions/tw_default').existsSync(), false);
    final ev = await store.addEval(role: '朋友', incoming: '周末出来吃饭不', reply: '行吧\n你说了算', inner: '懒得争了');
    final ev2 = await store.addEval(role: '朋友', incoming: '那就周六', reply: '行吧');
    await store.rateEval(ev, false, correction: '吃啥 我请');
    await store.rateEval(ev2, true);
    expect(await store.evalScore(), [2, 1]);
    await eng.answer(mode: 'correction', promptText: '周末出来吃饭不', said: '吃啥 我请', meta: {'addressee': '朋友'});
    expect(await eng.personaProfile(), contains('朋友说：「周末出来吃饭不」 他回：「吃啥 我请」'));
  });

  test('分身：先定情境，回复、评价、示范都带着情境', () async {
    final list = await eng.twinScenarios('朋友');
    expect(list.length, 3);
    expect(list.first['state'], ['很累']);
    final r = await eng.twinReply('朋友', [
      {'role': 'user', 'content': '出来喝酒'}
    ], sessionId: 's2', ctx: list.first);
    expect(r['replies'], ['不去了', '累']); // 同一个人，累的时候回得不一样
    final ev = await store.addEval(role: '朋友', incoming: '出来喝酒', reply: '不去了\n累', context: list.first);
    expect(((await store.getEval(ev))!['context'] as Map)['mood'], ['烦']);
    await eng.answer(mode: 'correction', promptText: '出来喝酒', said: '改天吧 今天废了', meta: {'addressee': '朋友', ...list.first});
    expect(await eng.personaProfile(), contains('（烦 · 很累 · 周五晚上加班到十点，刚上地铁）朋友说：「出来喝酒」 他回：「改天吧 今天废了」'));
    await eng.twinEnd();
  });

  test('AI 出题：带情境的题，回答带着题里设定的心情和状态', () async {
    final q = (await eng.aiQuestion())!;
    expect(q['ai'], true);
    expect(q['dimension'], 'C');
    expect(q['scene'], contains('王总'));
    final a = await eng.answer(
        questionId: q['id'] as String,
        promptText: '${Engine.ctxText(q, sep: '；')}\n${q['text']}',
        meta: {'ai': true, 'scene': q['scene'], 'mood': q['mood'], 'state': q['state']},
        said: '明早给您',
        thought: '又来');
    final e = (await store.getEntry(a['entry_id'] as String))!;
    expect(e['prompt_text'], contains('方案明早能给我吗'));
    expect(Engine.ctxShort(Engine.entryCtx(e)), startsWith('烦 · 很累'));
    expect((await eng.nextQuestion())!['ai'], isNull); // 题库照常能用
    expect(await eng.personaProfile(), contains('嘴上说：「明早给您」 心里想：「又来」'));
  });

  test('此刻的心情和状态：标了以后说的话都带着，过三小时失效', () async {
    await eng.setNow({
      'mood': ['烦'],
      'state': ['很累'],
      'scene': ['在公司', '刚被叫去改方案']
    });
    expect(Engine.ctxShort(await eng.now()), '烦 · 很累 · 在公司，刚被叫去改方案');
    final r = await eng.treehole(text: '又要加班');
    expect((((await store.getEntry(r['entry_id'] as String))!['meta'] as Map)['now'] as Map)['mood'], ['烦']);
    await eng.idle();
    final a = await eng.answer(mode: 'dubbing', promptText: '对同事', said: '行吧我改');
    expect(Engine.ctxShort(Engine.entryCtx((await store.getEntry(a['entry_id'] as String))!)), startsWith('烦 · 很累'));
    expect(await eng.personaProfile(), contains('烦 · 很累 · 在公司，刚被叫去改方案；对同事）「行吧我改」'));
    await store.kvSet('now', jsonEncode({'mood': ['烦'], 'at': 0}));
    expect(await eng.now(), isNull);
    await eng.setNow({'mood': ['烦']});
    await eng.setNow(const {});
    expect(await eng.now(), isNull);
  });

  test('导出包：表、截图文件、中文内容', () async {
    final zip = ZipDecoder().decodeBytes((await eng.export(tmpDir: dir)).readAsBytesSync());
    final names = zip.files.map((f) => f.name).toSet();
    expect(names, containsAll(['entries.jsonl', 'tags.jsonl', 'behaviors.jsonl', 'facts.jsonl', 'images.jsonl', 'evals.jsonl', 'manifest.json']));
    expect(names.where((n) => n.startsWith('images/')).length, 1);
    final manifest = jsonDecode(utf8.decode(zip.findFile('manifest.json')!.content as List<int>)) as Map;
    expect(manifest['missing_files'], isEmpty);
    expect(utf8.decode(zip.findFile('facts.jsonl')!.content as List<int>), contains('他周末更想自己待着'));
  });

  test('对象：同样是朋友，亲近程度和性格不同，分身和截图都带着', () async {
    final p = {
      'name': '阿杰',
      'relation': '朋友',
      'closeness': 9,
      'personality': ['嘴损', '爱开玩笑'],
      'note': '互损'
    };
    await eng.savePerson(p);
    var row = (await store.people()).firstWhere((x) => x['name'] == '阿杰');
    expect(Engine.personText(row), '阿杰，朋友，亲近程度 9/10（最亲近的那种）；性格：嘴损、爱开玩笑；和他聊天：互损');
    await eng.savePerson({'name': '阿杰', 'closeness': 7}); // 只改亲近程度，别的不丢
    row = (await store.people()).firstWhere((x) => x['name'] == '阿杰');
    expect(row['closeness'], 7);
    expect(row['personality'], ['嘴损', '爱开玩笑']);

    final r = await eng.twinReply('朋友', [
      {'role': 'user', 'content': '在干嘛'}
    ], sessionId: 's3', person: p);
    expect(r['replies'], ['滚', '忙着呢']); // 对很亲又嘴损的朋友，回得随便
    await eng.twinEnd();

    final png = File('${dir.path}/t2.png')
      ..writeAsBytesSync(base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=='));
    final id = await eng.saveShot([await store.saveImage(png)], '懒得理他', person: {'name': '小李', 'relation': '朋友', 'closeness': 4});
    await eng.processJob(id);
    expect((((await store.tagsFor(id))!['data'] as Map)['counterpart'] as Map)['closeness'], 4);
    expect(await eng.personaProfile(), contains('对朋友小李（亲近 4/10）说：「看情况吧」'));
    expect(await eng.personaProfile(), contains('- 阿杰，朋友，亲近程度 7/10（很熟）'));
  });

  test('删除截图记录：图片文件、档案条目一起删', () async {
    final shot = (await store.entries(mode: 'screenshot')).first;
    final im = await store.getImage(((shot['meta'] as Map)['image_ids'] as List).first as String);
    expect(store.imageFile(im!).existsSync(), true);
    await store.deleteEntry(shot['id'] as String);
    expect(store.imageFile(im).existsSync(), false);
    expect((await store.facts()).where((f) => f['source_id'] == shot['id']), isEmpty);
  });

  test('旧数据库升级：第 2 版升到当前版，旧记录还在', () async {
    final n = (await store.entries(limit: 500, userOnly: false)).length;
    await store.db.execute('DROP TABLE evals');
    await store.db.execute('DROP TABLE facts');
    await store.db.execute('DROP TABLE images');
    for (final c in ['closeness', 'personality', 'note']) {
      await store.db.execute('ALTER TABLE people DROP COLUMN $c');
    }
    await store.db.execute('PRAGMA user_version = 2');
    await store.db.close();
    store = Store();
    await store.open(dir: dir);
    expect((await store.db.rawQuery('PRAGMA user_version')).first.values.first, 6);
    await store.upsertPerson({'name': '阿杰', 'closeness': 8});
    expect((await store.people()).firstWhere((x) => x['name'] == '阿杰')['closeness'], 8);
    expect(await store.evalScore(), [0, 0]);
    expect(await store.facts(), isEmpty);
    expect((await store.entries(limit: 500, userOnly: false)).length, n);
  });

  test('旧数据库升级：第 4 版的分身评价表补上情境一列', () async {
    await store.addEval(role: '朋友', incoming: '在吗', reply: '在');
    await store.db.execute('ALTER TABLE evals DROP COLUMN context');
    for (final c in ['closeness', 'personality', 'note']) {
      await store.db.execute('ALTER TABLE people DROP COLUMN $c');
    }
    await store.db.execute('PRAGMA user_version = 4');
    await store.db.close();
    store = Store();
    await store.open(dir: dir);
    final id = await store.addEval(role: '朋友', incoming: '出来', reply: '不了', context: {
      'mood': ['烦']
    });
    expect(((await store.getEval(id))!['context'] as Map)['mood'], ['烦']);
    expect((await store.dump('evals', 'id')).length, 2);
  });
}
