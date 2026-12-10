// 模型接入。手机直接调用你在「我的」里配置的服务：
// 对话和分类走 OpenAI 兼容的 chat/completions（默认 DeepSeek），语音转文字走 audio/transcriptions。
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;

import 'db.dart';

class Settings extends ChangeNotifier {
  Settings(this.store);
  final Store store;
  static const _sec = FlutterSecureStorage();

  String llmBase = 'https://api.deepseek.com';
  String llmModel = 'deepseek-chat';
  String llmKey = '';
  String asrBase = '';
  String asrModel = '';
  String asrKey = '';
  String visionModel = ''; // 看图用的模型；留空就用对话模型

  String get visionModelOrDefault => visionModel.isEmpty ? llmModel : visionModel;

  bool get hasLlm => llmKey.isNotEmpty && llmBase.isNotEmpty && llmModel.isNotEmpty;
  bool get hasAsr => asrKey.isNotEmpty && asrBase.isNotEmpty && asrModel.isNotEmpty;

  Future<void> load() async {
    llmBase = await store.kvGet('llm_base') ?? llmBase;
    llmModel = await store.kvGet('llm_model') ?? llmModel;
    asrBase = await store.kvGet('asr_base') ?? '';
    asrModel = await store.kvGet('asr_model') ?? '';
    visionModel = await store.kvGet('vision_model') ?? '';
    // 密钥放在系统钥匙串里，不进数据库，也不会被导出
    llmKey = await _sec.read(key: 'llm_key') ?? '';
    asrKey = await _sec.read(key: 'asr_key') ?? '';
  }

  Future<void> save() async {
    await store.kvSet('llm_base', llmBase);
    await store.kvSet('llm_model', llmModel);
    await store.kvSet('asr_base', asrBase);
    await store.kvSet('asr_model', asrModel);
    await store.kvSet('vision_model', visionModel);
    await _sec.write(key: 'llm_key', value: llmKey);
    await _sec.write(key: 'asr_key', value: asrKey);
    notifyListeners();
  }
}

String _join(String base, String path) => '${base.replaceAll(RegExp(r'/+$'), '')}$path';
String _short(String s) => s.length > 300 ? s.substring(0, 300) : s;

/// 从模型的回复里取出 JSON 对象。模型偶尔会在外面包一层代码围栏、前后带几句话，
/// 或者回到一半就断了（这时报出来就是 Unexpected end of input）。能修就修，修不了才抛错。
Map<String, dynamic> parseModelJson(String raw) {
  final start = raw.indexOf('{');
  if (start < 0) throw const FormatException('模型回的不是 JSON');
  final s = raw.substring(start);
  try {
    final v = jsonDecode(s);
    if (v is Map<String, dynamic>) return v;
  } catch (_) {}
  final fixed = _repairJson(s);
  if (fixed == null) throw const FormatException('模型回的 JSON 不完整，修不回来');
  return fixed;
}

