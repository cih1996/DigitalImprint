#!/usr/bin/env bash
# 后台启动数字印记和它的 frp 映射；已在运行的不会重复启动。日志在 data/server.log 和 .qiyuan/assets/frpc.log。
set -euo pipefail
cd "$(dirname "$0")/.."
. .qiyuan/assets/env.sh
mkdir -p data
if ! pgrep -f '^server/target/release/digital-imprint' >/dev/null; then
  setsid nohup server/target/release/digital-imprint >>data/server.log 2>&1 < /dev/null &
  echo "服务已启动"
else echo "服务已在运行"; fi
if ! pgrep -f '^/usr/local/frpc/frpc -c .qiyuan/assets/frpc.toml' >/dev/null; then
  setsid nohup /usr/local/frpc/frpc -c .qiyuan/assets/frpc.toml >/dev/null 2>&1 < /dev/null &
  echo "frp 映射已启动"
else echo "frp 映射已在运行"; fi
