// 「我的」页：AI 配置、隐私开关、数据管理。
import 'package:material_ui/material_ui.dart';

import 'db.dart';
import 'engine.dart';
import 'kernel.dart';
import 'llm.dart';
import 'ui.dart';

class MePage extends StatefulWidget {
  const MePage({super.key, required this.engine, required this.onChanged});
  final Engine engine;
  final VoidCallback onChanged;
  @override
  State<MePage> createState() => MePageState();
}

class MePageState extends State<MePage> {
  Engine get engine => widget.engine;
  Settings get cfg => engine.cfg;
  Store get store => engine.store;

  late final _llmBase = TextEditingController(text: cfg.llmBase);
  late final _llmModel = TextEditingController(text: cfg.llmModel);
  late final _llmKey = TextEditingController(text: cfg.llmKey);
  late final _asrBase = TextEditingController(text: cfg.asrBase);
  late final _asrModel = TextEditingController(text: cfg.asrModel);
  late final _asrKey = TextEditingController(text: cfg.asrKey);
  late final _vision = TextEditingController(text: cfg.visionModel);
  Map<String, bool> _consents = {};
  int _openJobs = 0;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    reload();
  }

  Future<void> reload() async {
    final c = await store.consents();
    final j = (await store.openJobs()).length;
    if (mounted) {
      setState(() {
        _consents = c;
        _openJobs = j;
      });
    }
  }

  Future<void> _save() async {
    cfg
      ..llmBase = _llmBase.text.trim()
      ..llmModel = _llmModel.text.trim()
      ..llmKey = _llmKey.text.trim()
      ..asrBase = _asrBase.text.trim()
      ..asrModel = _asrModel.text.trim()
      ..asrKey = _asrKey.text.trim()
      ..visionModel = _vision.text.trim();
    await cfg.save();
    widget.onChanged();
  }

  Future<void> _run(Future<String> Function() f) async {
    FocusScope.of(context).unfocus();
    setState(() => _busy = true);
    String msg;
    try {
      msg = await f();
    } catch (e) {
      msg = '$e';
    }
    if (!mounted) return;
    setState(() => _busy = false);
    toast(context, msg);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: kBg,
      appBar: AppBar(
        title: const Text('我的', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600)),
        centerTitle: true,
        backgroundColor: kBg,
        surfaceTintColor: Colors.transparent,
        toolbarHeight: 48,
        bottom: _busy ? const PreferredSize(preferredSize: Size.fromHeight(2), child: LinearProgressIndicator(minHeight: 2, color: kGreenDk)) : null,
      ),
      body: GestureDetector(
        onTap: () => FocusScope.of(context).unfocus(),
        child: ListView(padding: const EdgeInsets.only(bottom: 30), children: [
          _section('AI 对话和分类', '填了才能聊天、追问和自动打标签。接口需兼容 OpenAI 的 chat/completions，默认是 DeepSeek。', [
            _field('接口地址', _llmBase, hint: 'https://api.deepseek.com'),
            _field('模型', _llmModel, hint: 'deepseek-chat'),
            _field('密钥', _llmKey, hint: 'sk-…', secret: true),
            _field('看图模型', _vision, hint: '读截图用；留空则用上面的模型'),
            _buttons([
              ('保存', () => _run(() async {
                    await _save();
                    return '已保存';
                  })),
              ('测试连接', () => _run(() async {
                    await _save();
                    if (!cfg.hasLlm) return '请先把三项填全';
                    final v = await chatJson(cfg, '只输出 JSON 对象：{"ok": true}', [
                      {'role': 'user', 'content': '测试'}
                    ]);
                    if (v['ok'] != true) return '接口通了，但返回内容不符合预期：$v';
                    final kernel = Kernel.baseFor(cfg.llmBase) == null
                        ? '这个接口地址内核接不了，对话改走直连'
                        : (await Kernel.ready() ? Kernel.status : '${Kernel.status}，对话改走直连');
                    return '连接正常。对话内核：$kernel';
                  })),
            ]),
          ]),
          _section('语音转文字', '不填的话录音照常保存，只是 AI 听不懂语音。接口需兼容 OpenAI 的 audio/transcriptions。DeepSeek 不提供这个能力，要另找一家。', [
            _field('接口地址', _asrBase, hint: 'https://…/v1'),
            _field('模型', _asrModel),
            _field('密钥', _asrKey, secret: true),
            _buttons([
              ('保存', () => _run(() async {
                    await _save();
                    return '已保存';
                  })),
            ]),
          ]),
          _section('隐私', null, [
            _switch('保存录音', '以原始音质保存在这台手机里。关掉后不能录音，已有的录音不受影响。', 'voice_storage'),
            _switch('将来允许用于声音克隆', '只是记下你的意愿，现在不会用录音做任何克隆。', 'voice_cloning'),
          ]),
          _section('数据', null, [
            _action('补跑 AI 分析', _openJobs == 0 ? '没有待分析的记录' : '$_openJobs 条记录还没分析', () => _run(() async {
                  if (!cfg.hasLlm) return '请先配置 AI';
                  final r = await engine.reprocess();
                  await reload();
                  widget.onChanged();
                  return '处理 ${r[0]} 条，失败 ${r[1]} 条，还剩 ${r[2]} 条';
                })),
            _action('清空全部数据', '删除所有记录、录音和标签。AI 配置保留。', () async {
              final ok = await showDialog<bool>(
                  context: context,
                  builder: (d) => AlertDialog(
                        title: const Text('清空全部数据？'),
                        content: const Text('所有记录、录音、标签都会被删除，无法恢复。建议先到「印记」里导出一份。'),
                        actions: [
                          TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('取消')),
                          TextButton(onPressed: () => Navigator.pop(d, true), child: const Text('清空', style: TextStyle(color: kWarn))),
                        ],
                      ));
              if (ok != true) return;
              await store.wipeAll();
              await reload();
              widget.onChanged();
              if (mounted) toast(context, '已清空');
            }, danger: true),
          ]),
          const Padding(
            padding: EdgeInsets.fromLTRB(20, 18, 20, 0),
            child: Text(
              '数字印记 v$appVersion\n\n'
              '所有记录和录音只保存在这台手机里，没有我们的服务器。\n'
              '配置了 AI 以后，你说的文字会发给你填的那家 AI 服务用于回应和分类；配置了语音转文字以后，录音会发给那家服务转成文字。不配置就什么都不会发出去。\n'
              '密钥保存在系统钥匙串里，不会出现在导出包中。',
              style: TextStyle(fontSize: 12.5, color: kSub, height: 1.6),
            ),
          ),
        ]),
      ),
    );
  }

  Widget _section(String title, String? desc, List<Widget> kids) => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Padding(padding: const EdgeInsets.fromLTRB(20, 18, 20, 7), child: Text(title, style: const TextStyle(fontSize: 13, color: kSub))),
        Container(
          margin: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(10)),
          child: Column(children: kids),
        ),
        if (desc != null) Padding(padding: const EdgeInsets.fromLTRB(20, 7, 20, 0), child: Text(desc, style: const TextStyle(fontSize: 12, color: kSub, height: 1.5))),
      ]);

  Widget _field(String label, TextEditingController c, {String? hint, bool secret = false}) => Container(
        decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: Color(0xFFF0F0F0)))),
        padding: const EdgeInsets.symmetric(horizontal: 14),
        child: Row(children: [
          SizedBox(width: 74, child: Text(label, style: const TextStyle(fontSize: 15))),
          Expanded(
            child: TextField(
              controller: c,
              obscureText: secret,
              autocorrect: false,
              enableSuggestions: false,
              keyboardType: secret ? TextInputType.visiblePassword : TextInputType.url,
              style: const TextStyle(fontSize: 15),
              decoration: InputDecoration(hintText: hint, hintStyle: const TextStyle(color: Color(0xFFBBBBBB)), border: InputBorder.none, isDense: true, contentPadding: const EdgeInsets.symmetric(vertical: 14)),
            ),
          ),
        ]),
      );

  Widget _buttons(List<(String, VoidCallback)> bs) => Padding(
        padding: const EdgeInsets.all(10),
        child: Row(children: [
          for (final (i, b) in bs.indexed) ...[
            if (i > 0) const SizedBox(width: 10),
            Expanded(
              child: TextButton(
                onPressed: _busy ? null : b.$2,
                style: TextButton.styleFrom(
                    backgroundColor: i == 0 ? kGreenDk : const Color(0xFFF2F2F2),
                    foregroundColor: i == 0 ? Colors.white : kInk,
                    padding: const EdgeInsets.symmetric(vertical: 10),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6))),
                child: Text(b.$1),
              ),
            ),
          ],
        ]),
      );

  Widget _switch(String title, String desc, String item) => Container(
        decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: Color(0xFFF0F0F0)))),
        padding: const EdgeInsets.fromLTRB(14, 9, 8, 9),
        child: Row(children: [
          Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title, style: const TextStyle(fontSize: 15)),
            Text(desc, style: const TextStyle(fontSize: 12, color: kSub, height: 1.45)),
          ])),
          Switch(
            value: _consents[item] ?? false,
            activeTrackColor: kGreenDk,
            onChanged: (v) async {
              await store.setConsent(item, v);
              await reload();
              widget.onChanged();
            },
          ),
        ]),
      );

  Widget _action(String title, String desc, VoidCallback f, {bool danger = false}) => InkWell(
        onTap: _busy ? null : f,
        child: Container(
          decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: Color(0xFFF0F0F0)))),
          padding: const EdgeInsets.fromLTRB(14, 11, 10, 11),
          child: Row(children: [
            Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(title, style: TextStyle(fontSize: 15, color: danger ? kWarn : kInk)),
              Text(desc, style: const TextStyle(fontSize: 12, color: kSub)),
            ])),
            const Icon(Icons.chevron_right, size: 18, color: Color(0xFFBBBBBB)),
          ]),
        ),
      );
}
