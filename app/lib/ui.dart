// 共用的界面零件：颜色、小标签、语气标注弹层、音频播放。
import 'dart:io';

import 'package:audioplayers/audioplayers.dart';
import 'package:material_ui/material_ui.dart';

const kBg = Color(0xFFEDEDED);
const kBar = Color(0xFFF7F7F7);
const kLine = Color(0xFFDCDCDC);
const kInk = Color(0xFF191919);
const kSub = Color(0xFF8A8A8A);
const kGreen = Color(0xFF95EC69);
const kGreenDk = Color(0xFF07C160);
const kThought = Color(0xFFE9E3FF);
const kThoughtInk = Color(0xFF4B3F8F);
const kLink = Color(0xFF576B95);
const kWarn = Color(0xFFFA5151);

void toast(BuildContext context, String msg) {
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(msg), behavior: SnackBarBehavior.floating, duration: const Duration(seconds: 3)));
}

String fmtBytes(int n) => n > 1048576 ? '${(n / 1048576).toStringAsFixed(1)} MB' : '${(n / 1024).ceil()} KB';

String fmtTime(DateTime d) {
  final now = DateTime.now();
  String two(int x) => x.toString().padLeft(2, '0');
  final hm = '${two(d.hour)}:${two(d.minute)}';
  bool same(DateTime a, DateTime b) => a.year == b.year && a.month == b.month && a.day == b.day;
  if (same(d, now)) return hm;
  if (same(d, now.subtract(const Duration(days: 1)))) return '昨天 $hm';
  return '${d.year == now.year ? '' : '${d.year}年'}${d.month}月${d.day}日 $hm';
}

/// 小标签。
class Tag extends StatelessWidget {
  const Tag(this.text, {super.key, this.color = kGreenDk, this.bg = const Color(0xFFE7F8EE), this.dashed = false});
  const Tag.gray(this.text, {super.key}) : color = const Color(0xFF666666), bg = const Color(0xFFF0F0F0), dashed = false;
  final String text;
  final Color color;
  final Color bg;
  final bool dashed;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1.5),
        decoration: BoxDecoration(
          color: dashed ? null : bg,
          borderRadius: BorderRadius.circular(9),
          border: dashed ? Border.all(color: const Color(0xFFAAAAAA), width: 0.8) : null,
        ),
        child: Text(text, style: TextStyle(fontSize: 11.5, color: color, height: 1.35)),
      );
}

// ---------- 语气标注 ----------

const labelOptions = {
  'mood': ['开心', '兴奋', '平静', '无奈', '不耐烦', '生气', '委屈', '焦虑', '难过', '疲惫', '尴尬', '敷衍', '撒娇'],
  'addressee': ['自言自语', '伴侣', '父母', '孩子', '朋友', '同事', '上司', '客户', '陌生人'],
  'context': ['闲聊', '吐槽', '争执', '安慰人', '求人', '拒绝', '汇报', '开玩笑', '撒娇', '训人'],
  'delivery': ['正常', '压低声音', '提高音量', '语速快', '有气无力', '带笑', '带哭腔', '阴阳怪气'],
};
const authNames = {'live': '当场真实', 'reenact': '事后重现', 'acted': '演绎'};

/// 把一条标注摊平成一串短词，用来显示。
List<String> labelParts(Map? l) {
  if (l == null) return const [];
  return [
    ...(l['mood'] as List? ?? const []).map((e) => '$e'),
    if (l['intensity'] != null) '强度${l['intensity']}',
    if (l['addressee'] != null) '对${l['addressee']}',
    if (l['context'] != null) '${l['context']}',
    ...(l['delivery'] as List? ?? const []).map((e) => '$e'),
    if (authNames[l['authenticity']] != null) authNames[l['authenticity']]!,
    ...(l['custom_tags'] as List? ?? const []).map((e) => '$e'),
  ];
}

/// 底部弹层：标注一段语音的语气。返回标注，取消返回 null。
Future<Map<String, dynamic>?> showLabelSheet(BuildContext context, {Map? init}) => showModalBottomSheet<Map<String, dynamic>>(
      context: context,
      isScrollControlled: true,
      backgroundColor: kBar,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(14))),
      builder: (_) => _LabelSheet(init: init ?? const {}),
    );

