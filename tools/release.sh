#!/usr/bin/env bash
# ============================================================
#  ARTNH · 一键发布脚本  tools/release.sh
# ------------------------------------------------------------
#  用法（在项目根目录执行）：
#    bash tools/release.sh "新增〈xxx〉文章"
#    bash tools/release.sh "调整首页卡片间距" -t feat -s site
#    bash tools/release.sh "先看看它会做什么" --dry-run
#
#  它做五件事：
#    1) 自检   —— 扫描将要提交的文件里有没有 token / 密码 / 本机绝对路径
#    2) 版本号 —— 按改动自动 bump posts.js / theme.css / favicon.svg 的 ?v=
#    3) 提交   —— 按项目命名规则生成 [type(scope): 描述 (时间戳)]
#    4) 推送   —— git push；失败自动切 HTTP/1.1 重试；再失败走 GitHub API
#    5) 验证   —— 轮询线上，确认 Vercel 真的把新版本发布出去了
#
#  可选参数：
#    -t, --type <t>     提交类型，默认 feat
#    -s, --scope <s>    提交范围，默认 site
#    -y, --yes          跳过确认直接发
#        --dry-run      只演练：照常自检、照常算版本号，但不提交不推送
#        --no-verify    跳过线上验证（网络不好时用）
#    -h, --help         看帮助
#
#  环境变量：
#    GH_TOKEN           可选。git push 彻底不通时的 GitHub API 兜底通道
# ============================================================

set -uo pipefail

# ---------- 常量 ----------
REPO="ArtNh/artnh.cn"
SITE="https://artnh.cn"
BRANCH="main"
C_RESET=$'\033[0m'; C_DIM=$'\033[2m'; C_RED=$'\033[31m'
C_GRN=$'\033[32m'; C_YEL=$'\033[33m'; C_BLU=$'\033[34m'; C_BLD=$'\033[1m'

say()  { printf '%s\n' "$*"; }
ok()   { printf '%s✔%s %s\n' "$C_GRN" "$C_RESET" "$*"; }
warn() { printf '%s!%s %s\n' "$C_YEL" "$C_RESET" "$*"; }
die()  { printf '%s✘%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; exit 1; }
step() { printf '\n%s▸ %s%s\n' "$C_BLU$C_BLD" "$*" "$C_RESET"; }

usage() {
  awk 'NR>1 && /^# ={10,}/ { c++; if (c==2) exit; next }
       c>=1 { sub(/^# ?/,""); print }' "$0"
}

# ---------- 参数 ----------
MSG=""; TYPE="feat"; SCOPE="site"; DRY=0; YES=0; VERIFY=1
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run)     DRY=1; shift ;;
    -y|--yes)      YES=1; shift ;;
    --no-verify)   VERIFY=0; shift ;;
    -t|--type)     TYPE="${2:-}"; shift 2 ;;
    -t*)           TYPE="${1#-t}"; shift ;;
    --type=*)      TYPE="${1#*=}"; shift ;;
    -s|--scope)    SCOPE="${2:-}"; shift 2 ;;
    -s*)           SCOPE="${1#-s}"; shift ;;
    --scope=*)     SCOPE="${1#*=}"; shift ;;
    -h|--help)     usage; exit 0 ;;
    -*)            die "不认识的参数：$1（用 --help 看用法）" ;;
    *)             MSG="$1"; shift ;;
  esac
done
[ -n "$MSG" ] || die "缺少提交描述。例：bash tools/release.sh \"新增〈xxx〉文章\""

# ---------- 0. 环境检查 ----------
step "环境检查"
ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || die "当前目录不在 git 仓库里"
cd "$ROOT" || die "进不去项目根目录"
[ -f index.html ] && [ -f posts.js ] || die "这里不像 artnh.cn 项目根目录"
CUR_BRANCH=$(git rev-parse --abbrev-ref HEAD)
[ "$CUR_BRANCH" = "$BRANCH" ] || die "当前在 $CUR_BRANCH 分支，发布必须在 $BRANCH"
git remote get-url origin >/dev/null 2>&1 || die "没有配置 origin 远端"
command -v python >/dev/null 2>&1 || die "找不到 python，版本号自动递增需要它"
ok "项目根 $ROOT ／ 分支 $CUR_BRANCH"

