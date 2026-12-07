#!/bin/zsh
# 定期检查项目文件变更，有改动则以当天日期作为 commit message 自动提交，并推送到远程仓库。
# 用法：
#   ./定期备份提交.sh           # 前台监控（适合在终端里启动项目时执行）
#   ./定期备份提交.sh --daemon  # 后台监控（启动脚本会自动调用）
#   ./定期备份提交.sh --once    # 只检查、提交并推送一次后退出
#   ./定期备份提交.sh --push    # 不检查改动，直接把已有提交推送到远程
#   ./定期备份提交.sh --stop    # 停止后台监控
# 环境变量：
#   INTERVAL     检查间隔秒数，默认 300（5 分钟）
#   GIT_PROXY    推送使用的本地代理，默认 http://127.0.0.1:7897；设为空字符串则直连
#   PUSH_TIMEOUT 单次推送超时秒数，默认 90（防止网络卡死阻塞监控）

set -e
cd "$(dirname "$0")"

INTERVAL="${INTERVAL:-300}"
GIT_PROXY="${GIT_PROXY-http://127.0.0.1:7897}"
PUSH_TIMEOUT="${PUSH_TIMEOUT:-90}"
PIDFILE="/tmp/zx-auto-commit.pid"
LOGFILE="/tmp/zx-auto-commit.log"

ts() { date '+%Y-%m-%d %H:%M:%S'; }

# 本地代理是否可以访问（GitHub 直连常被墙，优先走代理）
proxy_up() {
  [[ -n "$GIT_PROXY" ]] || return 1
  local hp host port
  hp="${GIT_PROXY#*://}"
  hp="${hp%%/*}"
  host="${hp%%:*}"
  port="${hp##*:}"
  [[ "$port" == "$host" ]] && port=80
  /usr/bin/nc -z -w 1 "$host" "$port" >/dev/null 2>&1
}

# 在限定时间内运行命令并捕获输出，超时则终止（防止网络卡死阻塞监控）
run_bounded() {
  local secs="$1" outfile="$2"
  shift 2
  "$@" >"$outfile" 2>&1 &
  local pid=$!
  ( sleep "$secs"; kill -TERM "$pid" 2>/dev/null; sleep 3; kill -KILL "$pid" 2>/dev/null ) &
  local watcher=$!
  local rc=0
  wait "$pid" 2>/dev/null || rc=$?
  kill "$watcher" 2>/dev/null || true
  return "$rc"
}

do_commit() {
  [[ -z "$(git status --porcelain 2>/dev/null)" ]] && return 1
  git add -A
  local msg
  msg="$(date +%Y-%m-%d)"
  if git commit -m "$msg" >/dev/null 2>&1; then
    echo "[$(ts)] 已提交：$msg"
    return 0
  fi
  echo "[$(ts)] 提交失败，请检查 git 配置或冲突。" >&2
  return 1
}

# 返回值：0=已推送  2=没有需要推送的提交  1=推送失败
do_push() {
  local upstream branch ahead
  upstream="$(git rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null || true)"
  if [[ -z "$upstream" ]]; then
    branch="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
    upstream="origin/$branch"
  fi
  ahead="$(git rev-list --count "$upstream..HEAD" 2>/dev/null || echo 0)"
  [[ "${ahead:-0}" -le 0 ]] && return 2

  local outfile rc via
  outfile="$(mktemp "${TMPDIR:-/tmp}/zx-push.XXXXXX")"
  if proxy_up; then
    via="代理 $GIT_PROXY"
    run_bounded "$PUSH_TIMEOUT" "$outfile" \
      env GIT_TERMINAL_PROMPT=0 git \
        -c "http.proxy=$GIT_PROXY" \
        -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=30 \
        push origin HEAD
    rc=$?
  else
    via="直连"
    run_bounded "$PUSH_TIMEOUT" "$outfile" \
      env GIT_TERMINAL_PROMPT=0 git \
        -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=30 \
        push origin HEAD
    rc=$?
  fi

  if [[ $rc -eq 0 ]]; then
    echo "[$(ts)] 已推送 $ahead 个提交到远程（$via）"
    rm -f "$outfile"
    return 0
  fi

  echo "[$(ts)] 推送失败（$via），将在下个周期重试。" >&2
  if grep -qiE 'rejected|non-fast-forward|fetch first' "$outfile" 2>/dev/null; then
    echo "  远程存在新提交，请先在终端执行 git pull --rebase 再等待推送。" >&2
  elif [[ $rc -eq 143 || $rc -eq 137 ]]; then
    echo "  推送超时（${PUSH_TIMEOUT}s），可能是网络或代理不稳定。" >&2
  fi
  grep -vE '^[[:space:]]*$' "$outfile" 2>/dev/null | head -n 6 | while IFS= read -r l; do
    print -r -- "  $l" >&2
  done
  rm -f "$outfile"
  return 1
}

