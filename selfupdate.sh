#!/bin/sh
# selfupdate.sh v4 - nodeguard.sh 每日自动同步（方案A：GitHub 为唯一权威源）
# 逻辑：从 GitHub raw 拉最新 nodeguard.sh → md5 对比 → 不同才覆盖（先备份旧版）
# 安全性：语法校验失败不部署；拉取失败保持原状；备份保留最近 3 份；
#         部署前抢 nodeguard 单实例锁，nodeguard 运行中则顺延（防 05:10 同刻碰撞覆写运行中脚本）；
#         v4 版本哨兵：按完整点分版本号（如 9.31 / 9.29）比较，低于本地版一律拒部署。
#         （v3 只比主版本号 nodeguard.sh v[0-9]*，9.29 与 9.31 都得 9，
#          "[ 9 -lt 9 ]" 恒假，所有同主版本降级被放行；
#          2026-11-30 实测事故：05:10 把线上 v9.31 覆盖回 v9.29，跑了 47 轮旧版。
#          旧 v3 唯一"生效"过的一次是 v7 vs v8.1，主版本不同才拦住。）
#         v4 日志：LOG 从 /tmp（tmpfs，重启即失）迁到 /root，持久可查；
#         v4 复核：覆盖后再比一次 md5，不符立即回滚。
# cron: 每日 05:10（错开 4:00 nikki 重启与 5 分钟一轮的 nodeguard 整点检查）
#
# 测试用 env 覆盖（生产不设，走默认）：
#   SU_RAW_URL SU_JS_URL SU_TARGET SU_LOG SU_TMP SU_BAK_PREFIX SU_LOCK
# 这样矩阵测试可以用 file:// 指向本地夹具，不碰网络与生产文件。

RAW_URL="${SU_RAW_URL:-https://raw.githubusercontent.com/scud3g/clash-config/main/nodeguard.sh}"
JS_URL="${SU_JS_URL:-https://cdn.jsdelivr.net/gh/scud3g/clash-config@main/nodeguard.sh}"
TARGET="${SU_TARGET:-/root/nodeguard.sh}"
LOG="${SU_LOG:-/root/selfupdate.log}"
TMP="${SU_TMP:-/tmp/nodeguard.new}"
BAK_PREFIX="${SU_BAK_PREFIX:-/root/nodeguard.sh.bak}"
LOCK="${SU_LOCK:-/tmp/nodeguard.single}"

log() { echo "$(date '+%m-%d %H:%M:%S') $1" >> "$LOG"; }
[ -f "$LOG" ] && [ "$(wc -c < "$LOG")" -gt 51200 ] && tail -50 "$LOG" > "$LOG.new" && mv "$LOG.new" "$LOG"

# 依次尝试 raw 直连 / jsDelivr，任一成功即用
curl -fsSL -m 30 "$RAW_URL" -o "$TMP" 2>/dev/null || curl -fsSL -m 30 "$JS_URL" -o "$TMP" 2>/dev/null || {
  log "SKIP 拉取失败(双通道)，保持现版本"
  exit 0
}

# 内容基本校验：文件头必须是 nodeguard 脚本（防止误拉 404 页面）
head -3 "$TMP" | grep -q "nodeguard.sh" || { log "SKIP 拉取内容异常(非脚本)，保持现版本"; rm -f "$TMP"; exit 0; }
# 语法校验
sh -n "$TMP" 2>/dev/null || { log "SKIP 语法校验失败，保持现版本"; rm -f "$TMP"; exit 0; }

NEW_MD5=$(md5sum "$TMP" | cut -d' ' -f1)
OLD_MD5=$(md5sum "$TARGET" 2>/dev/null | cut -d' ' -f1)
[ "$NEW_MD5" = "$OLD_MD5" ] && exit 0   # 无变化，静默退出（不记日志防噪音）

# ---- v4 版本哨兵：按完整点分版本号比较，只允许升级/同级补丁，拒绝回退 ----
# 从文件头提取 "nodeguard.sh vX.Y[.Z]"，逐段数值比较（缺段补 0）。
# 例：9.31 > 9.29 > 9.5 > 9.0；10.0 > 9.31。字符串比较会错（"9.5" > "9.31"），必须数值比。
ver_of() { head -5 "$1" 2>/dev/null | grep -o 'nodeguard\.sh v[0-9][0-9.]*' | head -1 | sed 's/.*v//'; }
# vlt A B → 打印 1 表示 A<B，0 表示 A>=B
vlt() {
  awk -v a="$1" -v b="$2" 'BEGIN{
    n=split(a,x,"."); m=split(b,y,".");
    k=(n>m)?n:m;
    for(i=1;i<=k;i++){
      p=(i<=n)?x[i]+0:0; q=(i<=m)?y[i]+0:0;
      if(p<q){print 1; exit}
      if(p>q){print 0; exit}
    }
    print 0
  }'
}
NEW_V=$(ver_of "$TMP")
OLD_V=$(ver_of "$TARGET")