class _LabelSheet extends StatefulWidget {
  const _LabelSheet({required this.init});
  final Map init;
  @override
  State<_LabelSheet> createState() => _LabelSheetState();
}

class _LabelSheetState extends State<_LabelSheet> {
  late final Set<String> mood = {...(widget.init['mood'] as List? ?? const []).map((e) => '$e')};
  late final Set<String> delivery = {...(widget.init['delivery'] as List? ?? const []).map((e) => '$e')};
  late int? intensity = widget.init['intensity'] as int?;
  late String? addressee = widget.init['addressee'] as String?;
  late String? ctx = widget.init['context'] as String?;
  late String? auth = widget.init['authenticity'] as String?;
  late final custom = TextEditingController(text: (widget.init['custom_tags'] as List? ?? const []).join(' '));
  late final note = TextEditingController(text: widget.init['note'] as String? ?? '');

  Widget _pill(String text, bool on, VoidCallback tap) => GestureDetector(
        onTap: () => setState(tap),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: BoxDecoration(
            color: on ? kGreenDk : Colors.white,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: on ? kGreenDk : const Color(0xFFD8D8D8)),
          ),
          child: Text(text, style: TextStyle(fontSize: 13.5, color: on ? Colors.white : kInk)),
        ),
      );

  Widget _field(String name, List<Widget> pills) => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Padding(padding: const EdgeInsets.only(top: 14, bottom: 7), child: Text(name, style: const TextStyle(fontSize: 13, color: kSub))),
        Wrap(spacing: 7, runSpacing: 7, children: pills),
      ]);

  Widget _input(TextEditingController c, String hint) => TextField(
        controller: c,
        style: const TextStyle(fontSize: 14),
        decoration: InputDecoration(
          hintText: hint,
          isDense: true,
          filled: true,
          fillColor: Colors.white,
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide.none),
        ),
      );

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.of(context).size.height * 0.82),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Center(child: Text('这句话是什么语气', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600))),
            _field('心情（可多选）', [
              for (final m in labelOptions['mood']!) _pill(m, mood.contains(m), () => mood.contains(m) ? mood.remove(m) : mood.add(m))
            ]),
            _field('强度', [for (var i = 1; i <= 5; i++) _pill('$i', intensity == i, () => intensity = intensity == i ? null : i)]),
            _field('对谁说的', [
              for (final a in labelOptions['addressee']!) _pill(a, addressee == a, () => addressee = addressee == a ? null : a)
            ]),
            _field('场合', [for (final c in labelOptions['context']!) _pill(c, ctx == c, () => ctx = ctx == c ? null : c)]),
            _field('说话方式（可多选）', [
              for (final d in labelOptions['delivery']!)
                _pill(d, delivery.contains(d), () => delivery.contains(d) ? delivery.remove(d) : delivery.add(d))
            ]),
            _field('这段录音是', [for (final e in authNames.entries) _pill(e.value, auth == e.key, () => auth = e.key)]),
            const Padding(padding: EdgeInsets.only(top: 14, bottom: 7), child: Text('自己的标签（空格分隔）', style: TextStyle(fontSize: 13, color: kSub))),
            _input(custom, '例如：对我妈专用的不耐烦'),
            const SizedBox(height: 10),
            _input(note, '备注（可不填）'),
            const SizedBox(height: 18),
            Row(children: [
              Expanded(
                  child: TextButton(
                      onPressed: () => Navigator.pop(context),
                      style: TextButton.styleFrom(backgroundColor: Colors.white, foregroundColor: kInk, padding: const EdgeInsets.symmetric(vertical: 12)),
                      child: const Text('取消'))),
              const SizedBox(width: 10),
              Expanded(
                  child: TextButton(
                      onPressed: () {
                        final tags = custom.text.trim().split(RegExp(r'\s+')).where((s) => s.isNotEmpty).toList();
                        if (mood.isEmpty && tags.isEmpty) return toast(context, '至少选一个心情');
                        Navigator.pop(context, <String, dynamic>{
                          'mood': mood.toList(),
                          'intensity': intensity,
                          'addressee': addressee,
                          'context': ctx,
                          'delivery': delivery.toList(),
                          'authenticity': auth,
                          'custom_tags': tags,
                          'note': note.text.trim().isEmpty ? null : note.text.trim(),
                        });
                      },
                      style: TextButton.styleFrom(backgroundColor: kGreenDk, foregroundColor: Colors.white, padding: const EdgeInsets.symmetric(vertical: 12)),
                      child: const Text('保存'))),
            ]),
          ]),
        ),
      ),
    );
  }
}

