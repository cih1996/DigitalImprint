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
| `lib/llm.dart` | 模型接入和提示词；设置（密钥存在系统钥匙串）；模型回复残缺时的修复和重试 |
| `lib/kernel.dart` | 调用嵌在应用里的 [AgentKernel](https://github.com/cih1996/AgentKernel)：多轮对话的上下文由它管 |
| `native/di_ak/` | 把 AgentKernel 包成静态库的一层 Rust 代码：一个阻塞的 C 接口，JSON 进、JSON 出，不开端口 |
| `lib/db.dart` | 本机 SQLite 存储和音频文件管理 |
| `lib/ui.dart` | 共用界面零件：语气标注弹层、播放器 |
| `assets/questions.json` | 题库，由 `scripts/gen_questions.py` 从 `docs/题库-v0.md` 生成 |
| `test/engine_test.dart` | 核心逻辑测试，在电脑上直接跑（接假模型）；带上内核的动态库可以连内核一起测 |
| `integration_test/app_test.dart` | 流程测试（不接 AI）：答题、树洞、记行为、印记页、我的页、导出包 |
| `integration_test/ai_test.dart` | 流程测试（接假模型 `scripts/mock_llm.js`）：树洞回应、行为提取、分身对话和评价、截图读取、档案 |

## 数据放在哪

应用的文档目录下：

- `imprint.db`：一个 SQLite 文件。原始记录、语气标注、AI 提取结果、聊天窗口记录都在里面。
- `audio/年/月/编号.wav`：录音原件，48kHz 单声道 16 位无损，不做降噪、回声消除、自动增益。
- `images/年/月/编号.jpg`：截图，选图时宽度压到 1400 以内。
- `kernel/sessions/会话编号/`：AgentKernel 的会话文件（消息日志、裁剪状态、摘要）。只留正在进行的那段树洞对话和分身对话，换话题或对话结束就清掉；不含密钥。

## 多轮对话的上下文怎么管

树洞和分身对话是多轮的，聊久了上下文会越来越长。这部分交给嵌在应用里的 AgentKernel：

- 每段对话是内核里的一个会话。消息日志全量保留，发给模型的只是其中一部分：活跃消息超过 16 条（分身 24 条）时，只留最近 5 轮（分身 8 轮）。
- 被裁掉的部分不是直接丢：树洞每说一句，后台会把这件事整理成要素（发生了什么、说了什么、心情、心里想的），这份要素作为摘要注入上下文，模型靠它记得前面聊过什么。
- 树洞的回复和整理分成两次请求：回复只要一句话，输出很短，先回来；要素、行为、事实、语气标注在后台整理，失败了不影响聊天，之后可以补跑。
- 模型回的 JSON 包了代码围栏、回到一半断掉，会先修复，修不了再重试一次；没按 JSON 回、直接说了话，就把那句话当回复。
- 内核不可用（比如接口地址不是 `…/v1` 这种内核能接的写法）时，应用按同样的裁剪办法直接请求模型。「我的 → 测试连接」会显示内核有没有启用。
- 单次请求（答题分类、读截图、后台整理）不经过内核，直接请求模型接口。

手机上一个人的数据量不大，所以没有像服务器版那样按年分库；音频按年月分目录。导出包的格式和服务器版一致。

## 几种采集方式的数据去向

- **情境**（心情、状态、场景）：同一句话，累的时候和开心的时候说出来不一样，所以记录和扮演都带着情境。三个来源：用户在输入框上方标的「此刻」（三小时内有效，存进每条记录的 `meta.now`）；AI 出题时题目里设定的情境（`meta.scene / mood / state`）；分身对话开始前定下的情境（`evals.context`，示范回复的 `meta`）。人格档案里的原话都带着当时的情境。
- **对象**（people 表）：对面是谁、关系、亲近程度（滑块，1 最生疏 – 10 最亲）、对方的性格、和 TA 怎么聊。同样是朋友，有亲有疏，性格不同，说话方式也不同。分身对话开始前先选对象；传截图时可以选对方是谁，选了的以用户选的为准。人格档案里的原话带着对象的亲近程度和性格。
- **今日一问**：配了 AI 时由模型按已有的事实、人物和各方面的答题数现出一道带情境的题（场面、对方原话、设定的心情和状态），题号以方面字母开头（如 `C-ai-…`）；没配 AI 或出题失败时用内置题库。
- **传截图**：一张或连续几张聊天截图配一段内心想法，存成一条记录（mode=screenshot）。看图模型读出对话后，本人发的原话（my_lines）、对方是谁、主题、反差都进提取层。
- **和分身聊**：先选对面是谁，再定「你」此刻的情境（AI 给三个可选，也可以自己写或直接用「此刻」），AI 按本机数据拼出的人格档案在这个情境下扮演本人，中途可以换情境。用户扮演别人时说的话不进本人记录；每句回复可评「像我 / 不像我」（evals 表）；不像时用户示范的回复作为原话存入（mode=correction）。
- **档案**（facts 表）和**行为**（behaviors 表）由模型从所有输入里提取，来源记录删除时一并删除。

## 编译和安装

```bash
../scripts/build_kernel.sh ios      # 编译嵌入的 AgentKernel（要 Rust 和 aarch64-apple-ios 目标），源码改了才需要重编
flutter pub get
flutter build ios --release
xcrun devicectl device install app --device <设备编号> build/ios/iphoneos/Runner.app
```

签名团队在 `ios/Runner.xcodeproj` 里（`DEVELOPMENT_TEAM`），换账号时改这一项。

## 测试

```bash
node ../scripts/mock_llm.js 18790 &                              # 假模型
flutter test test/engine_test.dart                               # 核心逻辑，不带内核
../scripts/build_kernel.sh host                                  # 编出本机的内核动态库
DI_AK_LIB=$PWD/native/di_ak/target/release/libdi_ak.dylib flutter test test/engine_test.dart   # 连内核一起测

xcrun simctl uninstall <模拟器编号> com.cih1996.digitalImprint   # 保证空数据
flutter test integration_test/app_test.dart -d <模拟器编号>
flutter test integration_test/ai_test.dart -d <模拟器编号>
```

模拟器没有麦克风输入，录音、播放、语音转文字、从相册选图需要在真机上手动验证。
