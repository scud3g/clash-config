#!/bin/sh
# selfupdate.sh v5 - nodeguard.sh 每日自动同步（方案A：GitHub 为唯一权威源）
# 逻辑：从 GitHub raw 拉最新 nodeguard.sh → md5 对比 → 不同才覆盖（先备份旧版）
# 安全性：语法校验失败不部署；拉取失败保持原状；备份保留最近 3 份；
#         部署前抢 nodeguard 单实例锁，nodeguard 运行中则顺延（防 05:10 同刻碰撞覆写运行中脚本）；
#         v4 版本哨兵：按完整点分版本号（如 9.31 / 9.29）比较，低于本地版一律拒部署。
#         （v3 只比主版本号 nodeguard.sh v[0-9]*，9.29 与 9.31 都得 9，
#          "[ 9 -lt 9 ]" 恒假，所有同主版本降级被放行；
#          2026-11-30 实测事故：05:10 把线上 v9.31 覆盖回 v9.29，跑了 16 轮旧版
#          （nodeguard.log 实证：05:15 起 RUN v9.29，至 06:30 止共 16 次，06:35 恢复 v9.31）。
#          旧 v3 唯一"生效"过的一次是 v7 vs v8.1，主版本不同才拦住。）
#         v4 日志：LOG 从 /tmp（tmpfs，重启即失）迁到 /root，持久可查；
#         v4 复核：覆盖后再比一次 md5，不符立即回滚。
# ------------------------------------------------------------
# v5 changes (five defects, all found by the round-8/9/10/11/12 self-audit on the
# router with sandboxed file:// fixtures; production was NOT touched).
# Every one of them was reproduced first and then re-proved at CODE level, so a
# test artefact could not be mistaken for a defect. (One of the tests itself DID
# lie first - r12e reported 16/16 over a parsing bug it shared with the code; see
# SU5. r12f now runs the broken parsing on the same fixtures and requires it to
# fail, so a blind harness cannot report green.)
#
#  SU1 THE TEMPORARY DOWNLOAD WAS NEVER REMOVED ON SUCCESS.
#      `rm -f "$TMP"` sat on every FAILURE branch only (lines 37/39/68/73/91/
#      96/117/125) and the success path ended at the UPD log with no cleanup,
#      so each real deploy left the full download behind. Measured on the LIVE
#      router: /tmp/nodeguard.new, 240212 bytes (exactly one nodeguard), mtime of
#      the last deploy, no process holding it - tmpfs, so it silently eats RAM
#      until the next reboot. Fix: one cleanup trap on EXIT instead of nine
#      hand-placed copies, so every path (including the ones nobody remembers)
#      is covered by construction.
#
#  SU2 THE BACKUP NAME COLLIDED INSIDE ONE SECOND, DESTROYING THE RETENTION.
#      BAK was "$BAK_PREFIX.$(date '+%Y%m%d_%H%M%S')" - second resolution and
#      nothing else. Measured (r9c, six strictly-increasing deploys, no sleep):
#      six UPD lines all naming ONE path, one file on disk, holding v9.15 - the
#      middle state, not the version any of them replaced. The "keep last 3"
#      loop then has nothing to keep. Consequence is not cosmetic: a rollback
#      after a bad deploy would restore the WRONG version. Fix: keep the
#      readable timestamp and append a second granularity that cannot repeat
#      inside one process - the caller PID plus a monotonic counter.
#
#  SU3 exec 8>"$LOCK" WAS UNGUARDED, SO A BAD LOCK PATH KILLED THE RUN SILENTLY.
#      busybox ash makes a failed exec redirect fatal to the shell. Measured
#      (r9c, isolated log): SU_LOCK under a nonexistent parent -> rc=1, stderr
#      one line, LOG EMPTY; SU_LOCK naming a directory -> same. cron discards
#      stderr, so the daily sync simply stopped happening with no record
#      anywhere. The target was never touched (that part was already safe), but
#      "impossible to notice" is the same silent-permanent-failure shape as
#      F58/F62/F63 in nodeguard. Fix: probe the path with a subshell redirect
#      first, so a failure is a normal branch that logs and exits, not a death.
#
#  SU4 THE VERSION GUARD WAS ASYMMETRIC: AN UNPARSEABLE *LOCAL* VERSION
#      BYPASSED IT ENTIRELY. NEW_V empty was refused conservatively, but the
#      comparison was `[ -n "$OLD_V" ] && [ "$(vlt ...)" = 1 ]`, so OLD_V empty
#      skipped the guard and went straight to the overwrite. Measured (r9 e2e
#      F1): target header corrupted + remote v9.29 -> DOWNGRADE WENT THROUGH,
#      log literally `(v -> v9.29)`. That is the exact failure shape of the
#      2026-11-30 incident, reachable again the day a header edit moves the
#      version line out of `head -5`. Fix: an unparseable local version is not
#      a licence to overwrite - refuse and say why, so the operator fixes the
#      header instead of silently getting yesterday's binary.
#      (A genuinely absent TARGET is a different case: there is no version to
#      lose, so first-install still proceeds. The two are now distinguished
#      instead of collapsing into the same empty string.)
#
#  SU5 RETENTION KEPT THE OLDEST BACKUPS, NOT THE NEWEST - THE OPPOSITE OF ITS JOB.
#      v4 ended with `ls -1t "$BAK_PREFIX".* | tail -n +4 | rm`. busybox ls -t
#      sorts by mtime with SECOND granularity, so backups written inside the same
#      second are all tied and it falls back to readdir order, oldest first.
#      Measured (r12, six same-second deploys over the real script): the sweep
#      KEPT v9.10/v9.11/v9.12 and DELETED v9.13/v9.14/v9.15 - precisely the three
#      a rollback would need. Worse than the collision SU2 fixed: SU2 lost
#      backups, this keeps the wrong ones.
#      Two further traps were measured while fixing it, both of which produced
#      a false green at first and are recorded here so they are not re-entered:
#        - busybox `sort -k` modifiers are broken (-k1,1r drops the r; -k2,2nr /
#          -k3n do not sort). The first fix draft used them: r12b = 8 FAIL.
#        - stripping the prefix from the BASENAME (${bn#"$BAK_PREFIX".}) never
#          matches when the prefix holds a path, so every key fell back to a
#          constant and the sort silently degraded to plain name order. r12e
#          passed 16/16 over that bug because its fixtures used equal-width PIDs;
#          r12f G1 uses PID 999 next to 300000 and exposed it (kept 999, deleted
#          300000). Strip basename(BAK_PREFIX) instead.
#      Fix shipped: build one fixed-width key line (timestamp, zero-padded PID,
#      zero-padded SEQ, path) and sort the whole line with plain `sort -r`.
#      Verified 20/20 by r12f (incl. the must-fail control) and 4/4 on the real
#      script by r12_rot.
# ------------------------------------------------------------------------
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