// ---------- 播放 ----------

/// 全应用共用一个播放器；playing 是正在播放的音频编号。
class Playback {
  Playback._() {
    _p.onPlayerComplete.listen((_) => playing.value = null);
  }
  static final Playback instance = Playback._();
  final _p = AudioPlayer();
  final playing = ValueNotifier<String?>(null);

  Future<void> toggle(String id, File f) async {
    if (playing.value == id) {
      await _p.stop();
      playing.value = null;
      return;
    }
    await _p.stop();
    playing.value = id;
    try {
      await _p.play(DeviceFileSource(f.path));
    } catch (e) {
      playing.value = null;
      rethrow;
    }
  }
}


/// 标"此刻"：心情、身体和精力状态、在哪在干嘛。返回 {mood, state, scene}；全空表示清掉。取消返回 null。
Future<Map<String, dynamic>?> showNowSheet(BuildContext context, {Map? init}) => showModalBottomSheet<Map<String, dynamic>>(
      context: context,
      isScrollControlled: true,
      backgroundColor: kBar,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(14))),
      builder: (_) => _NowSheet(init: init ?? const {}),
    );

class _NowSheet extends StatefulWidget {
  const _NowSheet({required this.init});
  final Map init;
  @override
  State<_NowSheet> createState() => _NowSheetState();
}

class _NowSheetState extends State<_NowSheet> {
  static const _moods = ['开心', '平静', '兴奋', '烦', '生气', '焦虑', '难过', '委屈', '无聊', '尴尬', '期待', '麻木'];
  static const _states = ['精力不错', '很累', '困', '正忙', '闲着', '刚睡醒', '饿', '吃撑了', '喝了酒', '不舒服', '刚运动完', '赶时间'];
  static const _scenes = ['在家', '在公司', '路上', '床上', '在外面吃饭', '和朋友一起', '一个人', '开会中', '刚下班', '深夜'];

  Set<String> _init(String k) {
    final v = widget.init[k];
    return {
      for (final x in (v is List ? v : [if (v != null) v])) ...'$x'.split('，').where((s) => s.isNotEmpty)
    };
  }

  late final Set<String> mood = _init('mood');
  late final Set<String> state = _init('state');
  late final Set<String> scene = {..._init('scene').where(_scenes.contains)};
  late final more = TextEditingController(text: _init('scene').where((s) => !_scenes.contains(s)).join('，'));

