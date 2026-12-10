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
