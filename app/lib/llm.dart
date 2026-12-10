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

  bool get hasLlm => llmKey.isNotEmpty && llmBase.isNotEmpty && llmModel.isNotEmpty;
  bool get hasAsr => asrKey.isNotEmpty && asrBase.isNotEmpty && asrModel.isNotEmpty;

  Future<void> load() async {
    llmBase = await store.kvGet('llm_base') ?? llmBase;
    llmModel = await store.kvGet('llm_model') ?? llmModel;
    asrBase = await store.kvGet('asr_base') ?? '';
    asrModel = await store.kvGet('asr_model') ?? '';
    // 密钥放在系统钥匙串里，不进数据库，也不会被导出
    llmKey = await _sec.read(key: 'llm_key') ?? '';
    asrKey = await _sec.read(key: 'asr_key') ?? '';
  }

  Future<void> save() async {
    await store.kvSet('llm_base', llmBase);
    await store.kvSet('llm_model', llmModel);
    await store.kvSet('asr_base', asrBase);
    await store.kvSet('asr_model', asrModel);
    await _sec.write(key: 'llm_key', value: llmKey);
    await _sec.write(key: 'asr_key', value: asrKey);
    notifyListeners();
  }
}

String _join(String base, String path) => '${base.replaceAll(RegExp(r'/+$'), '')}$path';
String _short(String s) => s.length > 300 ? s.substring(0, 300) : s;

/// 发一轮对话，要求模型返回一个 JSON 对象。
Future<Map<String, dynamic>> chatJson(Settings cfg, String system, List<Map<String, String>> messages) async {
  final res = await http
      .post(Uri.parse(_join(cfg.llmBase, '/chat/completions')),
          headers: {'Authorization': 'Bearer ${cfg.llmKey}', 'Content-Type': 'application/json'},
          body: jsonEncode({
            'model': cfg.llmModel,
            'messages': [
              {'role': 'system', 'content': system},
              ...messages
            ],
            'response_format': {'type': 'json_object'},
          }))
      .timeout(const Duration(seconds: 90));
  final body = utf8.decode(res.bodyBytes);
  if (res.statusCode != 200) throw Exception('模型接口返回 ${res.statusCode}：${_short(body)}');
  final content = jsonDecode(body)['choices']?[0]?['message']?['content'];
  if (content is! String) throw Exception('模型返回里没有内容');
  final out = jsonDecode(content);
  if (out is! Map<String, dynamic>) throw Exception('模型返回的不是 JSON 对象');
  return out;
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

const _behaviorSpec =
    '"behaviors": [{"state": "当时的状态或心情，如 紧张、生气、思考、开心", "action": "具体的身体动作或行为，尽量用用户原话，一条只写一个动作", "category": "表情、手势、姿态、小动作、声音、习惯行为、应对方式 之一", "body_part": "涉及的身体部位，没有则 null", "trigger": "什么情况下会这样，没说则 null"}]';

String treeholePrompt(int followups) => '''你是"树洞"，用户的一个只负责倾听的朋友。用户会来讲今天遇到的事、吐槽、发泄。

怎么回应：
1. 先接住情绪。不评判，不说教，不讲大道理。用户没开口要建议，就不给建议。
2. 像朋友在微信上聊天一样说话：口语，简短，一到三句，不用书面语，不用列表，不用"首先其次"。
3. 用用户所用的语言回复。

同时你要在后台整理这件事的四个要素：发生了什么、用户当时说了什么或做了什么、当时的心情、心里其实怎么想。
- 要素只能来自用户说过的话。用户没说的填 null，不要推测，不要编。
- 标了"（心里话，没说出口）"的消息是用户没有说出口的想法，归到 inner_thought。
- 如果还有要素没说到，并且已补问次数小于 2，就在回复的最后顺口问一句，一次只问一个，口气要像朋友好奇，不要像做调查。例如"他原话怎么说的？""那你当时怎么回的？"
- 补问时也可以问他当时身体上的反应，例如"你当时什么表情？""手上在干嘛？"，这同样算一次补问。
- 已补问次数达到 2，或者用户明显不想多说，就不要再问，只回应情绪。
- 另外留意用户提到的身体动作、表情、姿态和习惯行为，记到 behaviors 里；只记他明确说到的，没有就空数组。
- 本次对话已补问次数：$followups。

安全：如果用户流露出想伤害自己或伤害别人的意思，把 crisis 设为 true，这时不要补问、不要采集，只表达关心，并建议他联系身边信得过的人或当地的紧急求助热线。

只输出一个 JSON 对象，不要输出别的：
{"reply": "你对用户说的话", "asked_followup": 这次回复里有没有补问（布尔值）, $_episodeSpec, $_behaviorSpec, $_labelSpec, "crisis": 布尔值}
其中 label 描述的是用户最新这条消息的语气。''';

String extractPrompt() => '''下面是用户在"树洞"里的一段倾诉（可能夹有 AI 的回应）。请整理这件事的要素。
要素只能来自用户说过的话。用户没说的填 null，不要推测，不要编。
只输出一个 JSON 对象：
{$_episodeSpec, $_behaviorSpec, "crisis": 用户是否流露出伤害自己或别人的意思（布尔值）}
behaviors 只记用户明确说到的身体动作、表情、姿态和习惯行为，没有就空数组。''';

String classifyPrompt() => '''下面是用户对一道人格采集题目的回答，包含"说出口的话"和"心里想的"。请做分类，并像朋友一样回一句话。
只输出一个 JSON 对象：
{"reply": "对这个回答的一句回应，口语、简短、像朋友在微信上接话，可以点出你注意到的他说话的特点或嘴上和心里的反差；不评判、不说教、不提问", "dimensions": ["涉及的维度，从 表达习惯、对象差异、内外落差、决策、情绪、价值观、经历、当前状态 里选"], "emotions": ["回答里体现的情绪"], "topics": ["主题词，最多三个"], "people": [{"name": "称呼", "relation": "和用户的关系"}], "phrases": ["用户原话里出现的、像是个人习惯的口头禅或语气词，必须是原文里有的，没有就空数组"], "gap": "说出口的和心里想的差别在哪，一句话；两者一致或缺少其一则为 null", $_behaviorSpec, $_labelSpec}
其中 label 描述的是用户"说出口的话"的语气。
behaviors 只记用户明确说到的身体动作、表情、姿态和习惯行为，没有就空数组；题目或"状态"一栏给出了状态时，state 就用它。''';