# 远程是否领先（避免 non-fast-forward）
if git fetch origin "$BRANCH" --quiet 2>/dev/null; then
  BEHIND=$(git rev-list --count "HEAD..origin/$BRANCH" 2>/dev/null || echo 0)
  [ "${BEHIND:-0}" -gt 0 ] && warn "远程比你多 $BEHIND 个提交，建议先执行：git pull --rebase origin $BRANCH"
  ok "远程状态已同步"
else
  warn "git fetch 没连上（代理问题？），推送阶段会自动重试其它通道"
fi

# ---------- 1. 敏感信息自检 ----------
step "1/5 敏感信息自检"

PATTERNS=(
  'ghp_[A-Za-z0-9]{20,}'
  'github_pat_[A-Za-z0-9_]{20,}'
  '-----BEGIN [A-Z ]*PRIVATE KEY-----'
  'AKIA[0-9A-Z]{16}'
  'sk-[A-Za-z0-9]{20,}'
  'xox[baprs]-[A-Za-z0-9-]{10,}'
  '(password|passwd|secret|api[_-]?key|access[_-]?token)[[:space:]]*[:=][[:space:]]*["'"'"'][^"'"'"']{8,}["'"'"']'
)
# 本机真实绝对路径（历史归档里的 C:/Users/AAA、d:\ZZZ 是占位符，不算泄漏）
PATTERNS+=('[A-Za-z]:[\\/]+Users[\\/]+Administrator([\\/]|$)')
PATTERNS+=('[A-Za-z]:[\\/]+Administrator[\\/]')

HITS=0
while IFS= read -r f; do
  [ -f "$f" ] || continue
  case "$f" in tools/release.sh|tools/release.cmd) continue ;; esac
  grep -Iq . "$f" 2>/dev/null || continue          # 跳过二进制
  for p in "${PATTERNS[@]}"; do
    if grep -qE "$p" "$f" 2>/dev/null; then
      warn "命中：$f"
      HITS=$((HITS+1))
      break
    fi
  done
done < <(git ls-files -co --exclude-standard)

if [ "$HITS" -gt 0 ]; then
  die "共 $HITS 个文件疑似含敏感信息，已中止发布。请先清理，或用 --dry-run 复查。"
fi
ok "无 token / 密码 / 本机绝对路径泄漏"

# ---------- 2. 自动 bump 版本号 ----------
step "2/5 缓存版本号自动递增"

CHANGED_LIST=$(git status --porcelain | sed 's/^...//' | tr -d '"')
has_changed() { printf '%s\n' "$CHANGED_LIST" | grep -qxF "$1"; }

