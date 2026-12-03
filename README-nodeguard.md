# nodeguard 节点守护

mihomo/nikki mihomo API 守护脚本，旁路由（iStoreOS）每 5 分钟 cron 一轮。

## 部署
- `/root/nodeguard.sh`（cron `*/5 * * * *`）+ `/root/nodeguard.conf`（参考 `nodeguard.conf.example`，含密钥不入仓）
- `/root/selfupdate.sh`（cron `10 5 * * *`）每日从本仓库拉最新 nodeguard.sh：语法校验 → 版本哨兵（拒旧版回滚）→ md5 对比 → 抢 nodeguard 单实例锁互斥（运行中顺延）→ 备份部署，保留最近 3 份备份

## v9.37（2026-12-03，十轮审查收口）
1. **`--check` 补 `NG_LAT` / `NG_SPK` 写探针**：此前 `--check` 只打印延迟守卫的旋钮值，从不核对这两个 streak 文件能否写入。两种失败都看不到：tmpfs 满（ENOSPC）时 rc=1 且无 stderr；只读挂载或路径被目录占位（EISDIR）时虽有 stderr，但 cron 把 stderr 丢弃。两者都导致连续计数永远攒不满、守卫静默失效，而 `--check` 仍报 `ok`。现输出 `check_lat_file=` / `check_spk_file=`，形制同 state(F74) / log(F60)：唯一 scratch 名 + 写后读回 + 立即删除，**绝不创建真实文件**。
2. **`lat_write` 加读回校验**：写后读回比对，不一致时每轮只记一条 `ERR ... cause=LAT_WRITE_FAIL`（对照 `save_state` 的 F74/F74b）。此前那一行 `printf > file 2>/dev/null` 既不看 rc 也不比对内容，ENOSPC 下连 stderr 都没有，等于写失败完全无痕。读回是唯一能同时覆盖 ENOSPC 与 EISDIR 的判据。写改用 `( ... ) 2>/dev/null` 子 shell 形式，顺带屏蔽 EISDIR 时 shell 自身的 `can't create ...` 诊断（v9.36 的裸写法会把它打印到 stderr，本次实测确认）。
3. **早期 EXIT trap 补 `ng_rm_tmp`**：早期 EXIT arm 此前只做 `rmdir` 释放锁，不清理 `/tmp/ng9_*` 草稿；INT/TERM/HUP arm 自 F53b 起已清理。flock 打开窗口内死亡或 S2 早期退出会留下草稿至重启（tmpfs）。
4. **`on_exit` 信号屏蔽前移到入口**：`trap '' INT TERM HUP` 从函数尾部移到 `OE_RUN=1` 之后。原先第二信号在 ~13s 恢复窗口内仍会被信号 arm 捕获、排队，再经 EXIT arm 重入 `on_exit` 走 `exit` 截断恢复；现在第二信号被忽略，恢复能完成。
5. **版本号单一来源**：删掉 `NG_VERSION=v9.36` 硬写，改为从文件头 `nodeguard.sh vX.Y` 自解析（与 selfupdate 的 `ver_of` 同一管道），头注释成为唯一真源；解析失败显式打印 `v0-unparsed` 而不是猜版本。
6. **`spk_write` 同步改子 shell 形式**：与 `lat_write` 对齐，屏蔽 EISDIR 时的 shell 诊断。`spk_write` 本身仍是 fire-and-forget（SPK 路径的死活由 `--check` 的 `check_spk_file=` 报告），这里只消除 stderr 噪音。

## v9（v9.0–v9.36 按主题归并）
v8 → v9 的修复群（F43–F81，约 38 项）未逐版留档，按主题归并如下。逐条依据见脚本头 `# v9.36 changes:` 起的 F 系列注释。

