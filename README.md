# openclaw-android-fix

OpenClaw 在 **Android / Termux / PRoot(Debian)** 上启动失败的定位结论、修复补丁与运维脚本。
验证版本：`openclaw@2026.12.2`（Node 24）。

## 症状

```
[openclaw] The CLI command failed.
[openclaw] Reason: OpenClaw state at ~/.openclaw/state/openclaw.sqlite is undergoing
   offline maintenance by sqlite-maintenance process <自己的PID>, started ...;
   retry when it finishes. holder <同一个PID> at unknown host, last renewed 0 s ago.
   Stop the holder before retrying.
```

关键细节：报错里被指认为“外来维护进程”的 PID，**就是当前启动进程自己**。所以按提示去 kill 或 recover-lock 永远解决不了，每次启动都会在 `cli.bootstrap.admission.state-snapshot` 之后立刻退出。

## 根因

`dist/gateway-lock-payload-*.mjs` 里的 `readGatewayLockProcessNamespace()` 在同一个 try 块中读取三样东西来构造身份：

1. `os.hostname()`
2. `fs.readFileSync('/proc/sys/kernel/random/boot_id')`
3. `fs.readlinkSync('/proc/self/ns/pid')`

Android 上（Termux 原生与 PRoot 都一样）：

| 读取项 | 表现 |
| --- | --- |
| `/proc/sys/kernel/random/boot_id` | `EACCES`（普通应用无权读取） |
| `/proc/self/ns/pid` | `ENOENT`（`/proc/self/ns/` 下只有 cgroup/mnt/net/time/uts，没有 pid） |

任何一项抛错 → 整个函数 catch 返回 null → `classifyGatewayLockProcessNamespace()` 得到 `unknown` → 自己刚写下的锁被判为外来持有者 → 启动拒绝。这与容器、Docker、systemd 都无关，纯属 procfs 身份探测在 Android 不可用。

**复现**：在普通 Linux 上用预加载脚本屏蔽这两个路径，即可得到一字不差的同一句报错。

## 修复

`openclaw-android-patch.sh` 给两处读取加 `try/catch` 与稳定常量回退（boot_id 用固定 32 位十六进制串，pid-ns inode 用 4026531836），不改变其他逻辑。

```bash
curl -fL -o ~/patch.sh https://raw.githubusercontent.com/csq152/openclaw-android-fix/main/openclaw-android-patch.sh
bash ~/patch.sh          # 期望：新补 2 处，已是补丁态 0 处，未匹配 0 处
bash ~/patch.sh --check  # 只看当前状态
```

补丁会先把原文件备份成 `*.bak-<时间戳>`。

## 启动与运维

`openclaw-fix.sh` 封装了体检、残留锁回收、后台启动与健康检查：

```bash
bash openclaw-fix.sh --status   # 只读：进程 / 锁 / 端口
bash openclaw-fix.sh            # 体检 + 回收残留锁 + tmux 启动 + 等 /healthz
bash openclaw-fix.sh --stop     # 优雅停止（含 recover-lock）
bash openclaw-fix.sh --restart
```

Termux 下务必在同一个 tmux 会话里启动，并且先 `termux-wake-lock`，否则 Android 后台冻结会导致反复崩溃并留下残留锁。

## 注意

- 这是非官方补丁，每次 `npm i -g openclaw` 升级都会覆盖 `dist/`，升级后需重跑一次 `bash ~/patch.sh`。
- 不要手工 rm 锁文件；只用 `openclaw gateway recover-lock --confirm <fingerprint>`。
- 补丁不含任何数据修改，不触碰 `openclaw.sqlite`。