bump_one() {
  local asset="$1" mode="$2" cur new
  cur=$(grep -hoE "${asset//./\\.}\\?v=[A-Za-z0-9]+" index.html archive.html 2>/dev/null | head -1 | sed 's/.*?v=//')
  [ -z "$cur" ] && { warn "index.html / archive.html 里没找到 $asset 的 ?v=，跳过"; return 0; }
  new=$(python -c "
import datetime,re,sys
cur,mode=sys.argv[1],sys.argv[2]
today=datetime.date.today().strftime('%Y%m%d')
if mode=='int':
    print(int(cur)+1 if cur.isdigit() else 1)
else:
    m=re.match(r'^(\d{8})([a-z]*)\$',cur)
    if m and m.group(1)==today:
        t=m.group(2) or 'a'
        print(today+t[:-1]+chr(ord(t[-1])+1) if t[-1]<'z' else today+t+'a')
    else:
        print(today+'a')
" "$cur" "$mode") || { warn "$asset 版本号计算失败，跳过"; return 0; }
  if [ "$DRY" -eq 1 ]; then
    say "  ${C_DIM}[演练] $asset?v=$cur → $new（index.html + archive.html，未写入）${C_RESET}"
    return 0
  fi
  python - "$asset" "$new" <<'PY' >/dev/null
import re,sys,os
asset,new=sys.argv[1],sys.argv[2]
pat=re.escape(asset)+r'\?v=[A-Za-z0-9]+'
for p in ('index.html','archive.html'):
    if not os.path.exists(p): continue
    s=open(p,encoding='utf-8',newline='').read()
    s2=re.sub(pat,asset+'?v='+new,s)
    if s2!=s: open(p,'w',encoding='utf-8',newline='').write(s2)
PY
  ok "$asset?v=$cur → $new（index.html / archive.html 已同步）"
}

BUMPED=0
if has_changed posts.js;   then bump_one posts.js   date; BUMPED=1; fi
if has_changed theme.css;  then bump_one theme.css  date; BUMPED=1; fi
if has_changed favicon.svg; then bump_one favicon.svg int; BUMPED=1; fi
[ "$BUMPED" -eq 0 ] && say "  ${C_DIM}本次改动不涉及需要换缓存指纹的资源${C_RESET}"

# ---------- 3. 提交 ----------
step "3/5 生成提交"
TS=$(date "+%Y-%m-%d %H:%M:%S")
COMMIT_MSG="[${TYPE}(${SCOPE}): ${MSG} (${TS})]"

if [ -z "$(git status --porcelain)" ]; then
  ok "工作区干净，没有东西要发布"
  exit 0
fi

say "  提交信息：${C_BLD}${COMMIT_MSG}${C_RESET}"
say "  改动文件："
git status --porcelain | sed 's/^/    /'

if [ "$DRY" -eq 1 ]; then
  say ""
  ok "演练结束（--dry-run）：上面就是它会提交和推送的内容，实际什么都没动"
  exit 0
fi

if [ "$YES" -eq 0 ]; then
  printf '\n  确认发布到 %s ？ [y/N] ' "$SITE"
  read -r ans
  case "$ans" in y|Y|yes|YES) ;; *) die "已取消" ;; esac
fi

git add -A || die "git add 失败"
git commit -q -m "$COMMIT_MSG" || die "git commit 失败"
ok "已提交 $(git rev-parse --short HEAD)"

# ---------- 4. 推送（三通道） ----------
step "4/5 推送到 GitHub"
PUSH_LOG=$(mktemp 2>/dev/null || echo "/tmp/artnh_push.log")

if git push origin "$BRANCH" >"$PUSH_LOG" 2>&1; then
  ok "通道一 git push 成功"
