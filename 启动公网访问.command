#!/bin/zsh
# 一条命令：启动本机服务（如未运行）+ 创建 Cloudflare 公网 HTTPS 隧道
# 隧道运行期间会阻止 Mac 休眠；断开后自动重连（临时网址可能变化）
set -e
cd "$(dirname "$0")"

# 双击 .command 时 PATH 往往很短，补上常见安装位置
export PATH="/opt/homebrew/bin:/usr/local/bin:${HOME}/Documents/home/workbuddy/bin:${PATH}"

if ! command -v cloudflared >/dev/null 2>&1; then
  echo "还没有安装 cloudflared。请先在“终端”里运行："
  echo ""
  echo "    brew install cloudflared"
  echo ""
  echo "安装完成后，重新双击本脚本。"
  read "?按回车退出。"
  exit 1
fi

# 后台启动定期备份：有文件改动时以当天日期自动 git commit
if [[ -x "./定期备份提交.sh" ]]; then
  ./定期备份提交.sh --daemon
fi

# 若本机服务未运行，则在后台启动
if ! lsof -ti tcp:8777 >/dev/null 2>&1; then
  echo "正在后台启动本地服务…"
  nohup python3 server.py >/tmp/zx-server.log 2>&1 &
  for i in {1..20}; do
    lsof -ti tcp:8777 >/dev/null 2>&1 && break
    sleep 0.3
  done
  if ! lsof -ti tcp:8777 >/dev/null 2>&1; then
    echo "本地服务启动失败，请查看 /tmp/zx-server.log。"
    read "?按回车退出。"
    exit 1
  fi
  echo "本地服务已启动（日志：/tmp/zx-server.log）。"
else
  echo "检测到本地服务已在 8777 端口运行。"
fi

# 阻止系统在隧道运行期间休眠（这是「隔一会儿就打不开」的常见原因）
caffeinate -dims -w $$ >/dev/null 2>&1 &
CAFFEINATE_PID=$!
cleanup() {
  kill "$CAFFEINATE_PID" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

echo "正在创建公网隧道，请稍候… 连接成功后会在下方高亮显示分享链接。"
echo "默认打开即为只读；在网页右上角输入编辑指令后可修改。"
echo "注意：请保持本窗口开着；关闭后公网网址即失效。"
echo "已开启防休眠：Mac 插电时可长时间保持可访问；临时网址断开重连后可能会变。"
echo "cloudflared: $(command -v cloudflared)"
echo ""

print_link() {
  local url="$1"
  echo ""
  echo "  \033[1;33m════════════════════════════════════════════════\033[0m"
  echo "  \033[1;33m  公网分享链接（发这个网址给对方即可）：\033[0m"
  echo "  \033[1;30;43m  $url  \033[0m"
  echo "  \033[1;33m════════════════════════════════════════════════\033[0m"
  echo "  \033[2m已复制到剪贴板；也可稍后运行  cat /tmp/zx-public-url.txt  再查看。\033[0m"
  echo ""
}

classify_failure() {
  local log="$1"
  if [[ ! -s "$log" ]]; then
    print -r -- "unknown"
    return
  fi
  if grep -Eqi 'status 429|rate.?limit|too many requests|Tunnelstore request failed' "$log"; then
    print -r -- "rate-limit"
    return
  fi
  if grep -Eqi 'failed to request quick Tunnel|i/o timeout|connection refused|no such host|network is unreachable|TLS handshake|EOF' "$log"; then
    print -r -- "network"
    return
  fi
  if grep -Eqi 'quick tunnel provisioning failed' "$log"; then
    print -r -- "provision"
    return
  fi
  print -r -- "unknown"
}

attempt=0
backoff=15
max_backoff=300
LOG=/tmp/zx-tunnel.log

while true; do
  attempt=$((attempt + 1))
  : > "$LOG"

  if (( attempt > 1 )); then
    echo ""
    echo "准备第 ${attempt} 次连接…"
    echo ""
  fi

  URL_SHOWN=0
  got_url=0
  # set +e：cloudflared 退出时不要立刻结束整个脚本，方便自动重连
  set +e
  # 用 127.0.0.1，避免部分环境下 localhost 走 IPv6 导致异常
  cloudflared tunnel --url http://127.0.0.1:8777 2>&1 | while IFS= read -r line; do
    print -r -- "$line"
    print -r -- "$line" >> "$LOG"
    if [[ $URL_SHOWN -eq 0 && "$line" == *trycloudflare.com* ]]; then
      url=$(print -r -- "$line" | grep -oE 'https://[a-z0-9.-]+\.trycloudflare\.com' | head -1)
      if [[ -n "$url" ]]; then
        URL_SHOWN=1
        print -r -- "$url" > /tmp/zx-public-url.txt
        print -r -- "1" > /tmp/zx-tunnel-got-url
        printf "%s" "$url" | pbcopy 2>/dev/null || true
        print_link "$url"
      fi
    fi
  done
  exit_code=${pipestatus[1]}
  set -e

  [[ -f /tmp/zx-tunnel-got-url ]] && got_url=1
  rm -f /tmp/zx-tunnel-got-url

  # 用户主动中断（Ctrl+C）时退出，不再重连
  if [[ $exit_code -eq 130 || $exit_code -eq 2 ]]; then
    echo "已停止公网隧道。"
    break
  fi

  # 曾经成功拿到链接后又断开：短暂等待后重连
  if (( got_url )); then
    echo ""
    echo "隧道已断开。$backoff 秒后自动重连（新网址可能会变化，请把新链接再发给对方）。"
    echo "完整日志：/tmp/zx-tunnel.log"
    sleep "$backoff"
    backoff=30
    continue
  fi

  # 从未拿到链接就退出：多为 Cloudflare 临时限流（429）
  reason=$(classify_failure "$LOG")
  echo ""
  case "$reason" in
    rate-limit)
      echo "\033[1;31mCloudflare 临时隧道被限流（429），短时间创建次数过多。\033[0m"
      echo "请先关掉其他「启动公网访问」窗口，等待约 $backoff 秒后再自动重试。"
      echo "硬刷重开脚本只会更久连不上。"
      ;;
    network)
      echo "\033[1;31m网络连接异常，暂时无法创建公网隧道。\033[0m"
      echo "请检查本机网络后等待 $backoff 秒自动重试。"
      ;;
    provision)
      echo "\033[1;31mCloudflare 临时隧道创建失败。\033[0m"
      echo "$backoff 秒后自动重试。完整日志：/tmp/zx-tunnel.log"
      ;;
    *)
      echo "\033[1;31m公网隧道未能建立（退出码 $exit_code）。\033[0m"
      echo "$backoff 秒后自动重试。完整日志：/tmp/zx-tunnel.log"
      ;;
  esac
  echo ""
  sleep "$backoff"
  if (( backoff < max_backoff )); then
    backoff=$(( backoff * 2 ))
    (( backoff > max_backoff )) && backoff=$max_backoff
  fi
done