- **clamp 体系**：`nn()` 去前导零、`nr <var> <maxlen> <def>` 长窗兜底（19 位上限）。所有参与 `$(( ))` 或除法的旋钮都过一遍——`TRY204`、`LOSS_MAX`、`EMA_A/CAP/SPIKE/UNSTICK`、latency 各旋钮；`TRY204` 还是除数，另有 `>=1` 下限。
- **latency guard（v9.36，默认关）**："健康但慢"的节点也能触发竞速。**必须 `NG_LAT_GUARD=1` 才生效**，不写则与 v9.35 行为一致。旋钮：`NG_LAT_MS_MAX`（默认 300ms）、`NG_LAT_ROUNDS`（默认 2，连续慢轮数）、`NG_LAT_COOLDOWN`（默认 1800s，触发后冷却）、`NG_LAT`（默认 `/var/run/nodeguard.lat`，存 `STREAK:TS`，tmpfs + 消费式读取）。取不到当前节点延迟时视为 UNKNOWN，清零 streak 且不触发。
- **`--check` 自检体系**：只读合同——不碰锁、不碰 state、不碰 log、不碰策略组。覆盖 API 可达 / 组类型必须 Selector / 当前选择可读 / state 文件形状与可写 / log 可写 / 主锁形状与父目录 / subheal 锁形状与回收预算 / latency 旋钮；v9.37 起再加 `NG_LAT` / `NG_SPK` 写探针。
- **锁机制**：`mkdir` 空目录做单实例锁，回收走 `ng_drop_lock`（目录用 `rmdir`、文件/链接用 `rm -f`，不用 `rm -rf`），回收阈值由竞速上限派生；selfupdate 与本脚本共用同一 `flock` 域（`NG_FLOCK`）。
- **订阅自愈（subheal）**：按 boot 顺序兜底修复订阅文件，`NG_SUBHEAL_LOCK` 回收阈值必须大于拉取预算（默认 1260s vs 974s，余 286s），`--check` 把两个数打印在同一行。
- **state**：固定 4 行（版本线 + `LEDGER=` + `RTS_LOG=` + `PREV_BPS=`），写临时文件 → 读回校验 → `mv` 落盘（F74）。
- **诊断开关（默认全关，平时不用开）**：`NG_DRY_RUN`（试运行）、`NG_TIMING`（分阶段耗时）、`NG_EGRESS` + `NG_TRACE_URL`（出口 trace）、`NG_CHECK_DEEP`（深探针）。

## v8.1（2026-11-21，第3轮代码审查后小修）
1. **E4 修复**：状态文件非法值（如 `v8:xyz`）会让防抖算术乱算，v8.1 加 `case "$FAIL_N" in ''|*[!0-9]*) FAIL_N=0 ;; esac` 容错归零
2. **selfupdate 加护锁**：selfupdate.sh 部署前抢 nodeguard 单实例锁，nodeguard 运行中（尤其竞速中段）则顺延到明天，解决 05:10 cron 同刻碰撞可能覆写运行中脚本的风险；selfupdate.sh 首次入仓（此前仅存于路由器本地）

## selfupdate v3（2026-11-21，仓库文件三轮审查）
- **版本哨兵**：拉取内容的 `nodeguard.sh vX` 主版本号低于本地版则拒部署（防 CDN 过期缓存回滚线上；实测证明 v2 无此护栏时 v7 权重内容会把 v8.1 回滚）

## flclash-script.js v1.1（2026-11-21，仓库文件三轮审查）
- **缓存互覆修复**：`mrs()` 缓存路径按 behavior 加 `_ip` 后缀，修 geoip/geosite 同名 .mrs 四对碰撞（private/telegram/netflix/cn）；EXCLUDE 补 `剩余|重置` 与 nikki 对齐；Prime Video 统一 🎥；DNS 监听 127.0.0.1；注释计数修正（25 规则集/26 策略组）

## v8（2026-11-21，外部AI评审实测验证后发布）
1. **429 免疫**：Google 429 是限流非污染，不再误触发竞速（旧版 ` [45]` 匹配会误判）
2. **awk 候选解析**：按最后一个冒号分割，节点名含冒号不再碎裂（D5）
3. **排序修复**：busybox `sort -t: -k2 -n` 实测失效（候选顺序随机），改 awk 取末段数值 + `sort -n`
4. **计费节点过滤**：候选排除 倍率/勿跑大流量/过期/失联 节点（旧版会把 5 倍率警示节点送进竞速名单且当选后全家按 5 倍计费）
5. **竞速提速**：TOP_PICK 5→3、测速 6s→4s、204 3s→2s、切换后立即回读，实测全程 90s→25s
6. **状态重启保留**：/root/.nodeguard.state（/tmp 重启丢失问题，D6）
7. 保留 v7 全部机制：Google 三态检测(浏览器UA)/分级触发/池内最快当选+15%平局容差/单实例锁/回读确认/全灭回退

## v7
Google 防污染（浏览器 UA 三态检测）+ 分级触发（重度当轮竞速/轻度2轮防抖）+ 竞速池内最快当选（废除前3保位）+ 平局容差 + 状态文件 v7:N + awk urlencode（修 busybox 无 od）

## v6 及更早
见 git history。
