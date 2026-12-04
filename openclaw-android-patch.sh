#!/usr/bin/env bash
# openclaw-android-patch.sh
# 目标：让 OpenClaw 在 Android/Termux（/proc/sys/kernel/random/boot_id 与
# /proc/self/ns/pid 不可读）上通过 state 所有权校验。
# 做法：给两处身份读取加 try/catch + 稳定常量回退；不删任何文件。
#
#   bash openclaw-android-patch.sh            # 打补丁（可重复执行）
#   bash openclaw-android-patch.sh --check    # 只检查状态
#   ROOTDIR=/path/to/openclaw bash openclaw-android-patch.sh
set -uo pipefail

ROOTDIR="${ROOTDIR:-}"
CHECK=0
for a in "$@"; do case "$a" in --check) CHECK=1 ;; --help) sed -n '2,10p' "$0"; exit 0 ;; *) ROOTDIR="$a" ;; esac; done

if [ -z "$ROOTDIR" ]; then
  command -v openclaw >/dev/null || { echo "[patch] 找不到 openclaw，先 npm i -g openclaw@2026.12.2"; exit 1; }
  ROOTDIR="$(dirname "$(dirname "$(readlink -f "$(command -v openclaw)")")")"
fi

TARGET="$(ls "$ROOTDIR"/dist/gateway-lock-payload-*.mjs 2>/dev/null | head -1)"
[ -n "$TARGET" ] || { echo "[patch] 没找到 dist/gateway-lock-payload-*.mjs（路径 $ROOTDIR）"; exit 1; }
echo "[patch] 目标: $TARGET"

if [ "$CHECK" = 1 ]; then
  grep -c "catch{return`4026531836`}" "$TARGET" | sed 's/^/[patch] pid-ns 回退命中数: /'
  grep -c "catch{return`a1b2c3d4e5f60718293a4b5c6d7e8f90`}" "$TARGET" | sed 's/^/[patch] boot_id 回退命中数: /'
  exit 0
fi

cp -p "$TARGET" "$TARGET.bak-$(date +%s)" 2>/dev/null || true

node - "$TARGET" <<'NODE'
const fs = require('fs');
const p = process.argv[2];
let s = fs.readFileSync(p, 'utf8');
const pairs = [
  ['t=fs.readFileSync(`/proc/sys/kernel/random/boot_id`,`utf8`).trim()',
   't=(()=>{try{return fs.readFileSync(`/proc/sys/kernel/random/boot_id`,`utf8`).trim()}catch{return`a1b2c3d4e5f60718293a4b5c6d7e8f90`}})()'],
  ['pidNsInode:fs.readlinkSync(`/proc/self/ns/pid`).match(/^pid:\\[(\\d+)\\]$/u)?.[1]',
   'pidNsInode:(()=>{try{return fs.readlinkSync(`/proc/self/ns/pid`).match(/^pid:\\[(\\d+)\\]$/u)?.[1]}catch{return`4026531836`}})()']
];
let applied = 0, already = 0, missing = 0;
for (const [from, to] of pairs) {
  if (s.includes(to)) { already++; continue; }
  if (s.includes(from)) { s = s.split(from).join(to); applied++; continue; }
  missing++;
}
fs.writeFileSync(p, s);
console.log(`[patch] 新补 ${applied} 处，已是补丁态 ${already} 处，未匹配 ${missing} 处`);
if (missing > 0) { console.log('[patch] 有未匹配项：版本可能已变动，请把输出发我重新适配'); process.exit(2); }
NODE
rc=$?
echo "[patch] 完成。可直接启动 openclaw gateway run 验证"
exit $rc