# SU1 (v5): ONE cleanup point. Before this, every failure branch removed the
# download by hand and the SUCCESS path did not, so /tmp/nodeguard.new
# (tmpfs, 240212 bytes = one whole nodeguard) was left behind after every real
# deploy - measured on the live router. A single EXIT trap covers every path,
# including the ones added later, instead of nine hand-placed copies that all
# have to be remembered. It runs after the deploy is finished, so removing the
# download cannot affect a copy that already happened.
trap 'rm -f "$TMP" 2>/dev/null' EXIT

# 依次尝试 raw 直连 / jsDelivr，任一成功即用
curl -fsSL -m 30 "$RAW_URL" -o "$TMP" 2>/dev/null || curl -fsSL -m 30 "$JS_URL" -o "$TMP" 2>/dev/null || {
  log "SKIP 拉取失败(双通道)，保持现版本"
  exit 0
}

# 内容基本校验：文件头必须是 nodeguard 脚本（防止误拉 404 页面）
head -3 "$TMP" | grep -q "nodeguard.sh" || { log "SKIP 拉取内容异常(非脚本)，保持现版本"; exit 0; }
# 语法校验
sh -n "$TMP" 2>/dev/null || { log "SKIP 语法校验失败，保持现版本"; exit 0; }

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
  exit 0