# 一个周期：先提交改动，再推送未同步的提交
run_cycle() {
  do_commit || true
  do_push || true
}

case "${1:-}" in
  --stop)
    if [[ -f "$PIDFILE" ]]; then
      pid="$(cat "$PIDFILE")"
      if kill -0 "$pid" 2>/dev/null; then
        kill "$pid" 2>/dev/null || true
        echo "已停止定期备份监控 (PID $pid)。"
      else
        echo "后台监控未在运行。"
      fi
      rm -f "$PIDFILE"
    else
      echo "后台监控未在运行。"
    fi
    exit 0
    ;;
  --once)
    do_commit || echo "[$(ts)] 工作区无变更，无需提交。"
    rc=0
    do_push || rc=$?
    case "$rc" in
      0) : ;;
      2) echo "[$(ts)] 没有需要推送的提交。" ;;
      *) : ;;  # 失败信息已由 do_push 输出
    esac
    exit 0
    ;;
  --push)
    rc=0
    do_push || rc=$?
    case "$rc" in
      2) echo "[$(ts)] 没有需要推送的提交。" ;;
    esac
    [[ "$rc" -eq 1 ]] && exit 1
    exit 0
    ;;
  --daemon|-d)
    if [[ -f "$PIDFILE" ]] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
      echo "定期备份已在运行 (PID $(cat "$PIDFILE"))，间隔 ${INTERVAL}s。"
      exit 0
    fi
    nohup "$0" --loop >>"$LOGFILE" 2>&1 &
    echo $! > "$PIDFILE"
    echo "已启动定期备份监控 (PID $!)，间隔 ${INTERVAL}s，提交后自动推送。日志：$LOGFILE"
    exit 0
    ;;
  --loop)
    # 由 --daemon 调用；循环写日志。若已有实例在运行则退出，避免重复提交/推送。
    if [[ -f "$PIDFILE" ]]; then
      _existing="$(cat "$PIDFILE" 2>/dev/null)"
      if [[ -n "$_existing" && "$_existing" != "$$" ]] && kill -0 "$_existing" 2>/dev/null; then
        echo "[$(ts)] 已有监控在运行 (PID $_existing)，本实例退出以避免重复。" >&2
        exit 0
      fi
    fi
    echo $$ > "$PIDFILE"
    trap 'rm -f "$PIDFILE"; exit 0' EXIT INT TERM
    echo "[$(ts)] 开始监控，间隔 ${INTERVAL}s（有改动则提交并推送）。"
    while true; do
      run_cycle
      sleep "$INTERVAL"
    done
    ;;
  ""|--foreground|-f)
    echo "定期备份监控已启动（前台）。有文件改动将以当天日期提交并推送，间隔 ${INTERVAL}s。"
    echo "按 Ctrl+C 停止。也可用：./定期备份提交.sh --daemon 后台运行。"
    echo ""
    trap 'echo ""; echo "已停止定期备份监控。"; exit 0' INT TERM
    while true; do
      run_cycle
      sleep "$INTERVAL"
    done
    ;;
  -h|--help)
    echo "用法：$0 [--daemon|--once|--push|--stop|--foreground]"
    echo "  （无参数）     前台定期监控：有改动即提交并推送"
    echo "  --daemon, -d  后台运行"
    echo "  --once        提交并推送一次"
    echo "  --push        不检查改动，直接推送已有提交"
    echo "  --stop        停止后台监控"
    echo "  INTERVAL=60 $0               可自定义检查间隔（秒）"
    echo "  GIT_PROXY=http://127.0.0.1:7897 $0   指定推送代理（设为空则直连）"
    exit 0
    ;;
  *)
    echo "未知参数：$1（用 --help 查看用法）" >&2
    exit 1
    ;;
esac
