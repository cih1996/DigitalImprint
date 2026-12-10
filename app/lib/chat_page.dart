// 「对话」页：微信式的单一聊天窗口。
// 默认你说的话进树洞；从加号面板进入答题、配音、多种语气时，按当前流程（_flow）处理。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:image_picker/image_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';

import 'db.dart';
import 'engine.dart';
import 'ui.dart';

class ChatItem {
  ChatItem(Json r)
      : id = r['id'] as int,
        t = r['t'] as int,
        who = r['who'] as String,
        kind = r['kind'] as String,
        text = r['text'] as String?,
        audioId = r['audio_id'] as String?,
        meta = r['meta'] is Map ? Map<String, dynamic>.from(r['meta'] as Map) : {};
  final int id, t;
  final String who, kind;
  final String? text, audioId;
  final Map<String, dynamic> meta;
}

typedef QuickReply = (String, Future<void> Function());

final _rng = Random();
T _pick<T>(List<T> xs) => xs[_rng.nextInt(xs.length)];

class ChatPage extends StatefulWidget {
  const ChatPage({super.key, required this.engine});
  final Engine engine;
  @override
  State<ChatPage> createState() => ChatPageState();
}

class ChatPageState extends State<ChatPage> {
  Engine get engine => widget.engine;
  Store get store => engine.store;

  final _items = <ChatItem>[]; // 旧的在前
  List<QuickReply> _chips = [];
  bool _typing = false, _voiceMode = false, _panel = false, _thought = false;
  bool _historyDone = false, _loadingMore = false, _noLlmNoted = false;
  Map<String, dynamic>? _flow;
  Map<String, bool> _consents = {};
  Json? _now; // 用户标的此刻：心情、状态、场景
  final _labels = <String, List<Json>>{};

  final _input = TextEditingController();
  final _focus = FocusNode();
  final _scroll = ScrollController();

  final _rec = AudioRecorder();
  bool _pressing = false, _recording = false, _recCancel = false;
  double _recY = 0;
  int _recSecs = 0;
  DateTime _recT0 = DateTime.now();
  Timer? _recTimer;

  @override
  void initState() {
    super.initState();
    _focus.addListener(() {
      if (_focus.hasFocus && _panel) setState(() => _panel = false);
    });
    _scroll.addListener(() {
      if (_scroll.hasClients && _scroll.position.pixels > _scroll.position.maxScrollExtent - 200) _loadMore();
    });
    Playback.instance.playing.addListener(_refresh);
    _start();
  }