fi
# SU4 (v5): THE GUARD WAS ASYMMETRIC. NEW_V empty was refused, but the compare
# was guarded by `[ -n "$OLD_V" ]`, so an EMPTY OLD_V skipped the version check
# entirely and fell through to the overwrite. Measured (r9 F1): corrupt the
# target header, offer v9.29 over v9.31 -> deployed, log `(v -> v9.29)`. Same
# failure shape as the 2026-11-30 incident, and reachable again the day a
# header edit moves the version line out of `head -5`.
# Two genuinely different cases were collapsing into the same empty string:
#   (a) TARGET does not exist  -> first install, nothing to lose, proceed
#   (b) TARGET exists, version unparseable -> NO IDEA what we are replacing,
#       so refuse and say why. Overwriting on a guess is how you get a
#       silent downgrade.
if [ ! -f "$TARGET" ]; then
  # First install: there is no local version to compare against and nothing to
  # lose, so the guard must not block it (SU4d measured a v5 draft that decided
  # "proceed" here and then died at the backup step, because cp cannot copy a
  # file that is not there). The flag also tells the rollback arm that the way
  # back is "remove the target", not "restore a backup".
  FIRST_INSTALL=1
  : # first install: no local version to compare against, nothing to lose
elif [ -z "$OLD_V" ]; then
  log "SKIP 本地脚本 $TARGET 版本号无法解析，无法判断升降级，拒绝覆盖（请检查文件头是否含 nodeguard.sh vX.Y）"
  exit 0
elif [ "$(vlt "$NEW_V" "$OLD_V")" = "1" ]; then
  log "SKIP 拉取内容为旧版v$NEW_V（本地v$OLD_V），拒回滚"
  exit 0
fi

# ---- 部署前护栏：抢 nodeguard 单实例锁 ----
# nodeguard 正在运行（尤其竞速中段）时，其 flock 持有 /tmp/nodeguard.single；
# selfupdate 抢不到锁则顺延到明天（每日低频任务无急迫性），绝不覆写运行中的脚本。
# 抢到锁后持锁完成 cp：碰撞窗口内新启动的 nodeguard 抢锁失败自动 SKIP，下一轮 05:15 起跑新版。
# SU3 (v5): `exec 8>"$LOCK"` USED TO BE UNGUARDED. busybox ash makes a failed
# exec redirect fatal to the shell, so a bad LOCK path killed the run with one
# stderr line and an EMPTY log - and cron discards stderr, so the daily sync
# just stopped happening with no trace anywhere. Measured (r9c, isolated log):
#   SU_LOCK under a nonexistent parent -> rc=1, log 0 bytes
#   SU_LOCK naming a directory         -> rc=1, log 0 bytes
# A subshell probe turns that death into an ordinary branch: the failure can be
# logged and reported instead of vanishing. The target was never at risk either
# way (the overwrite comes later), so this is purely about not failing blind.
if ! ( : > "$LOCK" ) 2>/dev/null; then
  log "ERR 无法打开部署锁 $LOCK（父目录不存在/只读/已满，或该路径是目录），本次更新放弃，线上未动"
  exit 1
fi
exec 8>"$LOCK"
if ! flock -n 8; then
  log "SKIP nodeguard 正在运行，顺延本次更新"
  exit 0
fi

# 部署：备份→覆盖→赋权→复核 md5（不符或失败自动回滚）
# SU2 (v5): v4 moved the backup name from minute to SECOND resolution, which
# still collides: a deploy takes well under a second, so two runs in the same
# tick share a name. Measured (r9c, six strictly-increasing deploys, no sleep):
# six UPD lines, ONE path, one file on disk holding the middle version - so the
# "keep last 3" sweep has a single file to sweep, and a rollback after a bad
# deploy would restore the WRONG version. The timestamp is kept for humans; the
# uniqueness comes from the process ID plus a counter, neither of which can
# repeat inside one run.
BAK_SEQ=0
new_bak(){
  BAK_SEQ=$((BAK_SEQ + 1))
  echo "$BAK_PREFIX.$(date '+%Y%m%d_%H%M%S').$$.$BAK_SEQ"
}
if [ "${FIRST_INSTALL:-0}" = "1" ]; then
  # Nothing to back up on a first install. Skip the backup so the deploy can
  # proceed instead of dying in cp, and remember that rollback = remove target.
  BAK=""
