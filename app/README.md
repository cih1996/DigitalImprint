# 数字印记 iOS 版

Flutter 写的本机版。没有服务器，记录和录音都存在手机里。

## 结构

| 文件 | 内容 |
|---|---|
| `lib/main.dart` | 入口和底部三个页签：对话、印记、我的 |
| `lib/chat_page.dart` | 对话页：微信式聊天、按住说话、加号面板（传截图、今日一问、说心里话、记行为、和分身聊、配音、多种语气、新话题） |
| `lib/imprint_page.dart` | 印记页：概览（口头禅、情绪、主题、反差、人物、分身像不像）、记录、档案（关于本人的事实）、行为（按状态看动作印记）、事件、语音覆盖；导出 |
| `lib/me_page.dart` | 我的页：AI 配置、语音转文字配置、隐私开关、补跑分析、清空数据 |
| `lib/engine.dart` | 业务逻辑：树洞、出题、答题、截图、后台分析、人格档案和分身回复、导出 |
| `lib/llm.dart` | 模型接入和提示词；设置（密钥存在系统钥匙串） |
| `lib/db.dart` | 本机 SQLite 存储和音频文件管理 |
| `lib/ui.dart` | 共用界面零件：语气标注弹层、播放器 |
| `assets/questions.json` | 题库，由 `scripts/gen_questions.py` 从 `docs/题库-v0.md` 生成 |
| `integration_test/app_test.dart` | 流程测试（不接 AI）：答题、树洞、记行为、印记页、我的页、导出包 |
| `integration_test/ai_test.dart` | 流程测试（接假模型 `scripts/mock_llm.js`）：树洞回应、行为提取、分身对话和评价、截图读取、档案 |

## 数据放在哪

应用的文档目录下：

- `imprint.db`：一个 SQLite 文件。原始记录、语气标注、AI 提取结果、聊天窗口记录都在里面。
- `audio/年/月/编号.wav`：录音原件，48kHz 单声道 16 位无损，不做降噪、回声消除、自动增益。
- `images/年/月/编号.jpg`：截图，选图时宽度压到 1400 以内。

手机上一个人的数据量不大，所以没有像服务器版那样按年分库；音频按年月分目录。导出包的格式和服务器版一致。

## 几种采集方式的数据去向

- **传截图**：一张或连续几张聊天截图配一段内心想法，存成一条记录（mode=screenshot）。看图模型读出对话后，本人发的原话（my_lines）、对方是谁、主题、反差都进提取层。
- **和分身聊**：AI 按本机数据拼出的人格档案扮演本人。用户扮演别人时说的话不进本人记录；每句回复可评「像我 / 不像我」（evals 表）；不像时用户示范的回复作为原话存入（mode=correction）。
- **档案**（facts 表）和**行为**（behaviors 表）由模型从所有输入里提取，来源记录删除时一并删除。

## 编译和安装

```bash
flutter pub get
flutter build ios --release
xcrun devicectl device install app --device <设备编号> build/ios/iphoneos/Runner.app
```

签名团队在 `ios/Runner.xcodeproj` 里（`DEVELOPMENT_TEAM`），换账号时改这一项。

## 测试

```bash
xcrun simctl uninstall <模拟器编号> com.cih1996.digitalImprint   # 保证空数据
flutter test integration_test/app_test.dart -d <模拟器编号>
node ../scripts/mock_llm.js 18790 &                              # 假模型
flutter test integration_test/ai_test.dart -d <模拟器编号>
```

模拟器没有麦克风输入，录音、播放、语音转文字、从相册选图需要在真机上手动验证。
