#!/usr/bin/env bash
# 启动数字印记。在项目根目录执行：scripts/run.sh
# 密钥等配置放在 .qiyuan/assets/env.sh（不进代码仓库），可设置的变量见 scripts/README.md。
set -euo pipefail
cd "$(dirname "$0")/.."
[ -f .qiyuan/assets/env.sh ] && . .qiyuan/assets/env.sh
cargo build --release --manifest-path server/Cargo.toml
exec server/target/release/digital-imprint
