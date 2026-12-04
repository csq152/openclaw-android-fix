#!/usr/bin/env bash
# openclaw-fix.sh — Termux / PRoot(Debian) 下 OpenClaw Gateway 一键恢复
# 已对照 openclaw@2026.12.2 源码核对：recover-lock(--confirm/--json)、
# gateway run(--port)、gateway stop(--force，仅 launchd/systemd/schtasks)、
# 探针路由 GET /healthz、锁文件 $STATE/tmp/openclaw-<uid>/state.<hash16>.lock
#
#   bash openclaw-fix.sh            # 体检 + 清残留锁 + 后台启动 + 等到就绪
#   bash openclaw-fix.sh --status   # 只看状态（不起任何进程）
#   bash openclaw-fix.sh --stop     # 优雅停止 + 回收残留锁
#   bash openclaw-fix.sh --restart  # 停止后重启
#   bash openclaw-fix.sh --port=18789
#
# 原则：只调用官方命令，绝不 rm 任何 sqlite / lock 文件；判定不了就停。
set -uo pipefail

STATE="${OPENCLAW_STATE_DIR:-/root/.openclaw}"
WAIT="${WAIT:-120}"
TMUX_NAME="${TMUX_NAME:-claw}"
MODE="start"
PORT_ARG=""

for a in "$@"; do
  case "$a" in
    --stop)    MODE=stop ;;
    --status)  MODE=status ;;
    --restart) MODE=restart ;;
    --port=*)  PORT_ARG="${a#*=}" ;;
    -h|--help) sed -n '2,14p' "$0"; exit 0 ;;
    *) printf '未知参数: %s\n' "$a" >&2; exit 2 ;;
  esac
done

say()  { printf '\033[36m[fix]\033[0m %s\n' "$*"; }
warn() { printf '\033[33m[fix]\033[0m %s\n' "$*"; }
die()  { printf '\033[31m[fix]\033[0m %s\n' "$*" >&2; exit 1; }

# ---------- 基础能力 ----------
has_oc() { command -v openclaw >/dev/null 2>&1; }

resolve_port() {
  if [ -n "$PORT_ARG" ]; then PORT="$PORT_ARG"; return; fi
  local p=""
  if has_oc; then
    p="$(openclaw config get gateway.port 2>/dev/null | grep -oE '[0-9]{2,5}' | head -1)"
  fi
  PORT="${p:-18789}"
}

health() { curl -fsS -m 3 "http://127.0.0.1:${PORT}/healthz" >/dev/null 2>&1; }

# 只匹配明确的 OpenClaw 进程，绝不泛杀
procs() {
  ps -ef 2>/dev/null \
    | grep -E 'openclaw-gateway|[o]penclaw gateway run|sqlite-maintenance' \
    | grep -v grep
}

locks() {
  find "$STATE/tmp" -maxdepth 3 \( -name 'state.*.lock' -o -name 'gateway.state.lock' \) -print 2>/dev/null
}

# 从 --json 输出里取 confirmation 字段（优先 node，退回 python3）
json_field() {
  local field="$1"
  if command -v node >/dev/null 2>&1; then
    node -e '
      let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{
        try{const o=JSON.parse(s);const v=o[""" + process.argv[1] + """];if(v!==undefined&&v!==null&&v!=="")console.log(v);}catch(e){}
      });' "$field" 2>/dev/null
  elif command -v python3 >/dev/null 2>&1; then
    python3 -c 'import sys,json
try:
  d=json.load(sys.stdin)
  v=d.get(sys.argv[1])
  print(v if v not in (None,"") else "")
except Exception:
  pass' "$field" 2>/dev/null
  fi
}

preflight() {
  [ -d "$STATE" ] || die "状态目录不存在: $STATE（先 openclaw onboard，或设置 OPENCLAW_STATE_DIR）"
  has_oc || die "PATH 里找不到 openclaw 命令"
  resolve_port
  say "内核 $(uname -r) | 版本 $(openclaw --version 2>/dev/null | head -1) | 端口 $PORT"
  local av
  av="$(df -P "$STATE" 2>/dev/null | awk 'NR==2{print $4}')"
  if [ -n "${av:-}" ] && [ "$av" -lt 200000 ] 2>/dev/null; then
    warn "剩余空间仅 ${av}KB：Doctor/VACUUM 可能因此失败"
  fi
}

# ---------- 锁回收（唯一合法路径） ----------
recover_lock() {
  local out fp present
  out="$(openclaw gateway recover-lock --json 2>&1)" || true
  case "$out" in
    *'{'*) : ;;
    *) printf '%s\n' "$out" | sed 's/^/    /' ;;
  esac
  present="$(printf '%s' "$out" | json_field present)"
  if [ "$present" = "false" ]; then say "没有锁或 owner lease，无需回收"; return 0; fi
  fp="$(printf '%s' "$out" | json_field confirmation)"
  if [ -z "$fp" ]; then
    warn "拿不到 confirmation fingerprint，原始输出："
    printf '%s\n' "$out" | sed 's/^/    /'
    warn "若提示 owner lease 仍 live，先去另一个 Termux 会话停掉它，再重跑本脚本。"
    return 1
  fi
  say "回收中，fingerprint=$fp"
  openclaw gateway recover-lock --confirm "$fp" --json 2>&1 | sed 's/^/    /'
  return 0
}

