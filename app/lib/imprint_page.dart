// 「印记」页：查看采集到的全部元信息（标签、口头禅、事件、人物、语音语气），以及导出。
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:share_plus/share_plus.dart';

import 'db.dart';
import 'engine.dart';
import 'ui.dart';

class ImprintPage extends StatefulWidget {
  const ImprintPage({super.key, required this.engine, required this.onChanged});
  final Engine engine;
  final VoidCallback onChanged; // 这里删了记录或改了标注，通知对话页刷新
  @override
  State<ImprintPage> createState() => ImprintPageState();
}

class ImprintPageState extends State<ImprintPage> {
  Engine get engine => widget.engine;
  Store get store => engine.store;

  Json? _stats;
  Map<String, Map<String, int>> _counts = {};
  List<Json> _people = [], _episodes = [], _entries = [], _behaviors = [], _behaviorEntries = [], _facts = [];
  Map<String, Map> _tags = {};
  String? _mode;
  bool _exporting = false, _more = true;
  List<int> _score = [0, 0];

  @override
  void initState() {
    super.initState();
    Playback.instance.playing.addListener(_refresh);
    reload();
  }

  @override
  void dispose() {
    Playback.instance.playing.removeListener(_refresh);
    super.dispose();
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  Future<void> reload() async {
    final stats = await store.stats();
    final counts = await engine.tagCounts();
    final people = await store.people();
    final episodes = await store.episodes();
    final tags = {for (final t in await store.allTags()) if (t['data'] is Map) t['entry_id'] as String: t['data'] as Map};
    final entries = await store.entries(mode: _mode, limit: 50);
    final behaviors = await store.behaviors();
    final score = await store.evalScore();
    final facts = await store.facts();
    final behaviorEntries = await store.entries(mode: 'behavior', limit: 300);
    if (!mounted) return;
    setState(() {
      _stats = stats;
      _counts = counts;
      _people = people;
      _episodes = episodes;
      _tags = tags;
      _entries = entries;
      _behaviors = behaviors;
      _score = score;
      _facts = facts;
      _behaviorEntries = behaviorEntries;
      _more = entries.length == 50;
    });
  }

  Future<void> _loadMoreEntries() async {
    final more = await store.entries(mode: _mode, beforeId: _entries.last['id'] as String, limit: 50);
    setState(() {
      _entries.addAll(more);
      _more = more.length == 50;
    });
  }

  Future<void> _export() async {
    setState(() => _exporting = true);
    try {
      final f = await engine.export();
      if (!mounted) return;
      final box = context.findRenderObject() as RenderBox?;
      await SharePlus.instance.share(ShareParams(
        files: [XFile(f.path, mimeType: 'application/zip')],
        sharePositionOrigin: box == null ? null : box.localToGlobal(Offset.zero) & box.size,
      ));
    } catch (e) {
      if (mounted) toast(context, '导出失败：$e');
    }
    if (mounted) setState(() => _exporting = false);
  }

  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: 6,
      child: Scaffold(
        backgroundColor: kBg,
        appBar: AppBar(
          title: const Text('印记', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600)),
          centerTitle: true,
          backgroundColor: kBg,
          surfaceTintColor: Colors.transparent,
          toolbarHeight: 48,
          actions: [
            _exporting
                ? const Padding(padding: EdgeInsets.all(14), child: SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)))
                : TextButton(onPressed: _export, child: const Text('导出', style: TextStyle(color: kLink, fontSize: 15))),
          ],
          bottom: const TabBar(
            labelColor: kGreenDk,
            unselectedLabelColor: Color(0xFF666666),
            indicatorColor: kGreenDk,
            indicatorSize: TabBarIndicatorSize.label,
            isScrollable: true,
            tabAlignment: TabAlignment.center,
            dividerColor: Color(0xFFE0E0E0),
            tabs: [
              Tab(text: '概览', height: 38),
              Tab(text: '记录', height: 38),
              Tab(text: '档案', height: 38),
              Tab(text: '行为', height: 38),
              Tab(text: '事件', height: 38),
              Tab(text: '语音', height: 38),
            ],
          ),
        ),
        body: _stats == null
            ? const Center(child: CircularProgressIndicator())
            : TabBarView(children: [_overview(), _records(), _factsView(), _behaviorView(), _episodesView(), _voice()]),
      ),
    );
  }

  // ---------- 零件 ----------

  Widget _card(String? title, List<Widget> kids) => Container(
        margin: const EdgeInsets.fromLTRB(12, 10, 12, 0),
        padding: const EdgeInsets.all(14),
        width: double.infinity,
        decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(10)),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (title != null) Padding(padding: const EdgeInsets.only(bottom: 9), child: Text(title, style: const TextStyle(fontSize: 13, color: kSub))),
          ...kids,
        ]),
      );

  Widget _empty(String t) => Text(t, style: const TextStyle(fontSize: 13.5, color: kSub));

  Widget _countTags(Map<String, int>? m, String empty) {
    if (m == null || m.isEmpty) return _empty(empty);
    final es = m.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
    return Wrap(spacing: 6, runSpacing: 6, children: [for (final e in es.take(40)) Tag(e.value > 1 ? '${e.key} ×${e.value}' : e.key)]);
  }

  Widget _kv(String k, dynamic v) => v == null || '$v'.isEmpty
      ? const SizedBox.shrink()
      : Padding(
          padding: const EdgeInsets.only(bottom: 5),
          child: RichText(
              text: TextSpan(style: const TextStyle(fontSize: 14.5, color: kInk, height: 1.5), children: [
            TextSpan(text: '$k  ', style: const TextStyle(color: kSub, fontSize: 13)),
            TextSpan(text: '$v'),
          ])));

  // ---------- 概览 ----------

  Widget _overview() {
    final s = _stats!;
    final byDim = s['by_dimension'] as Map;
    final audio = s['audio'] as Map;
    final answered = byDim.values.fold<int>(0, (a, b) => a + (b as int));
    final gaps = [
      for (final t in _tags.values)
        if (t['gap'] is String && (t['gap'] as String).isNotEmpty) t['gap'] as String
    ];
    Widget num(String n, String label) => Expanded(
        child: Column(children: [
          Text(n, style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w600)),
          Text(label, style: const TextStyle(fontSize: 11.5, color: kSub)),
        ]));
    return RefreshIndicator(
      onRefresh: reload,
      child: ListView(padding: const EdgeInsets.only(bottom: 20), children: [
        _card(null, [
          Row(children: [
            num('${s['entries']}', '条记录'),
            num('$answered/${engine.questions.length}', '已答题'),
            num(((audio['ms'] as int) / 60000).toStringAsFixed(1), '分钟语音'),
            num('${s['episodes']}', '件事'),
          ]),
        ]),
        if ((s['open_jobs'] as int) > 0)
          _card(null, [_empty('有 ${s['open_jobs']} 条记录还没经过 AI 分析，所以下面的标签可能不全。配置好 AI 后，到「我的」里点「补跑分析」。')]),
        _card('各方面答了多少', [
          Wrap(spacing: 6, runSpacing: 6, children: [
            for (final d in dims.entries)
              (byDim[d.key] ?? 0) > 0 ? Tag('${d.value} ${byDim[d.key]}') : Tag.gray('${d.value} 0')
          ]),
        ]),
        _card('口头禅和习惯用语', [_countTags(_counts['phrases'], '还没有。AI 会从你的原话里找。')]),
        _card('常出现的情绪', [_countTags(_counts['emotions'], '还没有。')]),
        _card('常聊的主题', [_countTags(_counts['topics'], '还没有。')]),
        _card('嘴上和心里的反差', [
          if (gaps.isEmpty) _empty('还没有。回答情境题时说出心里话，AI 会记下两者的差别。'),
          for (final g in gaps.reversed.take(12))
            Padding(padding: const EdgeInsets.only(bottom: 6), child: Text('· $g', style: const TextStyle(fontSize: 14.5, height: 1.5))),
        ]),
        _card('分身像不像你', [
          _score[0] == 0
              ? _empty('还没测过。在对话里点「+」→「和分身聊」，让 AI 扮演你回话，你来评像不像。')
              : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('${(_score[1] * 100 / _score[0]).round()}%', style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w600, color: Color(0xFF5C4BB0))),
                  _empty('你评过 ${_score[0]} 句，其中 ${_score[1]} 句像你。数据越多应该越高；一直不涨，说明采的方式要调。'),
                ]),
        ]),
        _card('档案', [
          _facts.isEmpty ? _empty('还没有。') : _empty('整理出 ${_facts.length} 条关于你的事实，详见「档案」分页。'),
        ]),
        _card('行为和肢体', [
          _behaviors.isEmpty && _behaviorEntries.isEmpty
              ? _empty('还没有。在对话里点「+」→「记行为」。')
              : _empty('记了 ${_behaviorEntries.length} 次描述，拆出 ${_behaviors.length} 个动作。详见「行为」分页。'),
        ]),
        _card('常提到的人', [
          if (_people.isEmpty) _empty('还没有。'),
          Wrap(spacing: 6, runSpacing: 6, children: [
            for (final x in _people) Tag.gray('${x['name']}${x['relation'] != null ? '（${x['relation']}）' : ''} ×${x['mentions']}')
          ]),
        ]),
        _card('存储', [
          _empty('数据库 ${fmtBytes(s['db_bytes'] as int)}，音频原件 ${fmtBytes(audio['bytes'] as int)}（${audio['clips']} 段）。全部只在这台手机里。'),
        ]),
      ]),
    );
  }

  // ---------- 记录 ----------

  Widget _records() {
    Widget filter(String label, String? mode) => Padding(
          padding: const EdgeInsets.only(right: 7),
          child: GestureDetector(
            onTap: () {
              _mode = mode;
              reload();
            },
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
              decoration: BoxDecoration(color: _mode == mode ? kGreenDk : Colors.white, borderRadius: BorderRadius.circular(15)),
              child: Text(label, style: TextStyle(fontSize: 13, color: _mode == mode ? Colors.white : kInk)),
            ),
          ),
        );
    return ListView(padding: const EdgeInsets.only(bottom: 20), children: [
      SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
        child: Row(children: [filter('全部', null), for (final m in modeNames.entries) filter(m.value, m.key)]),
      ),
      if (_entries.isEmpty) Padding(padding: const EdgeInsets.all(30), child: Center(child: _empty('还没有记录'))),
      for (final e in _entries) _entryCard(e),
      if (_more && _entries.isNotEmpty) TextButton(onPressed: _loadMoreEntries, child: const Text('更早的记录', style: TextStyle(color: kLink))),
    ]);
  }

  Widget _audioRow(Json a) {
    final id = a['id'] as String;
    final best = Store.bestLabel((a['labels'] as List).cast<Json>());
    final playing = Playback.instance.playing.value == id;
    return Padding(
      padding: const EdgeInsets.only(top: 7),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        GestureDetector(
          onTap: () async {
            try {
              await Playback.instance.toggle(id, store.audioFile(a));
            } catch (e) {
              if (mounted) toast(context, '播放失败：$e');
            }
          },
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            decoration: BoxDecoration(color: kGreen, borderRadius: BorderRadius.circular(5)),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(playing ? Icons.graphic_eq : Icons.play_arrow, size: 17),
              Text(' ${(((a['duration_ms'] as int?) ?? 0) / 1000).toStringAsFixed(1)}"', style: const TextStyle(fontSize: 13.5)),
            ]),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Wrap(spacing: 4, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
            if (best == null) const Text('未标语气', style: TextStyle(fontSize: 12, color: kSub)),
            if (best?['source'] == 'ai') const Text('AI 猜', style: TextStyle(fontSize: 11, color: kSub)),
            for (final s in labelParts(best?['label'] as Map?)) Tag(s, color: const Color(0xFF555555), bg: const Color(0xFFF0F0F0), dashed: best?['source'] == 'ai'),
            GestureDetector(
              onTap: () async {
                final l = await showLabelSheet(context, init: best?['label'] as Map?);
                if (l == null) return;
                await store.addLabel(id, 'user', true, l);
                await reload();
                widget.onChanged();
              },
              child: const Padding(padding: EdgeInsets.symmetric(horizontal: 3), child: Text('改', style: TextStyle(fontSize: 12.5, color: kLink))),
            ),
          ]),
        ),
      ]),
    );
  }

  Widget _entryCard(Json e) {
    final tags = _tags[e['id']];
    final t = DateTime.parse(e['created_at'] as String).toLocal();
    List<String> list(String k) => (tags?[k] as List? ?? const []).map((x) => '$x').toList();
    return GestureDetector(
      onTap: () => _detail(e),
      child: _card(null, [
        Row(children: [
          Tag.gray(modeNames[e['mode']] ?? '${e['mode']}'),
          const SizedBox(width: 6),
          Expanded(child: Text(fmtTime(t), style: const TextStyle(fontSize: 12, color: kSub))),
          if (e['skipped'] == 1) const Text('跳过', style: TextStyle(fontSize: 12, color: kSub)),
          const Icon(Icons.chevron_right, size: 18, color: Color(0xFFBBBBBB)),
        ]),
        if (e['meta'] is Map && (e['meta'] as Map)['state'] is List)
          Padding(
              padding: const EdgeInsets.only(top: 7),
              child: Wrap(spacing: 5, children: [
                for (final s in (e['meta'] as Map)['state'] as List) Tag('状态：$s', color: const Color(0xFFB03A73), bg: const Color(0xFFFBE9F2))
              ])),
        if (e['prompt_text'] != null)
          Padding(padding: const EdgeInsets.only(top: 7), child: Text('问：${e['prompt_text']}', style: const TextStyle(fontSize: 13, color: kSub, height: 1.45))),
        if (e['meta'] is Map && (e['meta'] as Map)['image_ids'] is List)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Wrap(spacing: 6, runSpacing: 6, children: [
              for (final id in ((e['meta'] as Map)['image_ids'] as List).cast<String>())
                FutureBuilder<Json?>(
                  future: store.getImage(id),
                  builder: (_, snap) => snap.data == null
                      ? const SizedBox(width: 64, height: 110)
                      : ClipRRect(
                          borderRadius: BorderRadius.circular(4),
                          child: Image.file(File(store.imageFile(snap.data!).path), width: 64, height: 110, fit: BoxFit.cover, cacheWidth: 200)),
                ),
            ]),
          ),
        if (tags?['counterpart'] is Map && (tags!['counterpart'] as Map)['name'] != null)
          Padding(
              padding: const EdgeInsets.only(top: 7),
              child: Text('和 ${(tags['counterpart'] as Map)['name']}${(tags['counterpart'] as Map)['relation'] != null ? '（${(tags['counterpart'] as Map)['relation']}）' : ''} 的对话：${tags['summary'] ?? ''}',
                  style: const TextStyle(fontSize: 13, color: kSub, height: 1.45))),
        for (final l in (tags?['my_lines'] as List? ?? const []).take(6))
          Padding(padding: const EdgeInsets.only(top: 4), child: Text('我说：$l', style: const TextStyle(fontSize: 15, height: 1.45))),
        if (e['said_text'] != null)
          Padding(padding: const EdgeInsets.only(top: 6), child: Text('${e['said_text']}', style: const TextStyle(fontSize: 15.5, height: 1.5))),
        if (e['thought_text'] != null)
          Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text('心里：${e['thought_text']}', style: const TextStyle(fontSize: 15, height: 1.5, color: kThoughtInk))),
        for (final a in (e['audios'] as List).cast<Json>()) ...[
          _audioRow(a),
          if (a['transcript'] != null && a['transcript'] != e['said_text'])
            Padding(padding: const EdgeInsets.only(top: 4), child: Text('转写：${a['transcript']}', style: const TextStyle(fontSize: 13, color: kSub))),
        ],
        if (tags != null)
          Padding(
            padding: const EdgeInsets.only(top: 9),
            child: Wrap(spacing: 5, runSpacing: 5, children: [
              for (final s in list('dimensions')) Tag(s),
              for (final s in list('emotions')) Tag(s, color: const Color(0xFFB4532A), bg: const Color(0xFFFCEFE7)),
              for (final s in list('topics')) Tag.gray(s),
              for (final s in list('phrases')) Tag('“$s”', color: kThoughtInk, bg: kThought),
            ]),
          ),
      ]),
    );
  }

  /// 一条记录的全部元信息，原样展示。
  Future<void> _detail(Json e) async {
    final tags = await store.tagsFor(e['id'] as String);
    final episode = e['session_id'] == null ? null : await store.getEpisode(e['session_id'] as String);
    if (!mounted) return;
    const enc = JsonEncoder.withIndent('  ');
    Widget block(String title, Object? data) => data == null
        ? const SizedBox.shrink()
        : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Padding(padding: const EdgeInsets.only(top: 14, bottom: 6), child: Text(title, style: const TextStyle(fontSize: 13, color: kSub))),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8)),
              child: SelectableText(enc.convert(data), style: const TextStyle(fontSize: 12, fontFamily: 'Menlo', height: 1.45)),
            ),
          ]);
    await showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: kBar,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(14))),
      builder: (ctx) => ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.of(ctx).size.height * 0.85),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 30),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Center(child: Text('全部元信息', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600))),
            block('原始记录', <String, dynamic>{...e}..remove('audios')),
            for (final a in (e['audios'] as List).cast<Json>()) block('音频和语气标注', a),
            block('AI 分类标签${tags == null ? '' : '（${tags['model']}）'}', tags?['data']),
            block('所属事件${episode == null ? '' : '（${episode['model']}）'}', episode?['data']),
            const SizedBox(height: 18),
            SizedBox(
              width: double.infinity,
              child: TextButton(
                style: TextButton.styleFrom(backgroundColor: Colors.white, foregroundColor: kWarn, padding: const EdgeInsets.symmetric(vertical: 12)),
                onPressed: () async {
                  final ok = await showDialog<bool>(
                      context: ctx,
                      builder: (d) => AlertDialog(
                            title: const Text('彻底删除这条记录？'),
                            content: const Text('连同它的录音和标注一起删除，删了找不回来。'),
                            actions: [
                              TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('取消')),
                              TextButton(onPressed: () => Navigator.pop(d, true), child: const Text('删除', style: TextStyle(color: kWarn))),
                            ],
                          ));
                  if (ok != true) return;
                  await store.deleteEntry(e['id'] as String);
                  if (ctx.mounted) Navigator.pop(ctx);
                  await reload();
                  widget.onChanged();
                },
                child: const Text('删除这条记录'),
              ),
            ),
          ]),
        ),
      ),
    );
  }

  // ---------- 档案 ----------

  /// 关于这个人的一条条事实，按类别分组。
  Widget _factsView() {
    if (_facts.isEmpty) {
      return Center(
          child: Padding(
              padding: const EdgeInsets.all(30),
              child: _empty('还没有。AI 会从你的聊天截图、吐槽和回答里，整理出关于你的事实：基本信息、喜好和厌恶、习惯作息、观点立场、和谁是什么关系、会什么、想要什么。\n\n需要先在「我的」里配置 AI。')));
    }
    const order = ['基本信息', '关系', '喜好', '厌恶', '习惯作息', '观点立场', '技能知识', '目标计划', '健康', '消费'];
    final groups = <String, List<Json>>{};
    for (final f in _facts) {
      groups.putIfAbsent((f['category'] as String?) ?? '其他', () => []).add(f);
    }
    final keys = [...order.where(groups.containsKey), ...groups.keys.where((k) => !order.contains(k))];
    return ListView(padding: const EdgeInsets.only(bottom: 20), children: [
      for (final k in keys)
        _card('$k（${groups[k]!.length}）', [
          for (final f in groups[k]!)
            Padding(padding: const EdgeInsets.only(bottom: 6), child: Text('· ${f['content']}', style: const TextStyle(fontSize: 14.5, height: 1.5))),
        ]),
      _card(null, [_empty('这些是 AI 整理的，可能有错。来源记录删掉后，对应的条目也会一起删掉。')]),
    ]);
  }

  // ---------- 行为 ----------

  /// 行为印记：按状态分组。每组里先是 AI 从原话里拆出的动作，再是本人的原话。
  Widget _behaviorView() {
    if (_behaviors.isEmpty && _behaviorEntries.isEmpty) {
      return Center(
          child: Padding(
              padding: const EdgeInsets.all(30),
              child: _empty('还没有。这里记的是现实里的你：紧张时手在做什么、思考时的小动作、生气时的表情、平时怎么坐怎么走。\n\n在对话里点「+」→「记行为」开始；吐槽时提到的动作也会被记进来。')));
    }
    final states = <String>[];
    void see(String? s) {
      final k = s ?? '未说明状态';
      if (!states.contains(k)) states.add(k);
    }

    final raw = <String, List<Json>>{};
    for (final e in _behaviorEntries) {
      final ss = e['meta'] is Map ? ((e['meta'] as Map)['state'] as List? ?? const []) : const [];
      for (final s in ss.isEmpty ? [null] : ss) {
        see(s?.toString());
        raw.putIfAbsent(s?.toString() ?? '未说明状态', () => []).add(e);
      }
    }
    final acts = <String, Map<String, int>>{};
    final cats = <String, Map<String, int>>{};
    for (final b in _behaviors) {
      final st = b['state'] as String?;
      see(st);
      final a = b['action'] as String;
      final m = acts.putIfAbsent(st ?? '未说明状态', () => {});
      m[a] = (m[a] ?? 0) + 1;
      final c = cats.putIfAbsent((b['category'] as String?) ?? '其他', () => {});
      c[a] = (c[a] ?? 0) + 1;
    }
    return ListView(padding: const EdgeInsets.only(bottom: 20), children: [
      for (final st in states)
        _card(st, [
          if (acts[st] != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Wrap(spacing: 6, runSpacing: 6, children: [
                for (final a in acts[st]!.entries) Tag(a.value > 1 ? '${a.key} ×${a.value}' : a.key, color: const Color(0xFFB03A73), bg: const Color(0xFFFBE9F2))
              ]),
            ),
          for (final e in raw[st] ?? const <Json>[])
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text('“${e['said_text'] ?? ((e['audios'] as List).isNotEmpty ? '（语音，见记录）' : '')}”',
                  style: const TextStyle(fontSize: 14.5, height: 1.5, color: kInk)),
            ),
        ]),
      if (cats.isNotEmpty)
        _card('按类别看', [
          for (final c in cats.entries)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                SizedBox(width: 66, child: Text(c.key, style: const TextStyle(fontSize: 13, color: kSub))),
                Expanded(child: Wrap(spacing: 5, runSpacing: 5, children: [for (final a in c.value.keys) Tag.gray(a)])),
              ]),
            ),
        ]),
      if (_behaviors.isEmpty) _card(null, [_empty('上面是你的原话。配置 AI 后，会自动把里面的动作一条条拆出来，按表情、手势、姿态、小动作等归类。')]),
    ]);
  }

  // ---------- 事件 ----------

  Widget _episodesView() {
    if (_episodes.isEmpty) {
      return Center(child: Padding(padding: const EdgeInsets.all(30), child: _empty('还没有。你在对话里吐槽的每件事，AI 会整理成：发生了什么、你说了什么、当时的心情、心里怎么想。')));
    }
    const missingNames = {'what_happened': '发生了什么', 'what_i_said': '说了什么', 'feeling': '心情', 'inner_thought': '心里想法'};
    return ListView(padding: const EdgeInsets.only(bottom: 20), children: [
      for (final ep in _episodes)
        if (ep['data'] is Map)
          () {
            final d = ep['data'] as Map;
            final people = (d['people'] as List? ?? const []).whereType<Map>().toList();
            final missing = (d['missing'] as List? ?? const []).map((m) => missingNames[m] ?? '$m').toList();
            return _card(fmtTime(DateTime.parse(ep['updated_at'] as String).toLocal()), [
              _kv('发生了什么', d['what_happened']),
              _kv('我说了什么', d['what_i_said']),
              _kv('当时心情', d['feeling']),
              _kv('心里想的', d['inner_thought']),
              _kv('场合', d['setting']),
              if (people.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 3),
                  child: Wrap(spacing: 5, runSpacing: 5, children: [
                    for (final x in people) Tag.gray('${x['name']}${x['relation'] != null ? '（${x['relation']}）' : ''}')
                  ]),
                ),
              if (missing.isNotEmpty)
                Padding(padding: const EdgeInsets.only(top: 7), child: Text('还没说到：${missing.join('、')}', style: const TextStyle(fontSize: 12, color: kSub))),
            ]);
          }(),
    ]);
  }

  // ---------- 语音 ----------

  Widget _voice() {
    final audio = _stats!['audio'] as Map;
    final cover = (_stats!['coverage'] as Map).cast<String, Map<String, List<int>>>();
    final whos = <String>{for (final m in cover.values) ...m.keys}.toList();
    Widget cell(String t, {bool head = false, bool has = false}) => Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          color: head ? const Color(0xFFFAFAFA) : (has ? const Color(0xFFE7F8EE) : null),
          alignment: Alignment.center,
          child: Text(t, style: TextStyle(fontSize: 12.5, color: head ? const Color(0xFF666666) : kInk)),
        );
    return ListView(padding: const EdgeInsets.only(bottom: 20), children: [
      _card(null, [
        _empty('共 ${audio['clips']} 段、${((audio['ms'] as int) / 60000).toStringAsFixed(1)} 分钟录音，其中 ${audio['labeled']} 段标了语气。'
            '录音是 48kHz 无损原声，没有做降噪处理。'),
      ]),
      _card('不同心情、对不同人说话的录音有多少', [
        if (cover.isEmpty)
          _empty('还没有标过语气的录音。')
        else
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Table(
              defaultColumnWidth: const IntrinsicColumnWidth(),
              border: TableBorder.all(color: const Color(0xFFEEEEEE)),
              children: [
                TableRow(children: [cell('', head: true), for (final w in whos) cell(w, head: true)]),
                for (final m in cover.entries)
                  TableRow(children: [
                    cell(m.key, head: true),
                    for (final w in whos)
                      m.value[w] == null ? cell('') : cell('${m.value[w]![0]} 段 ${(m.value[w]![1] / 1000).round()} 秒', has: true),
                  ]),
              ],
            ),
          ),
      ]),
      _card(null, [_empty('空着的格子就是还没采到的声音。在对话里点「+」，用「配音」或「多种语气」可以补。')]),
    ]);
  }
}