  Widget _group(String name, List<String> all, Set<String> picked) => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Padding(padding: const EdgeInsets.only(top: 14, bottom: 7), child: Text(name, style: const TextStyle(fontSize: 13, color: kSub))),
        Wrap(spacing: 7, runSpacing: 7, children: [
          for (final t in {...all, ...picked})
            GestureDetector(
              onTap: () => setState(() => picked.contains(t) ? picked.remove(t) : picked.add(t)),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                decoration: BoxDecoration(
                  color: picked.contains(t) ? kGreenDk : Colors.white,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: picked.contains(t) ? kGreenDk : const Color(0xFFD8D8D8)),
                ),
                child: Text(t, style: TextStyle(fontSize: 13.5, color: picked.contains(t) ? Colors.white : kInk)),
              ),
            ),
        ]),
      ]);

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.fromLTRB(16, 14, 16, MediaQuery.of(context).viewInsets.bottom + 20),
      child: SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('此刻的你', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: kInk)),
          const Padding(
              padding: EdgeInsets.only(top: 4),
              child: Text('接下来三小时内你说的话都会带上它，以后才知道这些话是在什么情况下说的。', style: TextStyle(fontSize: 12.5, color: kSub, height: 1.5))),
          _group('心情', _moods, mood),
          _group('身体和精力', _states, state),
          _group('在哪、在干嘛', _scenes, scene),
          const SizedBox(height: 12),
          TextField(
            controller: more,
            style: const TextStyle(fontSize: 15),
            decoration: const InputDecoration(
                hintText: '还想补一句：刚发生了什么、手上在做什么', isDense: true, filled: true, fillColor: Colors.white, border: InputBorder.none),
          ),
          const SizedBox(height: 16),
          Row(children: [
            Expanded(
              child: GestureDetector(
                onTap: () => Navigator.pop(context, <String, dynamic>{}),
                child: Container(
                    alignment: Alignment.center,
                    padding: const EdgeInsets.symmetric(vertical: 11),
                    decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(6)),
                    child: const Text('清掉', style: TextStyle(fontSize: 15, color: kInk))),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              flex: 2,
              child: GestureDetector(
                onTap: () => Navigator.pop(context, <String, dynamic>{
                  'mood': mood.toList(),
                  'state': state.toList(),
                  'scene': [...scene, if (more.text.trim().isNotEmpty) more.text.trim()],
                }),
                child: Container(
                    alignment: Alignment.center,
                    padding: const EdgeInsets.symmetric(vertical: 11),
                    decoration: BoxDecoration(color: kGreenDk, borderRadius: BorderRadius.circular(6)),
                    child: const Text('就是这样', style: TextStyle(fontSize: 15, color: Colors.white))),
              ),
            ),
          ]),
        ]),
      ),
    );
  }
}


/// 选"对面是谁"：称呼、关系、亲近程度（滑块，1 最生疏 – 10 最亲）、对方的性格、我和 TA 怎么聊。
/// people 是已经记过的人，点一下就带出上次填的内容。返回 {name, relation, closeness, personality, note}；取消返回 null。
Future<Map<String, dynamic>?> showPersonSheet(BuildContext context, {List<Map<String, dynamic>> people = const [], Map? init}) =>
    showModalBottomSheet<Map<String, dynamic>>(
      context: context,
      isScrollControlled: true,
      backgroundColor: kBar,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(14))),
      builder: (_) => _PersonSheet(people: people, init: init ?? const {}),
    );

String closenessLabel(int n) => n <= 2
    ? '很生疏，客客气气'
    : n <= 4
        ? '不太熟，有分寸'
        : n <= 6
            ? '一般熟，能聊几句'
            : n <= 8
                ? '很熟，说话随便'
                : '最亲近的那种，什么都能说';

class _PersonSheet extends StatefulWidget {
  const _PersonSheet({required this.people, required this.init});
  final List<Map<String, dynamic>> people;
  final Map init;
  @override
  State<_PersonSheet> createState() => _PersonSheetState();
}

class _PersonSheetState extends State<_PersonSheet> {
  static const _relations = ['朋友', '同事', '上司', '下属', '父母', '伴侣', '孩子', '亲戚', '同学', '客户', '网友', '陌生人'];
  static const _traits = ['爱开玩笑', '嘴损', '话多', '话少', '认真', '敏感', '强势', '温和', '慢热', '直来直去', '爱抱怨', '靠谱', '爱面子', '急性子'];

  final name = TextEditingController();
  final note = TextEditingController();
  final extra = TextEditingController();
  String? relation;
  double closeness = 5;
  bool closenessSet = false;
  final traits = <String>{};

  @override
  void initState() {
    super.initState();
    _fill(widget.init);
  }

  void _fill(Map p) {
    name.text = (p['name'] ?? '').toString();
    note.text = (p['note'] ?? '').toString();
    relation = p['relation']?.toString();
    final c = p['closeness'];
    final n = c is num ? c.toDouble() : double.tryParse('$c');
    closenessSet = n != null;
    closeness = (n ?? 5).clamp(1, 10).toDouble();
    final t = p['personality'];
    final all = [for (final x in (t is List ? t : [if (t != null) t])) '$x'];
    traits
      ..clear()
      ..addAll(all.where(_traits.contains));
    extra.text = all.where((x) => !_traits.contains(x)).join('、');
  }