wait_health() {
  local i="$1"
  while [ "$i" -gt 0 ]; do health && return 0; sleep 1; i=$((i-1)); done
  return 1
}

# ---------- 动作 ----------
do_stop() {
  health && say "Gateway 当前在 $PORT 有响应"
  command -v tmux >/dev/null 2>&1 && tmux kill-session -t "$TMUX_NAME" 2>/dev/null
  if has_oc; then
    say "openclaw gateway stop --force（Termux 无 service manager，预期会失败并回落到信号）"
    openclaw gateway stop --force 2>&1 | sed 's/^/    /'
  fi
  if procs | grep -q .; then
    warn "剩余进程："; procs | sed 's/^/    /'
    pkill -TERM -f 'openclaw-gateway' 2>/dev/null
    pkill -TERM -f 'openclaw gateway run' 2>/dev/null
    pkill -TERM -f 'sqlite-maintenance' 2>/dev/null
    sleep 5
  fi
  if procs | grep -q .; then
    warn "SIGTERM 后仍在，升级 SIGKILL："; procs | sed 's/^/    /'
    pkill -KILL -f 'openclaw-gateway' 2>/dev/null
    pkill -KILL -f 'openclaw gateway run' 2>/dev/null
    pkill -KILL -f 'sqlite-maintenance' 2>/dev/null
    sleep 2
  fi
  if procs | grep -q .; then
    warn "仍有进程存活（Termux 可能已冻结该会话）："; procs | sed 's/^/    /'
  fi
  if [ -n "$(locks)" ]; then
    warn "存在残留锁："; locks | sed 's/^/    /'
    recover_lock || warn "回收未完成，稍后再执行一次 --stop"
  fi
  if health; then warn "端口 $PORT 仍被占用：ss -ltnp | grep $PORT"; else say "已停止，端口已释放"; fi
}

do_start() {
  if health; then say "已在 $PORT 正常响应，复用现有实例"; return 0; fi

  if procs | grep -q .; then
    warn "检测到既有进程，先给它 $WAIT 秒收尾（可能是上一轮维护）："
    procs | sed 's/^/    /'
    if wait_health "$WAIT"; then say "它已就绪，复用"; return 0; fi
    warn "等待超时，转为停止流程"
    do_stop
  fi

  if [ -n "$(locks)" ]; then
    warn "存在残留锁文件："; locks | sed 's/^/    /'
    recover_lock || die "锁回收失败，见上方输出"
    if [ -n "$(locks)" ]; then die "锁仍在：$(locks | tr '\n' ' ')"; fi
  fi

  command -v termux-wake-lock >/dev/null 2>&1 && termux-wake-lock 2>/dev/null
  LOG="$STATE/logs/gateway-run.log"
  mkdir -p "$STATE/logs"

  local run_args=""
  [ -n "$PORT_ARG" ] && run_args="--port $PORT_ARG"

  if command -v tmux >/dev/null 2>&1; then
    tmux has-session -t "$TMUX_NAME" 2>/dev/null && tmux kill-session -t "$TMUX_NAME"
    tmux new-session -d -s "$TMUX_NAME" "openclaw gateway run $run_args > '$LOG' 2>&1"
    say "已用 tmux 会话 '$TMUX_NAME' 后台启动；attach: tmux attach -t $TMUX_NAME"
  else
    nohup openclaw gateway run $run_args >"$LOG" 2>&1 &
    say "已用 nohup 后台启动（PID $!）；建议装 tmux 以便保活"
  fi

  if wait_health "$WAIT"; then
    say "启动成功：http://127.0.0.1:${PORT}/healthz 就绪"
    procs | sed 's/^/    /'
    return 0
  fi
  warn "等待 ${WAIT}s 未就绪，最近 40 行日志："
  tail -n 40 "$LOG" 2>/dev/null | sed 's/^/    /'
  return 1
}

# ---------- 入口 ----------
preflight
case "$MODE" in
  status)
    if health; then say "健康: OK ($PORT)"; else warn "健康: 无响应 ($PORT)"; fi
    say "进程:"; procs | sed 's/^/    /'; procs | grep -q . || echo "    (无)"
    say "锁:";   locks  | sed 's/^/    /'; locks  | grep -q . || echo "    (无)"
    ;;
  stop)    do_stop ;;
  restart) do_stop; do_start; exit $? ;;
  start)   do_start; exit $? ;;
esac