  @override
  void dispose() {
    Playback.instance.playing.removeListener(_refresh);
    _recTimer?.cancel();
    _rec.dispose();
    super.dispose();
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  /// 其他页面改了数据（删除记录、清空、改标注）后调用，重新读聊天记录。
  Future<void> reload() async {
    _items.clear();
    _labels.clear();
    _historyDone = false;
    _chips = [];
    final f = await store.kvGet('flow');
    _flow = f == null ? null : Map<String, dynamic>.from(jsonDecode(f) as Map);
    await _loadMore();
  }

  Future<void> _start() async {
    _consents = await store.consents();
    _now = await engine.now();
    final f = await store.kvGet('flow');
    if (f != null) _flow = Map<String, dynamic>.from(jsonDecode(f) as Map);
    await _loadMore();
    if (_flow != null) {
      if (_flow!['stage'] == 'clips' || _flow!['stage'] == 'voice') setState(() => _voiceMode = true);
      return;
    }
    final today = DateTime.now().toIso8601String().substring(0, 10);
    if (_items.isEmpty) {
      await store.kvSet('auto_day', today);
      await _typingFor(500);
      await _ai('你好，我是你的数字印记。');
      await _typingFor(700);
      await _ai('我想慢慢认识你：你平时怎么说话、遇到事心里怎么想、不同心情下声音是什么样。时间久了，我就能记住一个很真实的你。');
      await _typingFor(700);
      await _ai('你可以随时来跟我吐槽今天的事，也可以让我问你问题。最省事的办法是点右下角的「+」传聊天截图，再说一句当时心里怎么想的。「+」里还能记动作习惯、和你的分身聊天。所有内容都只存在你这台手机里。', _openers());
    } else if (await store.kvGet('auto_day') != today) {
      await store.kvSet('auto_day', today);
      await _typingFor(600);
      final h = DateTime.now().hour;
      final hi = h < 5 ? '这么晚还没睡？' : h < 11 ? '早。' : h < 14 ? '中午好。' : h < 18 ? '下午好。' : '晚上好。';
      await _ai(hi + _pick(['今天过得怎么样？', '今天有什么想说的吗？', '今天遇到什么事了没？']), _openers());
    }
  }

  List<QuickReply> _openers() => [
        ('问我一个问题', () => _askDaily()),
        ('我想吐槽', () => _ai(_pick(['说吧，我听着。', '嗯，你说。']))),
      ];

  // ---------- 消息 ----------

  Future<void> _loadMore() async {
    if (_historyDone || _loadingMore) return;
    _loadingMore = true;
    final rows = await store.chatPage(beforeId: _items.isEmpty ? null : _items.first.id, limit: 40);
    if (rows.length < 40) _historyDone = true;
    _items.insertAll(0, rows.reversed.map(ChatItem.new));
    _loadingMore = false;
    _refresh();
  }

  Future<ChatItem> _add(String who, String kind, {String? text, String? audioId, Map<String, dynamic>? meta}) async {
    final t = DateTime.now().millisecondsSinceEpoch;
    final id = await store.addChat(who, kind, text: text, audioId: audioId, meta: meta, t: t);
    final item = ChatItem({'id': id, 't': t, 'who': who, 'kind': kind, 'text': text, 'audio_id': audioId, 'meta': meta});
    _items.add(item);
    _refresh();
    if (_scroll.hasClients) _scroll.jumpTo(0);
    return item;
  }

  Future<void> _ai(String text, [List<QuickReply> chips = const []]) async {
    _chips = chips;
    await _add('ai', 'text', text: text);
  }

  Future<void> _sys(String text) => _add('sys', 'sys', text: text);

  Future<void> _typingFor(int ms) async {
    setState(() => _typing = true);
    await Future.delayed(Duration(milliseconds: ms));
    if (mounted) setState(() => _typing = false);
  }

  Future<void> _setFlow(Map<String, dynamic>? f) async {
    _flow = f;
    await store.kvSet('flow', f == null ? null : jsonEncode(f));
    _refresh();
  }

  Future<void> _setMeta(ChatItem item, String k, dynamic v) async {
    item.meta[k] = v;
    await store.updateChatMeta(item.id, item.meta);
  }

  Future<void> _loadLabels(String audioId) async {
    _labels[audioId] = await store.labels(audioId);
    _refresh();
  }

  // ---------- 树洞 ----------

  Future<String?> _getSid() async {
    final s = await store.kvGet('sid');
    if (s == null) return null;
    final m = jsonDecode(s) as Map;
    // 半小时没说话就算新话题
    return DateTime.now().millisecondsSinceEpoch - (m['at'] as int) < 30 * 60 * 1000 ? m['id'] as String : null;
  }

  /// 标一下此刻的心情、状态、在哪。之后三小时内说的话都带着它，记录才知道是在什么情况下说的。
  Future<void> _editNow() async {
    _focus.unfocus();
    final r = await showNowSheet(context, init: _now);
    if (r == null) return;
    await engine.setNow(r);
    _now = await engine.now();
    _refresh();
  }

  Future<void> _treehole(ChatItem item, {String? text, String? audioId}) async {
    _now = await engine.now(); // 过期了就不再显示
    setState(() => _typing = true);
    Json res;
    try {
      res = await engine.treehole(sessionId: await _getSid(), text: text, audioId: audioId, thought: _thought);
    } catch (e) {
      setState(() => _typing = false);
      await _sys('没存上：$e');
      return;
    }
    if (!mounted) return;
    setState(() => _typing = false);
    await store.kvSet('sid', jsonEncode({'id': res['session_id'], 'at': DateTime.now().millisecondsSinceEpoch}));
    await _setMeta(item, 'entry_id', res['entry_id']);
    if (audioId != null) {
      if (text == null && res['text'] != null) await _setMeta(item, 'transcript', res['text']);
      await _loadLabels(audioId);
    }
    if (res['asr_error'] != null) await _sys('语音转文字失败：${res['asr_error']}');
    if (res['reply'] != null) {
      await _ai(res['reply'] as String);
      // 语气标注在后台整理，做完了再把 AI 预填的标注刷出来
      if (audioId != null) {
        engine.idle().then((_) {
          if (mounted) _loadLabels(audioId);
        });
      }
    } else if (res['reason'] == 'llm_error') {
      await _sys('已记下，但 AI 这次没回应：${res['error']}');
    } else if (!_noLlmNoted) {
      _noLlmNoted = true;
      await _sys(res['reason'] == 'no_transcript'
          ? '语音已保存。还没配置语音转文字，AI 暂时听不懂语音（可在「我的」里配置）'
          : '已记下。AI 还没配置，到「我的」里填上密钥就能聊起来');
    }
  }

  // ---------- 今日一问 ----------

  Future<void> _askDaily() async {
    setState(() => _panel = false);
    // 配了 AI 就让它按你已有的记录现出一道带情境的题；没配或出题失败，用内置题库
    Json? q;
    if (engine.cfg.hasLlm) {
      setState(() => _typing = true);
      try {
        q = await engine.aiQuestion();
      } catch (_) {}
      if (!mounted) return;
      setState(() => _typing = false);
    }
    if (q == null) {
      q = await engine.nextQuestion();
      if (q == null) return _ai('题库空了。');
      await _typingFor(500);
    }
    final meta = {
      'dimension': q['dimension'],
      'voice': q['voice'],
      'retest': q['retest'],
      if (q['ai'] == true) ...{'ai': true, 'scene': q['scene'], 'mood': q['mood'], 'state': q['state']},
    };
    final skips = <QuickReply>[('跳过', () => _skipDaily(false)), ('换一题', () => _skipDaily(true))];
    if (q['kind'] == '多版本') {
      await _setFlow({'type': 'variant', 'stage': 'clips', 'q': q, 'text': q['text'], 'clips': []});
      await _add('ai', 'question', text: q['text'] as String, meta: meta);
      await _ai('每录一段，我问你是什么语气。录完点上面的「完成」。', skips);
      setState(() => _voiceMode = true);
      return;
    }
    await _setFlow({'type': 'daily', 'stage': 'said', 'q': q, 'said': [], 'audios': []});
    _chips = skips;
    await _add('ai', 'question', text: q['text'] as String, meta: meta);
  }

  /// AI 出的题：把情境和问题拼成完整的题面存下来。题库里的题返回 null（引擎自己查）。
  String? _qPrompt(Map q) => q['ai'] == true ? '${Engine.ctxText(q, sep: '；')}\n${q['text']}' : null;

  Map? _qMeta(Map q) => q['ai'] == true ? {'ai': true, 'scene': q['scene'], 'mood': q['mood'], 'state': q['state']} : null;

  Future<void> _skipDaily(bool another) async {
    final q = _flow?['q'] as Map?;
    await _setFlow(null);
    setState(() => _voiceMode = false);
    if (q != null) await engine.answer(questionId: q['id'] as String, promptText: _qPrompt(q), skipped: true);
    if (another) return _askDaily();
    await _ai(_pick(['好，这题跳过。', '没事，不想答就不答。']));
  }

  Future<void> _dailyInput({String? text, String? audioId}) async {
    final f = _flow!;
    if (f['stage'] == 'said') {
      if (text != null) (f['said'] as List).add(text);
      if (audioId != null) (f['audios'] as List).add(audioId);
      final kind = (f['q'] as Map)['kind'];
      if (kind == '情境' || kind == '配音') {
        f['stage'] = 'thought';
        await _setFlow(f);
        await _typingFor(700);
        await _ai(_pick(['那你心里其实怎么想的？', '嘴上这么说，心里呢？', '那一刻心里真实的想法是什么？']), [
          ('心里也是这么想的', _submitDaily),
          ('不想说', _submitDaily),
        ]);
        return;
      }
    } else {
      if (text != null) f['thought'] = f['thought'] == null ? text : '${f['thought']}\n$text';
      if (audioId != null) (f['audios'] as List).add(audioId);
    }
    await _submitDaily();
  }

  Future<void> _submitDaily() async {
    final f = _flow!;
    await _setFlow(null);
    setState(() => _typing = true);
    final audios = (f['audios'] as List).cast<String>();
    Json res;
    try {
      res = await engine.answer(
        questionId: (f['q'] as Map)['id'] as String,
        promptText: _qPrompt(f['q'] as Map),
        meta: _qMeta(f['q'] as Map),
        said: (f['said'] as List).join('\n'),
        thought: f['thought'] as String?,
        clips: [for (final a in audios) Clip(a)],
      );
    } catch (e) {
      setState(() => _typing = false);
      await _sys('没存上：$e');
      return;
    }
    if (!mounted) return;
    setState(() => _typing = false);
    for (final a in audios) {
      await _loadLabels(a);
    }
    final gap = f['thought'] != null && (f['said'] as List).isNotEmpty;
    final reply = (res['reply'] as String?) ??
        (gap ? _pick<String>(['嘴上和心里不太一样哈，我都记下了。', '这个反差挺真实的，记住了。']) : _pick<String>(['记下了。', '嗯，记住了。', '好，收到。']));
    await _ai(reply, [
      ('再来一题', () => _askDaily()),
      ('先这样', () => _ai(_pick(['好，有事随时来找我说。', '行，想吐槽了随时来。']))),
    ]);
  }

  // ---------- 记行为：不同状态下身体会做什么 ----------

  static const _states = ['紧张', '生气', '开心', '思考', '尴尬', '累了', '无聊', '难过', '放松', '专注'];

  Future<void> _startBehavior() async {
    setState(() {
      _panel = false;
      _voiceMode = false;
    });
    await _setFlow({'type': 'behavior', 'stage': 'state'});
    await _ai('记一下现实里的你。选一个状态，或者直接打字告诉我是什么状态：', [
      for (final s in _states) (s, () => _behaviorState(s)),
      ('别人眼里的我', () => _behaviorState('别人眼里的我')),
    ]);
  }

  Future<void> _behaviorState(String state) async {
    final q = state == '别人眼里的我'
        ? '别人说过你有什么标志性的动作、表情或者习惯吗？包括你自己没注意到、被人指出来的。'
        : _pick([
            '你$state的时候，身体会做什么？手、脚、表情、姿势，还有会去干什么，想到什么说什么。',
            '$state的时候你一般是什么样子？有什么小动作、什么表情、会做什么事？',
          ]);
    await _setFlow({'type': 'behavior', 'stage': 'desc', 'state': state, 'q': q});
    await _typingFor(400);
    await _ai(q);
  }

  Future<void> _behaviorInput({String? text, String? audioId}) async {
    final f = _flow!;
    if (f['stage'] == 'state') {
      if (text == null) return _ai('先告诉我是什么状态，打字或者点上面的选项。');
      return _behaviorState(text);
    }
    await _setFlow(null);
    setState(() => _typing = true);
    Json res;
    try {
      res = await engine.answer(
        mode: 'behavior',
        promptText: f['q'] as String,
        said: text,
        clips: [if (audioId != null) Clip(audioId)],
        meta: {
          'state': [f['state']]
        },
      );
    } catch (e) {
      setState(() => _typing = false);
      await _sys('没存上：$e');
      return;
    }
    if (!mounted) return;
    setState(() => _typing = false);
    if (audioId != null) await _loadLabels(audioId);
    await _ai((res['reply'] as String?) ?? _pick<String>(['记下了。', '嗯，这个很有画面，记住了。', '好，收到。']), [
      ('再说一个状态', _startBehavior),
      ('先这样', () => _ai(_pick(['好。在「印记」的「行为」里能看到。', '行，想起来了随时补。']))),
    ]);
  }

  // ---------- 传截图：聊天记录截图，逐张配上当时的内心想法 ----------

  bool _shotNoted = false;

  Future<void> _startShot() async {
    setState(() {
      _panel = false;
      _voiceMode = false;
    });
    if (_flow != null) return toast(context, '先把当前这件事做完');
    List<XFile> picked;
    try {
      // 宽度压到 1400 以内，文字仍然清晰，体积小很多
      picked = await ImagePicker().pickMultiImage(maxWidth: 1400, imageQuality: 88, limit: 9);
    } catch (e) {
      if (mounted) toast(context, '打不开相册：$e');
      return;
    }
    if (picked.isEmpty) return;
    final ids = <String>[];
    for (final x in picked) {
      ids.add(await store.saveImage(File(x.path)));
    }
    await _setFlow({'type': 'shot', 'queue': ids, 'cur': 0, 'group': []});
    await _shotAsk();
  }

  /// 展示队列里的当前这张，并问心里想法。
  Future<void> _shotAsk() async {
    final f = _flow!;
    final queue = (f['queue'] as List).cast<String>();
    final cur = f['cur'] as int;
    await _add('me', 'image', meta: {'image_id': queue[cur]});
    final more = cur < queue.length - 1;
    await _ai(
        queue.length == 1
            ? '发这些话的时候，你心里其实是怎么想的？'
            : '第 ${cur + 1} 张（共 ${queue.length} 张）。这段对话的时候，你心里怎么想的？',
        _shotChips(more));
  }

  List<QuickReply> _shotChips(bool more) => [
        (_flow?['person'] == null ? '先选对方是谁' : '换个对方', _shotPerson),
        ('没什么特别的想法', () => _shotInput(null)),
        if (more) ('和下一张连着，一起说', _shotChain),
      ];

  /// 这张截图里对面是谁：关系、多亲、什么性格。选了以后这一批截图都按这个人记，除非再换。
  Future<void> _shotPerson() async {
    final p = await _pickPerson(_flow?['person'] as Map?);
    final f = _flow;
    if (f == null || f['type'] != 'shot') return;
    if (p != null) {
      f['person'] = p;
      await _setFlow(f);
    }
    final more = (f['cur'] as int) < (f['queue'] as List).length - 1;
    await _ai(p == null ? '没选也行。那这段对话的时候，你心里怎么想的？' : '好，对方是${Engine.personBrief(p)}。那这段对话的时候，你心里怎么想的？', _shotChips(more));
  }

  /// 这张和下一张是同一段对话：先攒着，下一张再一起配想法。
  Future<void> _shotChain() async {
    final f = _flow!;
    (f['group'] as List).add((f['queue'] as List)[f['cur'] as int]);
    f['cur'] = (f['cur'] as int) + 1;
    await _setFlow(f);
    await _shotAsk();
  }

  Future<void> _shotInput(String? thought) async {
    final f = _flow!;
    final queue = (f['queue'] as List).cast<String>();
    final cur = f['cur'] as int;
    final ids = [...(f['group'] as List).cast<String>(), queue[cur]];
    final eid = await engine.saveShot(ids, thought, person: f['person'] as Map?);
    // 看图比较慢，放到后台；读完了再把回应发出来
    _analyzeShot(eid);
    if (cur < queue.length - 1) {
      f['cur'] = cur + 1;
      f['group'] = [];
      await _setFlow(f);
      return _shotAsk();
    }
    await _setFlow(null);
    if (!engine.cfg.hasLlm) {
      await _ai('截图和你的想法都存好了。AI 还没配置，所以图里的内容暂时读不出来；配好以后到「我的」里点「补跑 AI 分析」。');
    } else if (!_shotNoted) {
      _shotNoted = true;
      await _ai('存好了。我在看图，读出来的对话会放到「印记」里。提醒一下：截图会发给你配置的那家 AI 服务，里面有别人的消息。');
    } else {
      await _ai(_pick(['存好了，我看看图。', '收到，我读一下。']));
    }
  }

  Future<void> _analyzeShot(String entryId) async {
    if (!engine.cfg.hasLlm) return;
    try {
      final reply = await engine.processJob(entryId);
      if (reply != null && mounted) await _add('ai', 'text', text: reply);
    } catch (e) {
      if (mounted) await _sys('有一张截图没读出来：$e。可以稍后在「我的」里补跑分析，或检查看图模型的配置');
    }
  }

  void _viewImage(File f) {
    showDialog(
      context: context,
      builder: (ctx) => GestureDetector(
        onTap: () => Navigator.pop(ctx),
        child: Container(color: Colors.black, alignment: Alignment.center, child: InteractiveViewer(maxScale: 5, child: Image.file(f))),
      ),
    );
  }

  /// 聊天里的截图缩略图。
  Widget _imageView(ChatItem it) {
    return FutureBuilder<Json?>(
      future: store.getImage(it.meta['image_id'] as String),
      builder: (_, snap) {
        if (snap.connectionState != ConnectionState.done) return const SizedBox(width: 130, height: 180);
        final im = snap.data;
        if (im == null) return _bubble(const Text('[截图已删除]', style: TextStyle(fontSize: 14, color: kSub)), Colors.white);
        final f = store.imageFile(im);
        return GestureDetector(
          onTap: () => _viewImage(f),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 140, maxHeight: 240),
              child: Image.file(f, fit: BoxFit.cover, cacheWidth: 420),
            ),
          ),
        );
      },
    );
  }

  // ---------- 分身对话：AI 用你的档案扮演你，你来检验像不像 ----------

  static const _roles = ['朋友', '同事', '上司', '父母', '伴侣', '陌生人'];

  Future<void> _startTwin() async {
    setState(() {
      _panel = false;
      _voiceMode = false;
      _thought = false;
    });
    if (!engine.cfg.hasLlm) {
      return _ai('分身要靠 AI 来扮演你，得先到「我的」里填上 AI 密钥。');
    }
    final n = ((await store.stats())['entries'] as int);
    if (n < 15) {
      await _ai('先说一声：我现在只记了你 $n 条内容，了解得还少，扮演出来多半不太像。你聊得越多、答得越多，分身就越像。');
    }
    await _setFlow({'type': 'twin', 'stage': 'role'});
    final known = (await store.people()).take(5).toList();
    await _ai('现在换我来当「你」。你想用谁的身份来跟「你」说话？选一个，接着定一下你们有多亲、TA 是什么性格。', [
      for (final x in known) ('${x['name']}${x['relation'] != null ? '（${x['relation']}）' : ''}', () => _twinRole(x)),
      for (final r in _roles) (r, () => _twinRole({'relation': r})),
    ]);
  }

  /// 弹出"对面是谁"：关系、亲近程度滑块、性格。填了称呼的会记进人物里，下次直接选。
  Future<Json?> _pickPerson(Map? init) async {
    _focus.unfocus();
    final r = await showPersonSheet(context, people: await store.people(), init: init);
    final p = Engine.personClean(r);
    await engine.savePerson(p);
    return p;
  }

  Future<void> _twinRole(Map init) async {
    final p = await _pickPerson(init) ?? Engine.personClean(init);
    if (p == null || _flow?['type'] != 'twin') return;
    await _setFlow({'type': 'twin', 'stage': 'scene', 'role': p['relation'] ?? p['name'] ?? '熟人', 'person': p});
    await _sys('对面是：${Engine.personText(p)}');
    await _twinAskScene();
  }

  /// 定情境：没有背景、心情和状态，分身回成什么样都说得通，也就没法判断像不像。
  Future<void> _twinAskScene() async {
    final role = _flow!['role'] as String;
    setState(() => _typing = true);
    var list = <Json>[];
    try {
      list = await engine.twinScenarios(role, person: _flow!['person'] as Map?);
    } catch (_) {}
    final now = await engine.now();
    if (!mounted) return;
    setState(() => _typing = false);
    if (_flow?['type'] != 'twin' || _flow?['stage'] != 'scene') return;
    await _ai('先定一下「你」此刻的情境：在哪、刚发生了什么、什么心情、什么状态。同一句话，累的时候和开心的时候你回的不一样，定了情境才好判断像不像。\n选一个，或者自己打一段。', [
      for (final s in list) ('${s['scene']}（${Engine.ctxShort({'mood': s['mood'], 'state': s['state']})}）', () => _twinScene(s)),
      if (now != null) ('就按我此刻的状态：${Engine.ctxShort(now)}', () => _twinScene(now)),
    ]);
  }

  Future<void> _twinScene(Map ctx) async {
    final f = _flow!;
    await engine.twinEnd(); // 换了情境就是一段新的对话
    f
      ..['stage'] = 'chat'
      ..['ctx'] = {
        for (final k in const ['scene', 'mood', 'state'])
          if (ctx[k] != null) k: ctx[k]
      }
      ..['history'] = []
      ..['sid'] = newId();
    await _setFlow(f);
    await _sys('分身对话开始。你是${Engine.personBrief(f['person'] as Map?)}，对面是「你」。\n「你」此刻：${Engine.ctxText(f['ctx'] as Map)}\n这里说的话不会算作你本人的记录');
  }

  Future<void> _twinInput(String text) async {
    final f = _flow!;
    if (f['stage'] == 'role') return _twinRole({'relation': text});
    if (f['stage'] == 'scene') return _twinScene({'scene': text});
    if (f['fix'] != null) return _twinFix(text);
    final ctx = f['ctx'] as Map?;
    final history = (f['history'] as List).map((m) => Map<String, String>.from(m as Map)).toList()
      ..add({'role': 'user', 'content': text});
    setState(() => _typing = true);
    Json res;
    try {
      res = await engine.twinReply(f['role'] as String, history, sessionId: f['sid'] as String?, ctx: ctx, person: f['person'] as Map?);
    } catch (e) {
      setState(() => _typing = false);
      await _sys('分身这次没回上来：$e');
      return;
    }
    if (!mounted || _flow?['type'] != 'twin') return;
    setState(() => _typing = false);
    final replies = (res['replies'] as List).cast<String>();
    final evalId = await store.addEval(
        role: f['role'] as String,
        incoming: text,
        reply: replies.join('\n'),
        inner: res['inner'] as String?,
        model: engine.cfg.llmModel,
        context: {...?ctx, if (f['person'] != null) 'person': f['person']});
    for (final (i, r) in replies.indexed) {
      final last = i == replies.length - 1;
      await _add('ai', 'twin', text: r, meta: last ? {'eval_id': evalId, 'inner': res['inner'], 'ctx': Engine.ctxShort(ctx, sceneMax: 40)} : null);
    }
    history.add({'role': 'assistant', 'content': replies.join('\n')});
    // 只带最近的往来，免得越聊越长
    f['history'] = history.length > 24 ? history.sublist(history.length - 24) : history;
    await _setFlow(f);
  }

  Future<void> _rateTwin(ChatItem it, bool liked) async {
    final id = it.meta['eval_id'] as String;
    await store.rateEval(id, liked);
    await _setMeta(it, 'liked', liked);
    _refresh();
    if (liked || _flow?['type'] != 'twin') return;
    _flow!['fix'] = id;
    await _setFlow(_flow);
    await _ai('那换成是你，这句你会怎么回？打出来，我记成你的原话。', [
      ('算了，不改', () async {
        _flow?.remove('fix');
        await _setFlow(_flow);
      }),
    ]);
  }

  /// 用户示范"我会这么回"：这是最可信的原话，存进正式记录，并替换掉对话里分身那句。
  Future<void> _twinFix(String text) async {
    final f = _flow!;
    final ev = await store.getEval(f['fix'] as String);
    f.remove('fix');
    if (ev != null) {
      await store.rateEval(ev['id'] as String, false, correction: text);
      await engine.answer(
        mode: 'correction',
        promptText: ev['incoming'] as String,
        said: text,
        meta: {'addressee': ev['role'], 'twin_reply': ev['reply'], ...?(ev['context'] as Map?)},
      );
      final history = (f['history'] as List);
      if (history.isNotEmpty && (history.last as Map)['role'] == 'assistant') {
        history[history.length - 1] = {'role': 'assistant', 'content': text};
      }
      await engine.twinCorrect(f['sid'] as String?, text);
    }
    await _setFlow(f);
    await _sys('记下了。这句会作为你的原话，分身以后照着学');
  }

  Future<void> _endTwin() async {
    await _setFlow(null);
    await engine.twinEnd();
    final s = await store.evalScore();
    await _sys(s[0] == 0 ? '分身对话结束' : '分身对话结束。到目前为止你评过 ${s[0]} 句，其中 ${s[1]} 句像你');
  }

  // ---------- 配音 ----------

  Future<void> _startDubbing() async {
    setState(() {
      _panel = false;
      _voiceMode = false;
    });
    await _setFlow({'type': 'dubbing', 'stage': 'text'});
    await _ai('把你要配音的那句话发给我。可以是今天说过的一句话，或者发出去的一条消息。');
  }

  Future<void> _dubbingInput({String? text, String? audioId}) async {
    final f = _flow!;
    if (f['stage'] == 'text') {
      if (text == null) return _ai('先把那句话用文字发给我，再录音。');
      f['text'] = text;
      f['stage'] = 'voice';
      await _setFlow(f);
      await _typingFor(400);
      await _ai('好。现在按住下面的按钮，用你当时的口气把这句念一遍。');
      setState(() => _voiceMode = true);
      return;
    }
    if (audioId == null) return _ai('这一步要录音：按住下面的按钮说。');
    await _setFlow(null);
    await engine.answer(mode: 'dubbing', said: f['text'] as String, clips: [Clip(audioId)]);
    await _loadLabels(audioId);
    setState(() => _voiceMode = false);
    await _ai('收到。当时是什么语气？标一下，以后才能还原出你不同情绪下的声音。', [
      ('标语气', () => _editLabel(audioId, 'reenact')),
      ('不标了', () async {}),
    ]);
  }

  // ---------- 多种语气 ----------

  static const _variantMoods = ['真心', '开心', '不耐烦', '无奈', '生气', '敷衍', '撒娇', '疲惫'];

  Future<void> _startVariant() async {
    setState(() {
      _panel = false;
      _voiceMode = false;
    });
    await _setFlow({'type': 'variant', 'stage': 'text', 'clips': []});
    await _ai('发一句你平时常说的话给我，比如「行吧」「好的」「随便」。然后用几种不同的语气各说一遍。');
  }

  Future<void> _variantInput({String? text, String? audioId}) async {
    final f = _flow!;
    if (f['stage'] == 'text') {
      if (text == null) return _ai('先发一句文字。');
      f['text'] = text;
      f['stage'] = 'clips';
      await _setFlow(f);
      await _typingFor(400);
      await _ai('好，用不同语气说「$text」。每录一段，我问你是什么语气；录完点上面的「完成」。');
      setState(() => _voiceMode = true);
      return;
    }
    if (audioId == null) return _ai('这一步要录音：按住下面的按钮说。');
    (f['clips'] as List).add(audioId);
    await _setFlow(f);
    await _ai('这段是什么语气？', [
      for (final m in _variantMoods)
        (
          m,
          () async {
            await store.addLabel(audioId, 'user', true, {'mood': [m], 'authenticity': 'acted', 'custom_tags': []});
            await _loadLabels(audioId);
          }
        ),
      ('自己标', () => _editLabel(audioId, 'acted')),
    ]);
  }

  Future<void> _finishVariant() async {
    final f = _flow!;
    final clips = (f['clips'] as List).cast<String>();
    if (clips.isEmpty) return toast(context, '还没录');
    final q = f['q'] as Map?;
    await _setFlow(null);
    setState(() {
      _voiceMode = false;
      _chips = [];
    });
    await engine.answer(
      questionId: q?['id'] as String?,
      mode: q == null ? 'variant' : null,
      promptText: q == null ? '用不同语气说「${f['text']}」' : null,
      said: q == null ? f['text'] as String : null,
      clips: [for (final c in clips) Clip(c)],
    );
    await _ai('${clips.length} 种语气都记下了。同一句话不同语气，是以后还原你声音最好的素材。');
  }

  // ---------- 发送入口 ----------

  bool get _thoughtNow => _thought || _flow?['stage'] == 'thought' || _flow?['type'] == 'shot';

  Future<void> _onText(String text) async {
    _chips = [];
    final twin = _flow?['type'] == 'twin' && _flow?['stage'] == 'chat';
    final item = await _add('me', _thoughtNow ? 'thought' : 'text',
        text: text, meta: twin ? {'as': _flow!['fix'] != null ? '我会这么回' : '扮演${_flow!['role']}'} : null);
    switch (_flow?['type']) {
      case 'daily':
        return _dailyInput(text: text);
      case 'twin':
        return _twinInput(text);
      case 'shot':
        return _shotInput(text);
      case 'behavior':
        return _behaviorInput(text: text);
      case 'dubbing':
        return _dubbingInput(text: text);
      case 'variant':
        return _variantInput(text: text);
      default:
        return _treehole(item, text: text);
    }
  }

  Future<void> _onVoice(File tmp, int wallMs) async {
    if (_flow?['type'] == 'twin' || _flow?['type'] == 'shot') {
      tmp.delete().ignore();
      return toast(context, _flow?['type'] == 'twin' ? '分身对话先只支持打字' : '给截图配想法先只支持打字');
    }
    _chips = [];
    final info = await _wavInfo(tmp);
    final id = await store.saveAudio(tmp,
        durationMs: info?.$3 ?? wallMs, sampleRate: info?.$1, channels: info?.$2, device: 'ios');
    final type = _flow?['type'];
    final auth = type == 'variant' ? 'acted' : (type == null ? 'live' : 'reenact');
    final item = await _add('me', 'voice',
        audioId: id, meta: {'dur': info?.$3 ?? wallMs, 'thought': _thoughtNow, 'auth': auth});
    _labels[id] = [];
    switch (type) {
      case 'daily':
        return _dailyInput(audioId: id);
      case 'behavior':
        return _behaviorInput(audioId: id);
      case 'dubbing':
        return _dubbingInput(audioId: id);
      case 'variant':
        return _variantInput(audioId: id);
      default:
        return _treehole(item, audioId: id);
    }
  }

  /// 读 WAV 文件头，取 (采样率, 声道数, 时长毫秒)。读不出来返回 null，时长改用计时值。
  Future<(int, int, int)?> _wavInfo(File f) async {
    try {
      final raf = await f.open();
      final len = await raf.length();
      final head = await raf.read(min(len, 65536));
      await raf.close();
      final bd = ByteData.sublistView(head);
      if (String.fromCharCodes(head.sublist(0, 4)) != 'RIFF') return null;
      int? rate, ch, blockAlign;
      var off = 12;
      while (off + 8 <= head.length) {
        final tag = String.fromCharCodes(head.sublist(off, off + 4));
        final size = bd.getUint32(off + 4, Endian.little);
        if (tag == 'fmt ') {
          ch = bd.getUint16(off + 10, Endian.little);
          rate = bd.getUint32(off + 12, Endian.little);
          blockAlign = bd.getUint16(off + 20, Endian.little);
        } else if (tag == 'data') {
          if (rate == null || ch == null || blockAlign == null || blockAlign == 0) return null;
          final dataBytes = min(size, len - off - 8);
          return (rate, ch, (dataBytes / blockAlign / rate * 1000).round());
        }
        off += 8 + size + (size.isOdd ? 1 : 0);
      }
    } catch (_) {}
    return null;
  }

  // ---------- 语气标注 ----------

  Future<void> _editLabel(String audioId, String defaultAuth) async {
    final best = Store.bestLabel(_labels[audioId] ?? await store.labels(audioId));
    final init = {'authenticity': defaultAuth, ...?(best?['label'] as Map?)};
    if (!mounted) return;
    final l = await showLabelSheet(context, init: init);
    if (l == null) return;
    await store.addLabel(audioId, 'user', true, l);
    await _loadLabels(audioId);
  }

  Future<void> _confirmAiLabel(String audioId, Map label, String defaultAuth) async {
    await store.addLabel(audioId, 'user', true, {'authenticity': defaultAuth, ...label});
    await _loadLabels(audioId);
  }

  // ---------- 录音 ----------

  Future<void> _recDown(double y) async {
    if (_consents['voice_storage'] != true) return _askVoiceConsent();
    _pressing = true;
    _recY = y;
    _recCancel = false;
    if (!await _rec.hasPermission()) {
      _pressing = false;
      if (mounted) toast(context, '没有麦克风权限，请到系统设置里允许');
      return;
    }
    if (!_pressing) return; // 授权弹窗期间已经松手
    final dir = await getTemporaryDirectory();
    final path = p.join(dir.path, 'rec_${DateTime.now().millisecondsSinceEpoch}.wav');
    // 原始音质：48kHz 单声道无损，不做自动增益、回声消除、降噪
    await _rec.start(
        const RecordConfig(
            encoder: AudioEncoder.wav, sampleRate: 48000, numChannels: 1, autoGain: false, echoCancel: false, noiseSuppress: false),
        path: path);
    if (!_pressing) {
      final f = await _rec.stop();
      if (f != null) File(f).delete().ignore();
      return;
    }
    final t0 = _recT0 = DateTime.now();
    setState(() {
      _recording = true;
      _recSecs = 0;
    });
    _recTimer = Timer.periodic(const Duration(milliseconds: 250), (_) {
      setState(() => _recSecs = DateTime.now().difference(t0).inSeconds);
    });
  }

  void _recMove(double y) {
    if (!_recording) return;
    final c = _recY - y > 70;
    if (c != _recCancel) setState(() => _recCancel = c);
  }

  Future<void> _recUp({bool cancel = false}) async {
    if (!_pressing) return;
    _pressing = false;
    if (!_recording) return;
    _recTimer?.cancel();
    final wallMs = DateTime.now().difference(_recT0).inMilliseconds;
    final path = await _rec.stop();
    final cancelled = cancel || _recCancel;
    setState(() => _recording = false);
    if (path == null) return;
    final f = File(path);
    if (cancelled) return f.delete().ignore();
    if ((await _wavInfo(f))?.$3 case final ms? when ms < 600) {
      f.delete().ignore();
      if (mounted) toast(context, '说话时间太短');
      return;
    }
    await _onVoice(f, wallMs);
  }

  Future<void> _askVoiceConsent() async {
    setState(() => _panel = false);
    await _ai('录音之前先说清楚：你的声音会以原始音质保存在这台手机里，只属于你，可以随时删除或导出。现在只是保存，不会拿去做声音克隆。', [
      (
        '同意，开启语音保存',
        () async {
          await store.setConsent('voice_storage', true);
          _consents = await store.consents();
          await _ai('好了，按住「按住 说话」就能录。');
        }
      ),
      ('先不用', () async {}),
    ]);
  }

  // ---------- 界面 ----------

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: kBg,
      appBar: AppBar(
        title: Column(mainAxisSize: MainAxisSize.min, children: [
          const Text('数字印记', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600)),
          if (!engine.cfg.hasLlm) const Text('AI 未配置 · 先只记录', style: TextStyle(fontSize: 11, color: kSub)),
        ]),
        centerTitle: true,
        backgroundColor: kBg,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        shape: const Border(bottom: BorderSide(color: Color(0xFFE0E0E0))),
        toolbarHeight: 48,
      ),
      body: Stack(children: [
        Column(children: [
          Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTap: () {
                _focus.unfocus();
                if (_panel) setState(() => _panel = false);
              },
              // 倒序列表保证新消息贴着输入框；消息少的时候靠顶部排，和微信一样
              child: Align(
                alignment: Alignment.topCenter,
                child: ListView.builder(
                  controller: _scroll,
                  reverse: true,
                  shrinkWrap: true,
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
                  itemCount: _items.length + 1,
                  itemBuilder: (_, i) => i == 0 ? _footer() : _itemView(_items.length - i),
                ),
              ),
            ),
          ),
          _bar(),
        ]),
        if (_recording) _recOverlay(),
      ]),
    );
  }

  Widget _footer() => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (_typing) _msgRow(false, _bubble(const Text('···', style: TextStyle(color: kSub, letterSpacing: 2)), Colors.white)),
        if (_chips.isNotEmpty && !_typing)
          Padding(
            padding: const EdgeInsets.only(left: 49, top: 2, bottom: 4),
            child: Wrap(spacing: 7, runSpacing: 7, children: [
              for (final c in _chips)
                GestureDetector(
                  onTap: () async {
                    setState(() => _chips = []);
                    await _add('me', 'text', text: c.$1);
                    await c.$2();
                  },
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 6),
                    decoration: BoxDecoration(
                        color: Colors.white, borderRadius: BorderRadius.circular(16), border: Border.all(color: const Color(0xFFD8D8D8))),
                    child: Text(c.$1, style: const TextStyle(fontSize: 13.5, color: Color(0xFF333333))),
                  ),
                ),
            ]),
          ),
      ]);

  Widget _itemView(int idx) {
    final it = _items[idx];
    final showTime = idx == 0 || it.t - _items[idx - 1].t > 5 * 60 * 1000;
    final Widget body;
    if (it.who == 'sys') {
      body = Center(
        child: Container(
          margin: const EdgeInsets.symmetric(vertical: 6, horizontal: 30),
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
          decoration: BoxDecoration(color: const Color(0x0F000000), borderRadius: BorderRadius.circular(4)),
          child: Text(it.text ?? '', textAlign: TextAlign.center, style: const TextStyle(fontSize: 12, color: Color(0xFF6B6B6B))),
        ),
      );
    } else if (it.kind == 'question') {
      body = _msgRow(false, _questionCard(it));
    } else if (it.kind == 'voice') {
      body = _msgRow(true, _voiceView(it));
    } else if (it.kind == 'thought') {
      body = _msgRow(
          true,
          Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
            const Text('心里话', style: TextStyle(fontSize: 11, color: kThoughtInk)),
            _bubble(Text(it.text ?? '', style: const TextStyle(fontSize: 16, color: kThoughtInk, height: 1.5)), kThought),
          ]));
    } else if (it.kind == 'twin') {
      body = _twinRow(it);
    } else if (it.kind == 'image') {
      body = _msgRow(true, _imageView(it));
    } else {
      final me = it.who == 'me';
      final bubble = _bubble(Text(it.text ?? '', style: const TextStyle(fontSize: 16, color: kInk, height: 1.5)), me ? kGreen : Colors.white);
      body = _msgRow(
          me,
          it.meta['as'] == null
              ? bubble
              : Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                  Text('${it.meta['as']}', style: const TextStyle(fontSize: 11, color: kSub)),
                  bubble,
                ]));
    }
    return Column(children: [
      if (idx == 0 && _historyDone && _items.length > 30)
        const Padding(padding: EdgeInsets.all(6), child: Text('没有更早的记录了', style: TextStyle(fontSize: 12, color: kSub))),
      if (showTime)
        Padding(
            padding: const EdgeInsets.only(top: 12, bottom: 4),
            child: Text(fmtTime(DateTime.fromMillisecondsSinceEpoch(it.t)), style: const TextStyle(fontSize: 12, color: kSub))),
      body,
    ]);
  }

  /// 分身说的话：头像是「分」，最后一条下面有心里话和「像我 / 不像我」。
  Widget _twinRow(ChatItem it) {
    final liked = it.meta['liked'];
    Widget btn(String t, bool v) => GestureDetector(
          onTap: () => _rateTwin(it, v),
          child: Container(
            margin: const EdgeInsets.only(right: 7),
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 3.5),
            decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(13), border: Border.all(color: const Color(0xFFD8D8D8))),
            child: Text(t, style: const TextStyle(fontSize: 12.5, color: Color(0xFF333333))),
          ),
        );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Container(
          width: 40,
          height: 40,
          alignment: Alignment.center,
          decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(5),
              gradient: const LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: [Color(0xFF9B8AE0), Color(0xFF5C4BB0)])),
          child: const Text('分', style: TextStyle(color: Colors.white, fontSize: 17, fontWeight: FontWeight.w600)),
        ),
        const SizedBox(width: 9),
        Flexible(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            _bubble(Text(it.text ?? '', style: const TextStyle(fontSize: 16, color: kInk, height: 1.5)), Colors.white),
            if (it.meta['inner'] != null)
              Padding(
                  padding: const EdgeInsets.only(top: 4, left: 2),
                  child: Text('心里：${it.meta['inner']}', style: const TextStyle(fontSize: 12.5, color: kThoughtInk, height: 1.4))),
            if ((it.meta['ctx'] ?? '') != '')
              Padding(
                  padding: const EdgeInsets.only(top: 3, left: 2),
                  child: Text('情境：${it.meta['ctx']}', style: const TextStyle(fontSize: 12, color: kSub, height: 1.4))),
            if (it.meta['eval_id'] != null)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: liked == null
                    ? Row(mainAxisSize: MainAxisSize.min, children: [btn('像我', true), btn('不像我', false)])
                    : Tag(liked == true ? '像我' : '不像我', color: liked == true ? kGreenDk : const Color(0xFF888888), bg: liked == true ? const Color(0xFFE7F8EE) : const Color(0xFFE8E8E8)),
              ),
          ]),
        ),
        const SizedBox(width: 50),
      ]),
    );
  }

  Widget _avatar(bool me) => Container(
        width: 40,
        height: 40,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(5),
          gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: me ? const [Color(0xFF8AA1C7), Color(0xFF55709E)] : const [Color(0xFF5B8C7A), Color(0xFF2F5D50)]),
        ),
        child: Text(me ? '我' : '印', style: const TextStyle(color: Colors.white, fontSize: 17, fontWeight: FontWeight.w600)),
      );

  Widget _msgRow(bool me, Widget content) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          textDirection: me ? TextDirection.rtl : TextDirection.ltr,
          children: [
            _avatar(me),
            const SizedBox(width: 9),
            Flexible(child: Directionality(textDirection: TextDirection.ltr, child: content)),
            const SizedBox(width: 50),
          ],
        ),
      );

  Widget _bubble(Widget child, Color color) => Container(
        constraints: const BoxConstraints(minHeight: 40),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8.5),
        decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(6)),
        child: child,
      );

  Widget _questionCard(ChatItem it) => Container(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 13),
        decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8)),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Wrap(spacing: 5, runSpacing: 4, children: [
            Tag(dims[it.meta['dimension']] ?? '问题'),
            if (it.meta['ai'] == true) const Tag.gray('AI 出的题'),
            for (final k in const ['mood', 'state'])
              for (final x in (it.meta[k] is List ? it.meta[k] as List : [if (it.meta[k] != null) it.meta[k]])) Tag.gray('$x'),
            if (it.meta['voice'] == true) const Tag.gray('适合用语音答'),
            if (it.meta['retest'] == true) const Tag.gray('隔了一段时间再问'),
          ]),
          const SizedBox(height: 7),
          if (it.meta['scene'] != null)
            Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Text('${it.meta['scene']}', style: const TextStyle(fontSize: 14.5, height: 1.6, color: Color(0xFF555555)))),
          Text(it.text ?? '', style: const TextStyle(fontSize: 16, height: 1.6, color: kInk)),
        ]),
      );

  Widget _voiceView(ChatItem it) {
    final id = it.audioId!;
    final secs = max(1, ((it.meta['dur'] as int? ?? 0) / 1000).round());
    final thought = it.meta['thought'] == true;
    final auth = it.meta['auth'] as String? ?? 'live';
    if (!_labels.containsKey(id)) {
      _labels[id] = [];
      _loadLabels(id);
    }
    final best = Store.bestLabel(_labels[id]!);
    final label = best?['label'] as Map?;
    final isAi = best?['source'] == 'ai';
    final playing = Playback.instance.playing.value == id;
    Widget act(String t, VoidCallback f) => GestureDetector(
        onTap: f, child: Padding(padding: const EdgeInsets.symmetric(horizontal: 3), child: Text(t, style: const TextStyle(fontSize: 12.5, color: kLink))));
    return Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
      if (thought) const Text('心里话', style: TextStyle(fontSize: 11, color: kThoughtInk)),
      GestureDetector(
        onTap: () async {
          final a = await store.getAudio(id);
          if (a == null) {
            if (mounted) toast(context, '这段录音已删除');
            return;
          }
          try {
            await Playback.instance.toggle(id, store.audioFile(a));
          } catch (e) {
            if (mounted) toast(context, '播放失败：$e');
          }
        },
        child: Container(
          width: min(84.0 + secs * 6, 220),
          height: 40,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(color: thought ? kThought : kGreen, borderRadius: BorderRadius.circular(6)),
          child: Row(mainAxisAlignment: MainAxisAlignment.end, children: [
            Text('$secs"', style: const TextStyle(fontSize: 16, color: kInk)),
            const SizedBox(width: 6),
            Icon(playing ? Icons.graphic_eq : Icons.wifi, size: 19, color: kInk),
          ]),
        ),
      ),
      if (it.meta['transcript'] != null)
        Container(
          margin: const EdgeInsets.only(top: 4),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
          decoration: BoxDecoration(color: const Color(0xBFFFFFFF), borderRadius: BorderRadius.circular(4)),
          child: Text('${it.meta['transcript']}', style: const TextStyle(fontSize: 13, color: Color(0xFF555555))),
        ),
      Padding(
        padding: const EdgeInsets.only(top: 5),
        child: Wrap(alignment: WrapAlignment.end, crossAxisAlignment: WrapCrossAlignment.center, spacing: 4, runSpacing: 4, children: [
          if (label == null) act('标一下语气', () => _editLabel(id, auth)),
          if (label != null && isAi) const Text('AI 猜', style: TextStyle(fontSize: 11, color: kSub)),
          for (final s in labelParts(label)) Tag(s, color: const Color(0xFF555555), bg: const Color(0x0F000000), dashed: isAi),
          if (label != null && isAi) act('对', () => _confirmAiLabel(id, label, auth)),
          if (label != null) act('改', () => _editLabel(id, auth)),
        ]),
      ),
    ]);
  }

  // ---- 底栏 ----

  String? get _hint {
    final f = _flow;
    if (f == null) return _thought ? '心里话模式：接下来说的是没说出口的想法' : null;
    switch (f['type']) {
      case 'daily':
        return f['stage'] == 'thought' ? '正在说：心里真实的想法' : '正在回答今日一问';
      case 'shot':
        return f['person'] == null ? '截图：说说当时心里怎么想的' : '截图 · 对方：${Engine.personBrief(f['person'] as Map?)}';
      case 'twin':
        if (f['stage'] == 'role') return '分身对话：先选你的身份';
        if (f['stage'] == 'scene') return '分身对话：定一下「你」此刻的情境';
        if (f['fix'] != null) return '分身对话：在这个情境下，打出你会怎么回';
        return '分身 · 你是他的${f['role']} · ${Engine.ctxShort(f['ctx'] as Map?, sceneMax: 14)}';
      case 'behavior':
        return f['stage'] == 'state' ? '记行为：先选一个状态' : '记行为：${f['state']}时身体会做什么';
      case 'dubbing':
        return f['stage'] == 'text' ? '配音：先发要念的文字' : '配音：按住说话，用当时的口气念一遍';
      default:
        return f['stage'] == 'text' ? '多种语气：先发一句你常说的话' : '多种语气：已录 ${(f['clips'] as List).length} 段';
    }
  }

  Widget _bar() {
    final hint = _hint;
    final hasText = _input.text.trim().isNotEmpty;
    Widget link(String t, VoidCallback f) => GestureDetector(
        onTap: f, child: Padding(padding: const EdgeInsets.only(left: 14), child: Text(t, style: const TextStyle(fontSize: 12.5, color: kLink))));
    return Container(
      decoration: const BoxDecoration(color: kBar, border: Border(top: BorderSide(color: kLine))),
      child: SafeArea(
        top: false,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          if (_flow == null)
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _editNow,
              child: Container(
                width: double.infinity,
                padding: const EdgeInsets.fromLTRB(12, 6, 12, 5),
                child: Text(_now == null ? '此刻什么心情、什么状态？点这里标一下' : '此刻 · ${Engine.ctxShort(_now)}',
                    maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12.5, color: _now == null ? kSub : kLink)),
              ),
            ),
          if (hint != null)
            Container(
              color: Colors.white,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              child: Row(children: [
                Expanded(child: Text(hint, style: const TextStyle(fontSize: 12.5, color: kThoughtInk))),
                if (_flow?['type'] == 'variant' && _flow?['stage'] == 'clips') link('完成', _finishVariant),
                if (_flow?['type'] == 'shot') link('选对方', _shotPerson),
                if (_flow?['type'] == 'twin' && _flow?['stage'] == 'chat' && _flow?['fix'] == null)
                  link('换情境', () async {
                    _flow!['stage'] = 'scene';
                    await _setFlow(_flow);
                    await _twinAskScene();
                  }),
                link(_flow == null ? '退出' : (_flow!['type'] == 'twin' ? '结束' : '不答了'), () async {
                  if (_flow != null) {
                    if (_flow!['type'] == 'twin') {
                      setState(() => _chips = []);
                      await _endTwin();
                    } else if (_flow!['type'] == 'daily') {
                      await _skipDaily(false);
                    } else {
                      await _setFlow(null);
                      await _ai(_pick(['好，不弄这个了。', '行，那先放一放。']));
                    }
                  }
                  setState(() {
                    _thought = false;
                    _voiceMode = false;
                  });
                }),
              ]),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 7, 8, 7),
            child: Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
              _iconBtn(_voiceMode ? Icons.keyboard_alt_outlined : Icons.mic_none, () {
                setState(() {
                  _voiceMode = !_voiceMode;
                  _panel = false;
                });
                if (_voiceMode) {
                  _focus.unfocus();
                } else {
                  _focus.requestFocus();
                }
              }),
              const SizedBox(width: 6),
              Expanded(child: _voiceMode ? _holdBtn() : _textField()),
              const SizedBox(width: 6),
              if (hasText && !_voiceMode)
                Padding(
                  padding: const EdgeInsets.only(bottom: 3),
                  child: GestureDetector(
                    onTap: () {
                      final t = _input.text.trim();
                      _input.clear();
                      setState(() {});
                      _onText(t);
                    },
                    child: Container(
                      height: 34,
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                      alignment: Alignment.center,
                      decoration: BoxDecoration(color: kGreenDk, borderRadius: BorderRadius.circular(5)),
                      child: const Text('发送', style: TextStyle(color: Colors.white, fontSize: 14)),
                    ),
                  ),
                )
              else
                _iconBtn(Icons.add_circle_outline, () {
                  _focus.unfocus();
                  setState(() => _panel = !_panel);
                }),
            ]),
          ),
          if (_panel) _panelView(),
        ]),
      ),
    );
  }

  Widget _iconBtn(IconData icon, VoidCallback f) =>
      GestureDetector(onTap: f, child: Padding(padding: const EdgeInsets.fromLTRB(3, 0, 3, 5), child: Icon(icon, size: 30, color: kInk)));

  Widget _textField() => TextField(
        controller: _input,
        focusNode: _focus,
        minLines: 1,
        maxLines: 5,
        onChanged: (_) => setState(() {}),
        style: const TextStyle(fontSize: 16, height: 1.4),
        cursorColor: kGreenDk,
        decoration: InputDecoration(
          isDense: true,
          filled: true,
          fillColor: _thoughtNow ? kThought : Colors.white,
          hintText: _thoughtNow ? '心里其实怎么想…' : null,
          hintStyle: const TextStyle(color: kSub),
          contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(5), borderSide: BorderSide.none),
        ),
      );

  Widget _holdBtn() => Listener(
        onPointerDown: (e) => _recDown(e.position.dy),
        onPointerMove: (e) => _recMove(e.position.dy),
        onPointerUp: (_) => _recUp(),
        onPointerCancel: (_) => _recUp(cancel: true),
        child: Container(
          height: 40,
          alignment: Alignment.center,
          decoration: BoxDecoration(color: _recording ? const Color(0xFFC8C8C8) : Colors.white, borderRadius: BorderRadius.circular(5)),
          child: Text(_recording ? '松开 结束' : '按住 说话', style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: kInk)),
        ),
      );

  Widget _panelView() {
    final items = <(String, IconData, Color, VoidCallback)>[
      ('传截图', Icons.image_outlined, const Color(0xFF2E9E8F), _startShot),
      ('今日一问', Icons.help_outline, kGreenDk, () => _askDaily()),
      (
        _thought ? '退出心里话' : '说心里话',
        Icons.favorite_border,
        const Color(0xFF7A62D6),
        () async {
          if (_flow != null) return toast(context, '先把当前这件事做完');
          setState(() {
            _panel = false;
            _thought = !_thought;
          });
          if (_thought) await _ai('说吧，这里说的我都当作你没说出口的话。说完点上面的「退出」。');
        }
      ),
      ('记行为', Icons.accessibility_new, const Color(0xFFD64F8C), _startBehavior),
      ('和分身聊', Icons.people_outline, const Color(0xFF5C4BB0), _startTwin),
      ('配音', Icons.mic_none, const Color(0xFFE6873A), _startDubbing),
      ('多种语气', Icons.graphic_eq, const Color(0xFF3A8EE6), _startVariant),
      (
        '新话题',
        Icons.refresh,
        const Color(0xFF666666),
        () async {
          await _setFlow(null);
          await store.kvSet('sid', null);
          setState(() {
            _panel = false;
            _thought = false;
            _voiceMode = false;
          });
          await _sys('新话题');
          await _ai(_pick(['好，换个话题。今天还有什么事？', '嗯，说点别的吧。']));
        }
      ),
    ];
    return Container(
      decoration: const BoxDecoration(border: Border(top: BorderSide(color: kLine))),
      padding: const EdgeInsets.fromLTRB(12, 18, 12, 14),
      child: GridView.count(
        crossAxisCount: 4,
        shrinkWrap: true,
        physics: const NeverScrollableScrollPhysics(),
        mainAxisSpacing: 12,
        childAspectRatio: 0.95,
        children: [
          for (final it in items)
            GestureDetector(
              onTap: () {
                setState(() => _chips = []);
                it.$4();
              },
              child: Column(children: [
                Container(
                  width: 58,
                  height: 58,
                  decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(14)),
                  child: Icon(it.$2, size: 28, color: it.$3),
                ),
                const SizedBox(height: 7),
                Text(it.$1, style: const TextStyle(fontSize: 12, color: Color(0xFF555555))),
              ]),
            ),
        ],
      ),
    );
  }

  Widget _recOverlay() => IgnorePointer(
        child: Center(
          child: Container(
            width: 160,
            padding: const EdgeInsets.fromLTRB(10, 20, 10, 14),
            decoration: BoxDecoration(color: _recCancel ? const Color(0xE0FA5151) : const Color(0xD1282828), borderRadius: BorderRadius.circular(12)),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Icon(_recCancel ? Icons.undo : Icons.graphic_eq, color: _recCancel ? Colors.white : kGreen, size: 40),
              const SizedBox(height: 6),
              Text('$_recSecs"', style: const TextStyle(color: Colors.white, fontSize: 22)),
              const SizedBox(height: 2),
              Text(_recCancel ? '松开手指，取消发送' : '松开 发送，上滑 取消', style: const TextStyle(color: Colors.white, fontSize: 12)),
            ]),
          ),
        ),
      );
}
