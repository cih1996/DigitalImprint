// 数字印记：本机版。三个页签：对话、印记、我的。数据全部存在手机里。
import 'package:material_ui/material_ui.dart';

import 'chat_page.dart';
import 'db.dart';
import 'engine.dart';
import 'imprint_page.dart';
import 'llm.dart';
import 'me_page.dart';
import 'ui.dart';

/// 测试用：拿到应用正在用的 Engine。
Engine? debugEngine;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final store = Store();
  await store.open();
  final cfg = Settings(store);
  await cfg.load();
  final engine = Engine(store, cfg);
  await engine.init();
  debugEngine = engine;
  runApp(ImprintApp(engine: engine));
}

class ImprintApp extends StatelessWidget {
  const ImprintApp({super.key, required this.engine});
  final Engine engine;

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: '数字印记',
        debugShowCheckedModeBanner: false,
        theme: ThemeData(
          useMaterial3: true,
          colorScheme: ColorScheme.fromSeed(seedColor: kGreenDk, surface: kBg),
          scaffoldBackgroundColor: kBg,
          splashFactory: NoSplash.splashFactory,
          highlightColor: Colors.transparent,
        ),
        home: Home(engine: engine),
      );
}

class Home extends StatefulWidget {
  const Home({super.key, required this.engine});
  final Engine engine;
  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> {
  int _tab = 0;
  final _chat = GlobalKey<ChatPageState>();
  final _imprint = GlobalKey<ImprintPageState>();
  final _me = GlobalKey<MePageState>();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: IndexedStack(index: _tab, children: [
        ChatPage(key: _chat, engine: widget.engine),
        ImprintPage(key: _imprint, engine: widget.engine, onChanged: () => _chat.currentState?.reload()),
        MePage(key: _me, engine: widget.engine, onChanged: () => _chat.currentState?.reload()),
      ]),
      bottomNavigationBar: Container(
        decoration: const BoxDecoration(color: kBar, border: Border(top: BorderSide(color: kLine))),
        child: SafeArea(
          top: false,
          child: SizedBox(
            height: 52,
            child: Row(children: [
              _tabBtn(0, '对话', Icons.chat_bubble_outline, Icons.chat_bubble),
              _tabBtn(1, '印记', Icons.fingerprint, Icons.fingerprint),
              _tabBtn(2, '我的', Icons.person_outline, Icons.person),
            ]),
          ),
        ),
      ),
    );
  }

  Widget _tabBtn(int i, String label, IconData icon, IconData activeIcon) {
    final on = _tab == i;
    return Expanded(
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {
          FocusScope.of(context).unfocus();
          setState(() => _tab = i);
          // 切到印记或我的时重新读数据，保证看到的是最新的
          if (i == 1) _imprint.currentState?.reload();
          if (i == 2) _me.currentState?.reload();
        },
        child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
          Icon(on ? activeIcon : icon, size: 25, color: on ? kGreenDk : kInk),
          Text(label, style: TextStyle(fontSize: 10.5, color: on ? kGreenDk : kInk)),
        ]),
      ),
    );
  }
}
