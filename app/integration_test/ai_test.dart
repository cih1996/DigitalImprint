// 接上假模型服务，把需要 AI 的流程走一遍：树洞回应、行为提取、分身对话和评价。
// 先在本机起假模型：node scripts/mock_llm.js 18790
// 再运行（先卸载应用保证空数据）：flutter test integration_test/ai_test.dart -d <模拟器>
import 'dart:convert';
import 'dart:io';

import 'package:digital_imprint/db.dart';
import 'package:digital_imprint/kernel.dart';
import 'package:digital_imprint/llm.dart';
import 'package:digital_imprint/main.dart' as app;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('需要 AI 的流程', (t) async {
    Future<void> wait(double secs) async {
      for (var i = 0; i < secs * 5; i++) {
        await t.pump(const Duration(milliseconds: 200));
      }
    }

    Future<void> say(String text) async {
      await t.enterText(find.byType(TextField), text);
      await t.pump();
      await t.tap(find.text('发送'));
      await wait(3);
    }

    Future<void> plus(String name) async {
      await t.tap(find.byIcon(Icons.add_circle_outline));
      await wait(0.6);
      await t.tap(find.text(name));
      await wait(1.5);
    }

    // 把 AI 指到本机的假模型
    final store = Store();
    await store.open();
    final cfg = Settings(store)
      ..llmBase = 'http://127.0.0.1:18790'
      ..llmKey = 'test-key';
    await cfg.save();

    await app.main();
    await wait(4);
    expect(find.text('AI 未配置 · 先只记录'), findsNothing);

    // 树洞：有回应
    await say('今天被王总当众说了一顿');
    expect(find.text('这也太气人了吧。他原话怎么说的？'), findsOneWidget);
    // 这句是嵌在应用里的 AgentKernel 回的（原生通道 → 静态库）
    expect(await Kernel.ready(), true, reason: Kernel.status);
    expect(app.debugEngine!.lastContext, isNotNull);

    // 记行为：模型的回应和提取
    await plus('记行为');
    await t.tap(find.text('紧张'));
    await wait(2);
    await say('我会抖腿');
    expect(find.text('这个很你，记住了。'), findsOneWidget);
    await t.tap(find.text('先这样'));
    await wait(1);

    // 分身对话
    await plus('和分身聊');
    expect(find.textContaining('了解得还少'), findsOneWidget);
    await t.tap(find.text('朋友'));
    await wait(1.5);
    // 弹出"对面是谁"：关系、亲近程度滑块、性格
    expect(find.text('对面是谁'), findsOneWidget);
    await t.tap(find.text('嘴损'));
    await t.tap(find.text('就是 TA'));
    await wait(3);
    // 先定情境：AI 给出几个，挑一个
    await t.tap(find.textContaining('周六中午在家刚睡醒').last);
    await wait(1.5);
    expect(find.textContaining('分身 · 你是他的朋友 · 平静'), findsOneWidget);
    await say('周末出来吃饭不');
    expect(find.text('扮演朋友'), findsOneWidget);
    expect(find.text('行吧'), findsOneWidget);
    expect(find.text('你说了算'), findsOneWidget);
    expect(find.text('心里：懒得争了'), findsOneWidget);
    await t.tap(find.text('不像我'));
    await wait(1.5);
    expect(find.text('分身对话：在这个情境下，打出你会怎么回'), findsOneWidget);
    await say('吃啥 我请');
    expect(find.text('我会这么回'), findsOneWidget);
    expect(find.textContaining('这句会作为你的原话'), findsOneWidget);
    await say('那就周六');
    await t.tap(find.text('像我'));
    await wait(1);
    await t.tap(find.text('结束'));
    await wait(1);
    expect(find.textContaining('你评过 2 句，其中 1 句像你'), findsOneWidget);

    // 数据落库是否正确：扮演朋友时说的话不能进本人记录，示范的回复要进
    final entries = await store.entries(limit: 50);
    final texts = entries.map((e) => '${e['mode']}:${e['said_text']}').toSet();
    expect(texts.contains('correction:吃啥 我请'), true);
    expect(texts.any((x) => x.contains('周末出来吃饭不') || x.contains('那就周六')), false);
    await app.debugEngine!.idle(); // 树洞的要素在后台整理
    final beh = (await store.behaviors()).map((b) => '${b['state']}:${b['action']}').toSet();
    expect(beh.containsAll(['紧张:抖腿', '生气:攥紧拳头']), true);
    // 截图：存图和想法，交给（假的）看图模型读
    final eng = app.debugEngine!;
    final png = File('${Directory.systemTemp.path}/shot_test.png')
      ..writeAsBytesSync(base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=='));
    final imgId = await store.saveImage(png);
    final shotId = await eng.saveShot([imgId], '其实不想去');
    expect(await eng.processJob(shotId), '嘴上说没事，心里其实挺在意的吧。');
    expect((await store.facts()).any((f) => f['content'] == '他周末更想自己待着'), true);
    expect((await store.people()).any((x) => x['name'] == '小李'), true);

    final profile = await eng.personaProfile();
    expect(profile.contains('对朋友小李说：「看情况吧」'), true);
    expect(profile.contains('他周末更想自己待着'), true);
    expect(profile.contains('没说出口的想法：「其实不想去」'), true);
    expect(profile.contains('别人说：「周末出来吃饭不」 他回：「吃啥 我请」') || profile.contains('朋友说：「周末出来吃饭不」 他回：「吃啥 我请」'), true);
    expect(profile.contains('紧张时：抖腿'), true);

    // 印记页
    await t.tap(find.text('印记').last);
    await wait(1.5);
    await t.drag(find.text('口头禅和习惯用语'), const Offset(0, -300));
    await wait(1);
    expect(find.text('50%'), findsOneWidget);
    await t.tap(find.text('行为').last);
    await wait(1.5);
    expect(find.text('抖腿'), findsWidgets);
    await t.tap(find.text('档案').last);
    await wait(1.5);
    expect(find.text('· 他周末更想自己待着'), findsOneWidget);
    await t.tap(find.text('记录'));
    await wait(1.5);
    expect(find.text('我说：看情况吧'), findsOneWidget);
    expect(find.text('心里：其实不想去'), findsOneWidget);

    // 导出包里带截图
    final zipFile = await eng.export();
    expect(zipFile.lengthSync() > 1000, true);
  });
}
