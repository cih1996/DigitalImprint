// 在模拟器或真机上把主要流程走一遍：答题（含追问心里话）、树洞、印记页、导出、我的。
// 运行前请先卸载应用，保证是空数据：flutter test integration_test -d <设备>
import 'dart:convert';

import 'package:archive/archive.dart';
import 'package:digital_imprint/db.dart';
import 'package:digital_imprint/engine.dart';
import 'package:digital_imprint/llm.dart';
import 'package:digital_imprint/main.dart' as app;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('主要流程', (t) async {
    Future<void> wait(double secs) async {
      for (var i = 0; i < secs * 5; i++) {
        await t.pump(const Duration(milliseconds: 200));
      }
    }

    Future<void> say(String text) async {
      await t.enterText(find.byType(TextField), text);
      await t.pump();
      await t.tap(find.text('发送'));
      await wait(2.5);
    }

    // 钥匙串在卸载应用后仍会保留，先清掉密钥，保证这里测的是没配置 AI 的情况
    final s0 = Store();
    await s0.open();
    await (Settings(s0)
          ..llmKey = ''
          ..asrKey = '')
        .save();

    await app.main();
    await wait(4);
    expect(find.text('你好，我是你的数字印记。'), findsOneWidget);

    // 答题：第一题是情境题，答完会追问心里话
    await t.tap(find.text('问我一个问题'));
    await wait(2);
    expect(find.textContaining('朋友发来一张很好笑的图'), findsOneWidget);
    expect(find.text('正在回答今日一问'), findsOneWidget);
    await say('哈哈哈哈 绝了');
    expect(find.text('心里也是这么想的'), findsOneWidget);
    expect(find.text('正在说：心里真实的想法'), findsOneWidget);
    await say('其实没那么好笑');
    expect(find.text('心里话'), findsOneWidget);
    expect(find.text('再来一题'), findsOneWidget);
    await t.tap(find.text('先这样'));
    await wait(1);

    // 树洞：没配置 AI 时只记录并说明
    await say('今天被领导说了一顿');
    expect(find.textContaining('AI 还没配置'), findsOneWidget);

    // 加号面板
    await t.tap(find.byIcon(Icons.add_circle_outline));
    await wait(0.6);
    for (final name in ['传截图', '今日一问', '说心里话', '记行为', '和分身聊', '配音', '多种语气', '新话题']) {
      expect(find.text(name), findsOneWidget);
    }
    // 没配置 AI 时，分身对话如实说明用不了
    await t.tap(find.text('和分身聊'));
    await wait(1);
    expect(find.textContaining('得先到「我的」里填上 AI 密钥'), findsOneWidget);
    await t.tap(find.byIcon(Icons.add_circle_outline));
    await wait(0.6);
    await t.tap(find.text('说心里话'));
    await wait(1);
    await say('我其实想辞职');
    expect(find.text('心里话'), findsNWidgets(2));

    // 记行为：选状态，再描述动作
    await t.tap(find.text('退出'));
    await wait(0.5);
    await t.tap(find.byIcon(Icons.add_circle_outline));
    await wait(0.6);
    await t.tap(find.text('记行为'));
    await wait(1.5);
    await t.tap(find.text('紧张'));
    await wait(2);
    expect(find.text('记行为：紧张时身体会做什么'), findsOneWidget);
    await say('我会抖腿，手一直转笔');
    expect(find.text('再说一个状态'), findsOneWidget);

    // 印记页
    await t.tap(find.text('印记').last);
    await wait(1.5);
    expect(find.text('口头禅和习惯用语'), findsOneWidget);
    expect(find.text('1/92'), findsOneWidget);
    await t.tap(find.text('记录'));
    await wait(1.5);
    expect(find.text('哈哈哈哈 绝了'), findsOneWidget);
    expect(find.text('心里：其实没那么好笑'), findsOneWidget);
    expect(find.text('心里：我其实想辞职'), findsOneWidget);
    expect(find.text('今天被领导说了一顿'), findsOneWidget);

    await t.tap(find.text('行为').last);
    await wait(1.5);
    expect(find.text('“我会抖腿，手一直转笔”'), findsOneWidget);
    expect(find.text('紧张'), findsWidgets);

    // 我的页
    await t.tap(find.text('我的').last);
    await wait(1);
    expect(find.text('AI 对话和分类'), findsOneWidget);
    await t.drag(find.text('AI 对话和分类'), const Offset(0, -700)); // 数据一节在屏幕下方
    await wait(1);
    expect(find.text('4 条记录还没分析'), findsOneWidget);

    // 导出包
    final store = Store();
    await store.open();
    final engine = Engine(store, Settings(store));
    await engine.init();
    final zip = ZipDecoder().decodeBytes((await engine.export()).readAsBytesSync());
    final names = zip.files.map((f) => f.name).toSet();
    expect(names.containsAll(['entries.jsonl', 'voice_labels.jsonl', 'tags.jsonl', 'behaviors.jsonl', 'facts.jsonl', 'images.jsonl', 'evals.jsonl', 'manifest.json', 'README.md']), true);
    final entries = utf8.decode(zip.findFile('entries.jsonl')!.content as List<int>).trim().split('\n');
    expect(entries.length, 4);
    expect(entries.last.contains('"state":["紧张"]'), true);
  });
}