  Widget _pill(String text, bool on, VoidCallback tap) => GestureDetector(
        onTap: () => setState(tap),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: BoxDecoration(
            color: on ? kGreenDk : Colors.white,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: on ? kGreenDk : const Color(0xFFD8D8D8)),
          ),
          child: Text(text, style: TextStyle(fontSize: 13.5, color: on ? Colors.white : kInk)),
        ),
      );

  Widget _title(String t) =>
      Padding(padding: const EdgeInsets.only(top: 14, bottom: 7), child: Text(t, style: const TextStyle(fontSize: 13, color: kSub)));

  Widget _input(TextEditingController c, String hint) => TextField(
        controller: c,
        style: const TextStyle(fontSize: 15),
        decoration: InputDecoration(hintText: hint, isDense: true, filled: true, fillColor: Colors.white, border: InputBorder.none),
      );

  @override
  Widget build(BuildContext context) {
    final n = closeness.round();
    return Padding(
      padding: EdgeInsets.fromLTRB(16, 14, 16, MediaQuery.of(context).viewInsets.bottom + 20),
      child: SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('对面是谁', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: kInk)),
          const Padding(
              padding: EdgeInsets.only(top: 4),
              child: Text('同样是朋友，有亲有疏，性格也不一样，你对每个人说话的方式都不同。', style: TextStyle(fontSize: 12.5, color: kSub, height: 1.5))),
          if (widget.people.isNotEmpty) ...[
            _title('记过的人（点一下带出来）'),
            Wrap(spacing: 7, runSpacing: 7, children: [
              for (final p in widget.people.take(12))
                _pill('${p['name']}${p['relation'] != null ? '（${p['relation']}）' : ''}', name.text == p['name'], () => _fill(p)),
            ]),
          ],
          _title('称呼（可以不填）'),
          _input(name, '比如 小李、我妈、王总'),
          _title('关系'),
          Wrap(spacing: 7, runSpacing: 7, children: [
            for (final r in {..._relations, if (relation != null && relation!.isNotEmpty) relation!})
              _pill(r, relation == r, () => relation = relation == r ? null : r),
          ]),
          _title('亲近程度：${closenessSet ? '$n / 10 · ${closenessLabel(n)}' : '拖一下滑块'}'),
          Row(children: [
            const Text('远', style: TextStyle(fontSize: 12.5, color: kSub)),
            Expanded(
              child: Slider(
                value: closeness,
                min: 1,
                max: 10,
                divisions: 9,
                activeColor: kGreenDk,
                onChanged: (v) => setState(() {
                  closeness = v;
                  closenessSet = true;
                }),
              ),
            ),
            const Text('亲', style: TextStyle(fontSize: 12.5, color: kSub)),
          ]),
          _title('TA 的性格'),
          Wrap(spacing: 7, runSpacing: 7, children: [
            for (final t in _traits) _pill(t, traits.contains(t), () => traits.contains(t) ? traits.remove(t) : traits.add(t)),
          ]),
          const SizedBox(height: 8),
          _input(extra, '别的性格特点，用顿号隔开'),
          _title('你和 TA 一般怎么聊'),
          _input(note, '比如 互损、只聊工作、聊游戏时话多，聊感情就不接'),
          const SizedBox(height: 16),
          GestureDetector(
            onTap: () {
              final all = [...traits, ...extra.text.split(RegExp('[、，,\\s]+')).where((s) => s.trim().isNotEmpty).map((s) => s.trim())];
              Navigator.pop(context, <String, dynamic>{
                if (name.text.trim().isNotEmpty) 'name': name.text.trim(),
                if (relation != null && relation!.isNotEmpty) 'relation': relation,
                if (closenessSet) 'closeness': n,
                if (all.isNotEmpty) 'personality': all,
                if (note.text.trim().isNotEmpty) 'note': note.text.trim(),
              });
            },
            child: Container(
                alignment: Alignment.center,
                padding: const EdgeInsets.symmetric(vertical: 11),
                decoration: BoxDecoration(color: kGreenDk, borderRadius: BorderRadius.circular(6)),
                child: const Text('就是 TA', style: TextStyle(fontSize: 15, color: Colors.white))),
          ),
        ]),
      ),
    );
  }
}