else
  BAK=$(new_bak)
  # Collide-proof even against a leftover from an earlier run with the same PID:
  # never reuse a path that already exists.
  while [ -e "$BAK" ]; do BAK=$(new_bak); done
  cp "$TARGET" "$BAK" || { log "ERR 备份失败，放弃更新"; exit 1; }
  # 备份本身也要验：备份写坏了，后面任何回滚都会拿坏文件把线上彻底弄死。
  BAK_MD5=$(md5sum "$BAK" | cut -d' ' -f1)
  if [ "$BAK_MD5" != "$OLD_MD5" ]; then
    log "ERR 备份 md5 不符 ($BAK_MD5 != $OLD_MD5)，放弃更新(线上未动)"
    rm -f "$BAK"
    exit 1
  fi
fi

# 回滚一律走这个函数：回滚后必须验回旧 md5，验不过就大声报 ERR 留证，
# 不能像 v3 那样默默 cp 一下就当恢复了（cp 能写坏第一次，就能写坏第二次）。
rollback() {
  if [ "${FIRST_INSTALL:-0}" = "1" ]; then
    # No previous version existed: the only way back is to remove what we wrote.
    rm -f "$TARGET" 2>/dev/null
    [ -f "$TARGET" ] && { log "ERR 回滚失败！首次安装的 $TARGET 无法删除，请手工处理"; return 1; }
    log "ROLLBACK 首次安装失败，已移除不完整的 $TARGET"
    return 0
  fi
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
  exit 1
fi
# v4 复核：覆盖后必须等于预期 md5，否则说明写入不完整，立刻回滚
GOT_MD5=$(md5sum "$TARGET" | cut -d' ' -f1)
if [ "$GOT_MD5" != "$NEW_MD5" ]; then
  log "ERR 覆盖后 md5 不符 ($GOT_MD5 != $NEW_MD5)"
  rollback
  exit 1
fi
log "UPD nodeguard.sh 已更新 (v$OLD_V -> v$NEW_V, $OLD_MD5 -> $NEW_MD5)，备份 ${BAK:-无(首次安装)}"

# 保留最近 3 份备份 —— 实现与陷阱见文件头 SU5；此处只留要点。
# 名字格式：<bak_prefix>.<YYYYmmdd_HHMMSS>.<PID>.<SEQ>
#   旧式两段名（只有时间戳）没有 PID/SEQ，按最旧处理、优先清掉。
# 排序：整行 `sort -r`，键 = 时间戳 + 补零 PID + 补零 SEQ（降序 = 最新在前），
#       tail -n +4 丢掉前三，剩下的才是要删除的。
# 不用 `sort -k`（busybox 修饰符失效），也不用 `ls -t`（同秒无法排序）。
# 前缀剥离必须用 basename(BAK_PREFIX)：BAK_PREFIX 带目录，
# 拿完整路径去剥 basename 永远匹配不上，会让所有键退化成常量。
BPN=$(basename "$BAK_PREFIX")
ls -1 "$BAK_PREFIX".* 2>/dev/null | while read -r bf; do
  bn=$(basename "$bf")
  sfx=${bn#"$BPN".}
  bts=${sfx%%.*}
  brest=${sfx#*.}
  if [ "$brest" = "$sfx" ]; then
    bpid=0; bseq=0
  else
    bpid=${brest%%.*}; bseq=${brest##*.}
    [ "$bpid" = "$bseq" ] && bseq=0
  fi
  case "$bts"  in ''|*[!0-9_]*) bts=00000000_000000 ;; esac
  case "$bpid" in ''|*[!0-9]*) bpid=0 ;; esac
  case "$bseq" in ''|*[!0-9]*) bseq=0 ;; esac
  printf '%s\t%09d\t%09d\t%s\n' "$bts" "$bpid" "$bseq" "$bf"
done | sort -r | tail -n +4 | cut -f4 | while read -r bf; do
  rm -f "$bf"
done
