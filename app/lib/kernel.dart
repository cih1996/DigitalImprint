// 嵌在应用里的 AgentKernel（https://github.com/cih1996/AgentKernel）。
// 多轮对话（树洞、分身）交给它：消息日志全量保留，发给模型的上下文由它裁剪，被裁掉的部分用摘要顶上。
// 内核编成静态库链进应用，不开端口；这里一次调用就是一轮对话，JSON 进、JSON 出。
import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:flutter/services.dart';

typedef _CallC = Pointer<Utf8> Function(Pointer<Utf8>);
typedef _FreeC = Void Function(Pointer<Utf8>);
typedef _FreeDart = void Function(Pointer<Utf8>);

String _ffiCall(String lib, String req) {
  final dl = DynamicLibrary.open(lib);
  final call = dl.lookupFunction<_CallC, _CallC>('di_ak_call');
  final free = dl.lookupFunction<_FreeC, _FreeDart>('di_ak_free');
  final p = req.toNativeUtf8();
  try {
    final out = call(p);
    if (out == nullptr) return '{"ok":false,"error":"内核没有返回"}';
    final s = out.toDartString();
    free(out);
    return s;
  } finally {
    malloc.free(p);
  }
}

class Kernel {
  static const _channel = MethodChannel('digital_imprint/kernel');

  /// 只在电脑上跑测试时用：指向本机编译出来的动态库。手机上走原生通道。
  static String? libPath;

  static bool? _ready;

  /// 给「我的」页面看的状态说明。
  static String status = '还没检查';

  static Future<Map<String, dynamic>> call(Map<String, dynamic> req) async {
    final s = jsonEncode(req);
    final lib = libPath;
    final out = lib != null ? await Isolate.run(() => _ffiCall(lib, s)) : await _channel.invokeMethod<String>('call', s);
    if (out == null) return {'ok': false, 'error': '内核没有返回'};
    return Map<String, dynamic>.from(jsonDecode(out) as Map);
  }

  /// 内核能不能用。不能用时调用方退回到直接请求模型接口。
  static Future<bool> ready() async {
    if (_ready != null) return _ready!;
    try {
      final r = await call({'op': 'version'});
      _ready = r['ok'] == true;
      status = _ready! ? '已启用（AgentKernel）' : '不可用：${r['error']}';
    } on MissingPluginException {
      _ready = false;
      status = '这个版本没有编入内核';
    } catch (e) {
      _ready = false;
      status = '不可用：$e';
    }
    return _ready!;
  }

  static void reset() {
    _ready = null;
    status = '还没检查';
  }

  /// 内核固定请求「地址/v1/chat/completions」。把用户填的地址换成它能用的写法；换不了返回 null。
  static String? baseFor(String llmBase) {
    var u = llmBase.trim().replaceAll(RegExp(r'/+$'), '');
    if (u.endsWith('/chat/completions')) u = u.substring(0, u.length - '/chat/completions'.length);
    final uri = Uri.tryParse(u);
    if (uri == null || !uri.hasScheme) return null;
    if (uri.path.isEmpty) return u;
    if (uri.path.endsWith('/v1')) return '$u/chat/completions';
    return null;
  }
}