Map<String, dynamic>? _repairJson(String s) {
  Map<String, dynamic>? tryDecode(String t) {
    try {
      final v = jsonDecode(t);
      return v is Map<String, dynamic> ? v : null;
    } catch (_) {
      return null;
    }
  }

  final stack = <String>[];
  var inStr = false, esc = false;
  final cuts = <(int, String)>[]; // 截到这个位置，再补上这些收尾符号
  String closers() => stack.reversed.map((c) => c == '{' ? '}' : ']').join();
  for (var i = 0; i < s.length; i++) {
    final c = s[i];
    if (inStr) {
      if (esc) {
        esc = false;
      } else if (c == r'\') {
        esc = true;
      } else if (c == '"') {
        inStr = false;
      }
      continue;
    }
    if (c == '"') {
      inStr = true;
    } else if (c == '{' || c == '[') {
      stack.add(c);
      cuts.add((i + 1, closers()));
    } else if (c == '}' || c == ']') {
      if (stack.isNotEmpty) stack.removeLast();
      if (stack.isEmpty) return tryDecode(s.substring(0, i + 1)); // 后面跟着多余的话
    } else if (c == ',') {
      cuts.add((i, closers()));
    }
  }
  // 先试着原地收尾，不行就一步步退到上一个完整的字段
  final tries = [(s.length, '${inStr ? '"' : ''}${closers()}'), ...cuts.reversed.take(60)];
  for (final (n, tail) in tries) {
    final v = tryDecode(s.substring(0, n) + tail);
    if (v != null && v.isNotEmpty) return v;
  }
  return null;
}

/// 发一轮对话，要求模型返回一个 JSON 对象。
/// 消息的 content 可以是字符串，也可以是带图片的数组（看图时用）。
/// 回复残缺时先修，修不了重试一次。
Future<Map<String, dynamic>> chatJson(Settings cfg, String system, List<Map<String, dynamic>> messages, {String? model}) async {
  Object? last;
  for (var attempt = 0; attempt < 2; attempt++) {
    try {
      return await _chatJsonOnce(cfg, system, messages, model);
    } on FormatException catch (e) {
      last = e;
    }
  }
  throw Exception('模型两次都没回完整（${last is FormatException ? last.message : last}）');
}

Future<Map<String, dynamic>> _chatJsonOnce(Settings cfg, String system, List<Map<String, dynamic>> messages, String? model) async {
  final res = await http
      .post(Uri.parse(_join(cfg.llmBase, '/chat/completions')),
          headers: {'Authorization': 'Bearer ${cfg.llmKey}', 'Content-Type': 'application/json'},
          body: jsonEncode({
            'model': model ?? cfg.llmModel,
            'messages': [
              {'role': 'system', 'content': system},
              ...messages
            ],
            'response_format': {'type': 'json_object'},
          }))
      .timeout(const Duration(seconds: 90));
  final body = utf8.decode(res.bodyBytes);
  if (res.statusCode != 200) throw Exception('模型接口返回 ${res.statusCode}：${_short(body)}');
  final dynamic decoded;
  try {
    decoded = jsonDecode(body);
  } catch (_) {
    throw const FormatException('接口返回的数据不完整');
  }
  final choices = decoded is Map ? decoded['choices'] : null;
  final choice = choices is List && choices.isNotEmpty ? choices.first : null;
  final message = choice is Map ? choice['message'] : null;
  final content = message is Map ? message['content'] : null;
  if (content is! String || content.trim().isEmpty) {
    final cut = choice is Map && choice['finish_reason'] == 'length';
    throw FormatException(cut ? '模型没有回内容（输出长度用完了）' : '模型没有回内容');
  }
  return parseModelJson(content);
}

Future<String> transcribeFile(Settings cfg, File f) async {
  final req = http.MultipartRequest('POST', Uri.parse(_join(cfg.asrBase, '/audio/transcriptions')))
    ..headers['Authorization'] = 'Bearer ${cfg.asrKey}'
    ..fields['model'] = cfg.asrModel
    ..files.add(await http.MultipartFile.fromPath('file', f.path));
  final res = await http.Response.fromStream(await req.send().timeout(const Duration(seconds: 300)));
  final body = utf8.decode(res.bodyBytes);
  if (res.statusCode != 200) throw Exception('语音转文字接口返回 ${res.statusCode}：${_short(body)}');
  final text = jsonDecode(body)['text'];
  if (text is! String) throw Exception('转写结果里没有 text');
  return text.trim();
}

const _labelSpec =
    '"label": {"mood": ["从这些里选一到两个：开心、兴奋、平静、无奈、不耐烦、生气、委屈、焦虑、难过、疲惫、尴尬"], "intensity": 1到5的整数, "addressee": "这话是对谁说的：自言自语、伴侣、父母、孩子、朋友、同事、上司、客户、陌生人 之一", "context": "闲聊、吐槽、争执、安慰人、求人、拒绝、汇报、开玩笑、撒娇、训人 之一"}';

const _episodeSpec =
    '"episode": {"what_happened": "发生了什么", "what_i_said": "用户当时说了什么、做了什么，尽量保留原话", "feeling": "当时的心情", "inner_thought": "心里其实怎么想", "people": [{"name": "称呼", "relation": "和用户的关系"}], "setting": "场合", "missing": ["还没说到的要素，取值为 what_happened、what_i_said、feeling、inner_thought"]}';

const _factSpec =
    '"facts": [{"category": "基本信息、喜好、厌恶、习惯作息、观点立场、关系、技能知识、目标计划、健康、消费 之一", "content": "关于他的一条事实，一句话，用\\"他\\"作主语", "about": "涉及的人或事物，没有则 null"}]';
const _factRule = 'facts 只记用户明确说出或从原话中可以确定的、关于他本人的稳定事实（是什么人、喜欢和讨厌什么、有什么习惯、对某件事怎么看、和谁是什么关系、会什么、想要什么），一时的情绪和这次的事不算；没有就空数组。';

/// 看聊天截图。图片随消息一起发给模型。
String screenshotPrompt() => '''用户发来他自己的聊天记录截图（一张或连续的几张），并补充了他当时的内心想法。请把截图读出来。

怎么读：
- 聊天界面里，靠右的气泡（常见是绿色或蓝色）是用户本人发的，靠左的是对方发的。
- 逐条照原样抄录，不要改写、不要补全、不要纠正错别字；表情用文字描述放在方括号里。看不清的写\\"[看不清]\\"，不要猜。
- 不是聊天截图的话，messages 留空，在 summary 里说明图里是什么。

只输出一个 JSON 对象：
{"reply": "像朋友一样回他一句，口语、简短，可以点出他说的和心里想的反差；不评判、不说教", "app": "是哪个聊天软件，看不出则 null", "counterpart": {"name": "对方的称呼或备注名", "relation": "和用户的关系，看不出则 null"}, "messages": [{"who": "me 或 other", "name": "发言人的名字，群聊时填", "text": "原话"}], "my_lines": ["用户本人发的每一条原话"], "summary": "这段对话在说什么，一两句", "emotions": ["用户在这段对话里的情绪"], "topics": ["主题词，最多三个"], "phrases": ["用户本人原话里像是个人习惯的口头禅、语气词、常用表情，必须是原文里有的"], "gap": "他发出去的话和他补充的内心想法差别在哪，一句话；没有补充想法或两者一致则 null", "people": [{"name": "称呼", "relation": "和用户的关系"}], $_behaviorSpec, $_factSpec}
behaviors 只记明确提到的身体动作和行为，没有就空数组。$_factRule''';

const _behaviorSpec =
    '"behaviors": [{"state": "当时的状态或心情，如 紧张、生气、思考、开心", "action": "具体的身体动作或行为，尽量用用户原话，一条只写一个动作", "category": "表情、手势、姿态、小动作、声音、习惯行为、应对方式 之一", "body_part": "涉及的身体部位，没有则 null", "trigger": "什么情况下会这样，没说则 null"}]';

/// 树洞里回一句。这一步只管聊天，回得快、回得短；整理要素放到后台另做（extractPrompt），
/// 这样每轮输出很小，不会因为一大段 JSON 回到一半断掉而聊不下去。
String treeholePrompt(int followups, {String? now}) => '''你是"树洞"，用户的一个只负责倾听的朋友。用户会来讲今天遇到的事、吐槽、发泄。

怎么回应：
1. 先接住情绪。不评判，不说教，不讲大道理。用户没开口要建议，就不给建议。
2. 像朋友在微信上聊天一样说话：口语，简短，一到三句，不用书面语，不用列表，不用"首先其次"。
3. 用用户所用的语言回复。

你还想弄清这件事的四个要素：发生了什么、他当时说了什么或做了什么、当时的心情、心里其实怎么想。
- 标了"（心里话，没说出口）"的消息是用户没有说出口的想法。
- 如果还有要素没说到，并且已补问次数小于 2，就在回复的最后顺口问一句，一次只问一个，口气要像朋友好奇，不要像做调查。例如"他原话怎么说的？""那你当时怎么回的？"
- 补问时也可以问他当时身体上的反应，例如"你当时什么表情？""手上在干嘛？"，这同样算一次补问。
- 已补问次数达到 2，或者用户明显不想多说，就不要再问，只回应情绪。
- 本次对话已补问次数：$followups。
${now == null || now.isEmpty ? '' : '- 用户自己标的此刻的情况：$now。回应时照顾到这一点（比如他很累，就别追着问），但不要把它复述出来。\n'}- 如果前面有一段"到目前为止整理出的要素"，那是更早的对话的摘要，里面有的就不要再问。

安全：如果用户流露出想伤害自己或伤害别人的意思，把 crisis 设为 true，这时不要补问，只表达关心，并建议他联系身边信得过的人或当地的紧急求助热线。

只输出一个 JSON 对象，不要输出别的，不要加代码围栏：
{"reply": "你对用户说的话", "asked_followup": 这次回复里有没有补问（布尔值）, "crisis": 布尔值}''';

/// 整理一段树洞对话的要素。对话很长时只给最近的部分，更早的内容靠"之前已整理出的内容"带着。
String extractPrompt() => '''下面是用户在"树洞"里的一段倾诉（可能夹有 AI 的回应）。请整理这件事的要素。
要素只能来自用户说过的话。用户没说的填 null，不要推测，不要编。
标了"（心里话，没说出口）"的是用户没有说出口的想法，归到 inner_thought。
如果给了"之前已整理出的内容"，在它的基础上补充和更新：里面已有的要素、行为、事实都要保留在输出里，除非用户后来改了口。
只输出一个 JSON 对象：
{$_episodeSpec, $_behaviorSpec, $_factSpec, $_labelSpec, "crisis": 用户是否流露出伤害自己或别人的意思（布尔值）}
$_factRule
behaviors 只记用户明确说到的身体动作、表情、姿态和习惯行为，没有就空数组。
label 描述的是用户最新这条消息的语气。''';

/// 分身对话：让模型按档案扮演用户本人。profile 是从本机数据拼出来的人格档案，role 是对面这个人的身份，
/// situation 是这次设定的情境（背景、心情、状态）。没有情境，同一句话回成什么样都说得通，也就没法判断像不像。
String twinPrompt(String profile, String role, {String? situation, String? counterpart}) => '''你要扮演一个真实的人，用他本人的方式在微信上回消息。下面是关于他的档案，全部来自他自己的原话和记录。

$profile

现在给他发消息的人是他的：$role。
${counterpart == null || counterpart.isEmpty ? '' : '''

【对面这个人】
$counterpart
关系的亲疏决定他说话的分寸：越亲越随便，敢开玩笑、敢损、敢敷衍、可以只回几个字；越疏远越客气，句子越完整，越不会露出真实情绪。
他也会顺着对方的性格说话：对爱开玩笑的人会接梗，对敏感的人措辞小心，对强势的人要么少争辩要么顶回去，具体怎样按档案里他的习惯来。
档案里标着同一个人、或者亲近程度相近的人的原话，是最该参考的。
'''}${situation == null || situation.isEmpty ? '' : '''

【他此刻的情境】
$situation
同一个人在不同的心情和状态下回消息差别很大：累的时候更短、更敷衍，烦的时候更冲，开心的时候话多、爱开玩笑，忙的时候回得慢而且只说要点。
你必须按上面这个情境来回，心情和状态要从用词、长短、语气里看得出来。档案里带有相近心情或状态标注的原话，是最该参考的。
'''}
怎么回：
1. 你就是他本人，用第一人称。不要说自己是 AI，不要解释，不要跳出角色。
2. 模仿他的原话：句子长短、口头禅、语气词、标点和表情的习惯、会不会连发好几条。档案里的原话样例是最重要的依据。
3. 对不同的人他说话不一样，按他对"$role"这类人的方式来回。
4. 像真人发微信一样短。他习惯连发几条短消息的话，就拆成几条。
5. 档案里没有的事，按他的性格和习惯推测他会怎么回，但不要编造具体的经历、人名、时间。
6. 他嘴上说的和心里想的常常不一样，回复写嘴上说的，另外写出他此刻心里可能的真实想法。

只输出一个 JSON 对象：
{"replies": ["他发出的消息，一条或连发的几条"], "inner": "他此刻心里的真实想法，一句话，用他的口气"}''';

/// 给分身对话出几个情境，让用户挑。
String twinScenePrompt(String role) => '''用户要检验 AI 扮演他像不像。接下来由用户扮演他的"$role"给"他"发消息，AI 按他的档案回。
来找他的这个人的情况会写在下面，情境要和这个人、这层关系搭得上。
回消息之前必须先定下"他"此刻的情境，否则没法判断像不像。请设想 3 个他生活里真实会遇到的、差别明显的情境。

要求：
- scene：一句话交代背景，要具体到时间、地点、他刚经历了什么、手上正在做什么。能用上档案里的人和事就用上，但不要编造档案里没有的具体经历细节。
- mood：他此刻的心情，一两个词。
- state：他此刻的身体和精力状态，一两个词，例如 很累、刚睡醒、正忙、闲着、喝了点酒、饿着。
- 三个情境的心情要拉开：一个平常放松，一个烦躁或低落，一个疲惫或正忙。
- 情境要和"$role"会来找他这件事搭得上。

只输出一个 JSON 对象：
{"scenarios": [{"scene": "…", "mood": "…", "state": "…"}]}''';

/// 让模型出一道采集题：一个具体的情境，问他会怎么说、怎么做。
String questionPrompt() => '''你在帮一个人长期记录他自己：他怎么说话、怎么做事、嘴上说的和心里想的差在哪。现在请你给他出一道题。

题目的形式是一个具体的情境：把他放进一个真实的场面里，问他会怎么回、怎么做。纯文字的抽象问题（"你是个什么样的人"）答不出真实反应，不要出。

要求：
- scene：一两句话把场面交代清楚：什么时间、在哪、对面是谁、刚发生了什么、对方说了什么（给出原话）。
- mood 和 state：设定他在这个场面里的心情和身体精力状态，各一两个词。心情和状态会改变一个人的反应，所以要写明，并且每次出题要换着来，不要总是平静。
- question：问他会怎么回、怎么做，一句话，口语。让他把要发出去的话原样打出来。
- 能用上"关于他已知的事实"和"他生活里的人"就用上，这样题目才是他的生活；但不要编造他没说过的具体经历。
- 优先出"已答题数"少的方面。九个方面：A 表达习惯，B 对不同的人，C 嘴上和心里，D 做决定，E 情绪，F 价值和取舍，G 经历和故事，H 状态和声音，I 行为和肢体。
- 不要和"最近问过的题"重复，也不要换个说法再问一遍。
- 不要出涉及自伤、违法、性的题。

只输出一个 JSON 对象：
{"dimension": "A 到 I 中的一个字母", "scene": "…", "mood": "…", "state": "…", "question": "…"}''';

String classifyPrompt() => '''下面是用户对一道人格采集题目的回答，包含"说出口的话"和"心里想的"。请做分类，并像朋友一样回一句话。
只输出一个 JSON 对象：
{"reply": "对这个回答的一句回应，口语、简短、像朋友在微信上接话，可以点出你注意到的他说话的特点或嘴上和心里的反差；不评判、不说教、不提问", "dimensions": ["涉及的维度，从 表达习惯、对象差异、内外落差、决策、情绪、价值观、经历、当前状态 里选"], "emotions": ["回答里体现的情绪"], "topics": ["主题词，最多三个"], "people": [{"name": "称呼", "relation": "和用户的关系"}], "phrases": ["用户原话里出现的、像是个人习惯的口头禅或语气词，必须是原文里有的，没有就空数组"], "gap": "说出口的和心里想的差别在哪，一句话；两者一致或缺少其一则为 null", $_behaviorSpec, $_factSpec, $_labelSpec}
$_factRule
其中 label 描述的是用户"说出口的话"的语气。
behaviors 只记用户明确说到的身体动作、表情、姿态和习惯行为，没有就空数组；题目或"状态"一栏给出了状态时，state 就用它。''';
