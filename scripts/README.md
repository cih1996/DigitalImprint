# 脚本索引

都在项目根目录执行。

| 脚本 | 作用 |
|---|---|
| `scripts/run.sh` | 编译并启动服务。会先读取 `.qiyuan/assets/env.sh` 里的配置（密钥放这里，不进代码仓库） |
| `scripts/start_bg.sh` | 后台启动服务和 frp 映射（映射配置在 `.qiyuan/assets/frpc.toml`，不进仓库），已在运行的不会重复启动。服务器重启后需要重新执行 |
| `scripts/smoke.sh` | 冒烟测试。用临时数据目录和假的模型服务把主要接口走一遍，不碰真实数据，不调真实模型 |
| `scripts/ui_check.js` | 界面检查：无头浏览器模拟手机走一遍对话并截图。会真的写入数据，只能对临时数据目录起的测试服务用，不要对正式地址用 |
| `scripts/mock_llm.js` | 冒烟测试用的假模型服务，由 smoke.sh 调用 |

`.qiyuan/assets/env.sh` 的写法示例：

```bash
export DEEPSEEK_API_KEY=你的密钥
# 语音转文字，三项都填才生效
# export ASR_BASE_URL=
# export ASR_API_KEY=
# export ASR_MODEL=
# 放到服务器上对外访问时
# export DI_BIND=0.0.0.0:8787
# export DI_TOKEN=自己定一个口令
```

全部可用变量见 `docs/技术实现.md`。