else
  warn "通道一失败，错误摘要："
  grep -iE 'error|fatal|rejected|502|eof|RPC failed' "$PUSH_LOG" | head -5 | sed 's/^/    /'

  if grep -qiE 'non-fast-forward|rejected|fetch first' "$PUSH_LOG"; then
    die "远程有新提交。先跑：git pull --rebase origin $BRANCH 再重新发布"
  fi

  say "  → 通道二：切 HTTP/1.1 + OpenSSL 重试"
  if git -c http.version=HTTP/1.1 -c http.sslBackend=openssl push origin "$BRANCH" >"$PUSH_LOG" 2>&1; then
    ok "通道二成功"
  elif [ -n "${GH_TOKEN:-}" ]; then
    say "  → 通道三：GitHub Git Data API（分包上传，绕开大 POST）"
    B="https://api.github.com/repos/$REPO"
    AUTH=(-H "Authorization: Bearer $GH_TOKEN" -H "Accept: application/vnd.github+json")
    jget() { python -c "import sys,json;d=json.load(sys.stdin);print(eval('d'+sys.argv[1]))" "$1"; }

    HEAD_SHA=$(curl -s -m 20 "${AUTH[@]}" "$B/git/ref/heads/$BRANCH" | jget "['object']['sha']")
    [ -n "$HEAD_SHA" ] || die "API 通道也连不上（拿不到远程 HEAD）"
    BASE_TREE=$(curl -s -m 20 "${AUTH[@]}" "$B/git/commits/$HEAD_SHA" | jget "['tree']['sha']")
    [ -n "$BASE_TREE" ] || die "API 通道拿不到 base tree"

    ENTRIES=""; API_FAIL=0
    while read -r st path; do
      [ -z "${path:-}" ] && continue
      if [ "$st" = "D" ]; then
        warn "API 通道不支持删除文件（$path），请改用 SSH 或网页端"
        API_FAIL=1; break
      fi
      BLOB=$(python -c "
import json,sys
p=sys.argv[1]
print(json.dumps({'content':open(p,encoding='utf-8',errors='surrogateescape').read(),'encoding':'utf-8'}))
" "$path" | curl -s -m 30 -X POST "${AUTH[@]}" "$B/git/blobs" -d @- | jget "['sha']")
      [ -n "$BLOB" ] || { API_FAIL=1; break; }
      ENTRIES="${ENTRIES}{\"path\":\"$path\",\"mode\":\"100644\",\"type\":\"blob\",\"sha\":\"$BLOB\"},"
    done < <(git diff --name-status "HEAD~1" "HEAD")

    if [ "$API_FAIL" -eq 0 ] && [ -n "$ENTRIES" ]; then
      ENTRIES="${ENTRIES%,}"
      TREE_SHA=$(curl -s -m 30 -X POST "${AUTH[@]}" "$B/git/trees" \
        -d "{\"base_tree\":\"$BASE_TREE\",\"tree\":[$ENTRIES]}" | jget "['sha']")
      MSG_JSON=$(printf '%s' "$COMMIT_MSG" | python -c "import sys,json;print(json.dumps(sys.stdin.read()))")
      NEW_COMMIT=$(curl -s -m 30 -X POST "${AUTH[@]}" "$B/git/commits" \
        -d "{\"message\":$MSG_JSON,\"tree\":\"$TREE_SHA\",\"parents\":[\"$HEAD_SHA\"]}" | jget "['sha']")
      PATCHED=$(curl -s -m 30 -X PATCH "${AUTH[@]}" "$B/git/refs/heads/$BRANCH" \
        -d "{\"sha\":\"$NEW_COMMIT\",\"force\":false}" | jget "['object']['sha']")
      if [ "$PATCHED" = "$NEW_COMMIT" ]; then
        ok "通道三成功（commit ${NEW_COMMIT:0:7}）"
        git fetch origin "$BRANCH" --quiet && git reset --soft "origin/$BRANCH"
        ok "本地已与远程对齐"
      else
        die "API 通道提交失败，请打开 PUSH_GUIDE.md 按手册手动处理"
      fi
    else
      die "API 通道准备失败，请打开 PUSH_GUIDE.md 按手册手动处理"
    fi
  else
    say ""
    warn "三条通道都不通。可选："
    say "    1) 设置 GH_TOKEN 环境变量后重跑（走 API 分包上传）"
    say "    2) 用 SSH 远端：git remote set-url origin git@github.com:$REPO.git 再推"
    say "    3) 打开 PUSH_GUIDE.md 第八节手动处理"
    die "推送未完成（本地提交 $COMMIT_MSG 已保留，解决网络后直接 git push origin $BRANCH）"
  fi
fi
rm -f "$PUSH_LOG" 2>/dev/null

# ---------- 5. 线上验证 ----------
if [ "$VERIFY" -eq 0 ]; then
  warn "已按 --no-verify 跳过线上验证"
  exit 0
fi

step "5/5 等 Vercel 发布并验证线上"
LOCAL_VER=$(grep -oE 'posts.js\?v=[A-Za-z0-9]+' index.html | head -1)
say "  本地标记：$LOCAL_VER（Vercel 构建通常 30~60 秒）"

DONE=0
for i in $(seq 1 24); do
  sleep 5
  REMOTE=$(curl -s -m 10 "$SITE/?cb=$(date +%s)-$i" | grep -oE 'posts.js\?v=[A-Za-z0-9]+' | head -1)
  if [ "$REMOTE" = "$LOCAL_VER" ]; then
    DONE=1; break
  fi
  printf '  %s·%s 第 %s 次检查：线上还是 %s\n' "$C_DIM" "$C_RESET" "$i" "${REMOTE:-（无响应）}"
done

if [ "$DONE" -eq 1 ]; then
  say ""
  ok "线上已生效 → $SITE"
  say "  ${C_DIM}打开 $SITE/#wander 还能顺便看看门扉彩蛋有没有一起来${C_RESET}"
else
  warn "等了约 2 分钟线上还是旧版本。可能原因："
  say "    · Vercel 构建失败 → 打开 vercel.com 看 Deployments 红色那条的日志"
  say "    · Cloudflare 缓存没刷 → Cloudflare 面板 Purge Everything"
  say "    · 只是慢 → 过 2 分钟再刷新 $SITE"
fi