if [ -z "$NEW_V" ]; then
  # 拉到的内容无法解析版本号：无法判断是升级还是回退，按最保守处理，不部署
  log "SKIP 无法解析拉取内容版本号，保持现版本"
  rm -f "$TMP"
  exit 0
fi
if [ -n "$OLD_V" ] && [ "$(vlt "$NEW_V" "$OLD_V")" = "1" ]; then
  log "SKIP 拉取内容为旧版v$NEW_V（本地v$OLD_V），拒回滚"
  rm -f "$TMP"
  exit 0
fi

# ---- 部署前护栏：抢 nodeguard 单实例锁 ----
# nodeguard 正在运行（尤其竞速中段）时，其 flock 持有 /tmp/nodeguard.single；
# selfupdate 抢不到锁则顺延到明天（每日低频任务无急迫性），绝不覆写运行中的脚本。
# 抢到锁后持锁完成 cp：碰撞窗口内新启动的 nodeguard 抢锁失败自动 SKIP，下一轮 05:15 起跑新版。
exec 8>"$LOCK"
if ! flock -n 8; then
  log "SKIP nodeguard 正在运行，顺延本次更新"
  exit 0
fi

# 部署：备份→覆盖→赋权→复核 md5（不符或失败自动回滚）
# v4 备份名用秒级：v3 只到分钟，同一分钟内连续部署会撞名覆盖掉旧版备份，
# "保留最近 3 份"随之失效，实测 5 次连发只剩 1 份。
BAK="$BAK_PREFIX.$(date '+%Y%m%d_%H%M%S')"
cp "$TARGET" "$BAK" || { log "ERR 备份失败，放弃更新"; rm -f "$TMP"; exit 1; }
# 备份本身也要验：备份写坏了，后面任何回滚都会拿坏文件把线上彻底弄死。
BAK_MD5=$(md5sum "$BAK" | cut -d' ' -f1)
if [ "$BAK_MD5" != "$OLD_MD5" ]; then
  log "ERR 备份 md5 不符 ($BAK_MD5 != $OLD_MD5)，放弃更新(线上未动)"
  rm -f "$TMP" "$BAK"
  exit 1
fi

# 回滚一律走这个函数：回滚后必须验回旧 md5，验不过就大声报 ERR 留证，
# 不能像 v3 那样默默 cp 一下就当恢复了（cp 能写坏第一次，就能写坏第二次）。
rollback() {
  cp "$BAK" "$TARGET"
  chmod +x "$TARGET" 2>/dev/null
  RB_MD5=$(md5sum "$TARGET" | cut -d' ' -f1)
  if [ "$RB_MD5" != "$OLD_MD5" ]; then
    log "ERR 回滚失败！线上 md5=$RB_MD5 应为 $OLD_MD5，请手工执行: cp $BAK $TARGET"
    return 1
  fi
  log "ROLLBACK 已恢复到旧版 v$OLD_V ($OLD_MD5)"
  return 0
}

if ! cp "$TMP" "$TARGET" || ! chmod +x "$TARGET"; then
  log "ERR 覆盖失败"
  rollback
  rm -f "$TMP"
  exit 1
fi
# v4 复核：覆盖后必须等于预期 md5，否则说明写入不完整，立刻回滚
GOT_MD5=$(md5sum "$TARGET" | cut -d' ' -f1)
if [ "$GOT_MD5" != "$NEW_MD5" ]; then
  log "ERR 覆盖后 md5 不符 ($GOT_MD5 != $NEW_MD5)"
  rollback
  rm -f "$TMP"
  exit 1
fi
log "UPD nodeguard.sh 已更新 (v$OLD_V -> v$NEW_V, $OLD_MD5 -> $NEW_MD5)，备份 $BAK"

# 保留最近 3 份备份
ls -1t "$BAK_PREFIX".* 2>/dev/null | tail -n +4 | while read f; do rm -f "$f"; done
