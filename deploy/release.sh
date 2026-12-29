#!/bin/bash
# 提交代码并推送。
#   bash deploy/release.sh
# qcc_core 公开以后：还会打标签，由 GitHub 编译 Windows 版并放到下载页。
# qcc_core 没有公开时：GitHub 取不到它，只推送代码；安装包在本机编译：
#   Mac      bash deploy/mac_release.sh
#   Windows  powershell -ExecutionPolicy Bypass -File deploy\windows_release.ps1
set -euo pipefail
cd "$(dirname "$0")/.."
die() { echo "错误：$*" >&2; exit 1; }
WEB=https://github.com/qccio
V=$(sed -n 's/^version: \([0-9.]*\).*/\1/p' pubspec.yaml); TAG=v$V
[ -n "$V" ] || die "读不到 pubspec.yaml 里的 version"
code() { curl -s -o /dev/null -w '%{http_code}' "$1" || true; }
CORE=0; [ "$(code "$WEB/qcc_core")" = 200 ] && CORE=1
[ $CORE = 0 ] || case "$(code "$WEB/qcc_term/releases/download/$TAG/Qcc_term-$V-windows-x64.zip")" in 2*|3*) false ;; esac || die "$TAG 已经发布过。要发布新版本，先修改 pubspec.yaml 的 version"
[ -f LICENSE ] || die "缺少 LICENSE 文件，请先覆盖更新包"
[ "$(git rev-parse --abbrev-ref HEAD)" = main ] || die "当前不在 main 分支"
git fetch -q origin main
git merge-base --is-ancestor origin/main HEAD || die "GitHub 上有本机没有的提交，请先在 IDE 里 Pull"

# .github 是隐藏目录，用访达复制时容易漏掉，所以由脚本放入
[ $CORE = 0 ] || { mkdir -p .github/workflows; cp deploy/windows_release.yml .github/workflows/release.yml; }
git add -A
if ! git diff --cached --quiet; then
  if git diff --cached --name-only --diff-filter=d | grep -iE '\.(key|p12|p8|pem|jks|keystore|qccbak|dsapublic)$'; then git reset -q; die "上面的文件可能含有密钥，不能上传"; fi
  echo "== 要提交的改动"; git diff --cached --stat | tail -30
  printf '提交说明（直接回车 = Qcc_term %s；Ctrl+C 取消）: ' "$V"; read -r MSG
  git commit -q -m "${MSG:-Qcc_term $V}"
fi
echo "== 推送"
git push -q origin main
if [ $CORE = 0 ]; then
  echo "代码已推送：$WEB/qcc_term"
  echo "qcc_core 没有公开，GitHub 不编译。安装包在本机制作：Mac 执行 bash deploy/mac_release.sh"
  exit 0
fi
git tag -f "$TAG" HEAD >/dev/null
git push -q --force origin "refs/tags/$TAG"
echo "GitHub 正在编译 Windows 版，大约 10 分钟。进度：$WEB/qcc_term/actions"
echo "完成后在这里下载：$WEB/qcc_term/releases/tag/$TAG"