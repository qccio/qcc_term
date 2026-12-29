#!/bin/bash
# 生成网站的下载目录：统一文件名，算出 SHA-256、大小、版本，下载页会自动显示。在 Mac 上执行。
#   bash deploy/site_release.sh <Qcc_term.dmg> <Windows.zip>     只更新一个平台时，只写那一个文件
#   版本号取自 pubspec.yaml；安装包是别的版本时，在前面写 V=0.7.1
# 完成后把 build/site/download 里的文件上传到服务器网站目录的 term/download/
set -euo pipefail
cd "$(dirname "$0")/.."
[ $# -ge 1 ] || { sed -n 2,5p "$0" | sed 's/^# *//'; exit 2; }
V=${V:-$(sed -n 's/^version: \([0-9.]*\).*/\1/p' pubspec.yaml)}
O=build/site/download; mkdir -p "$O"
die() { echo "错误：$*" >&2; exit 1; }
json() {   # 平台 文件 架构 是否签名
  local h; h=$(shasum -a 256 "$2" | cut -d' ' -f1)
  printf '{"version":"%s","size":%s,"date":"%s","arch":"%s","signed":%s,"sha256":"%s"}\n' "$V" "$(wc -c <"$2" | tr -d ' ')" "$(date +%Y-%m-%d)" "$3" "$4" "$h" >"$O/$1.json"
  echo "$h  $(basename "$2")" >"$2.sha256"
  echo "   $(basename "$2")  $V  ${3:-架构未知}"; echo "   SHA-256 $h"
}
# App 与它带的每个动态库都支持的架构：只要有一个库缺 Intel，在 Intel 电脑上就打不开
archs() {
  local f a r=""
  for a in arm64 x86_64; do
    local ok=1
    while IFS= read -r -d '' f; do
      case "$(file -b "$f")" in *Mach-O*) lipo -archs "$f" | grep -qw "$a" || { ok=0; echo "   $(basename "$f") 不支持 $a" >&2; } ;; esac
    done < <(find "$1/Contents/MacOS" "$1/Contents/Frameworks" -type f -print0 2>/dev/null)
    [ $ok = 0 ] || r="$r $a"
  done
  echo "${r# }"
}
for f in "$@"; do
  [ -f "$f" ] || die "找不到 $f"
  case "$f" in
    *.dmg)
      echo "== macOS"
      ARCH=; SIGNED=false
      if command -v hdiutil >/dev/null; then
        M=$(mktemp -d); hdiutil attach -quiet -nobrowse -readonly -mountpoint "$M" "$f" || die "dmg 打不开"
        A=$(find "$M" -maxdepth 1 -name '*.app' | head -1); B=
        [ -n "$A" ] && B=$(archs "$A")
        AV=$([ -n "$A" ] && defaults read "$A/Contents/Info" CFBundleShortVersionString 2>/dev/null || true)
        # 公证过的 App 才能在别人的 Mac 上直接打开
        if [ -n "$A" ] && spctl -a -t exec "$A" 2>/dev/null && { xcrun stapler validate -q "$f" >/dev/null 2>&1 || xcrun stapler validate -q "$A" >/dev/null 2>&1; }; then SIGNED=true; fi
        hdiutil detach -quiet "$M" || true
        [ -n "$A" ] || die "dmg 里没有 App"
        case "$B" in *arm64*x86_64*|*x86_64*arm64*) ARCH="Apple Silicon + Intel" ;; arm64) ARCH="Apple Silicon" ;; x86_64) ARCH="Intel" ;; esac
        [ -z "$AV" ] || [ "$AV" = "$V" ] || die "dmg 里的版本是 ${AV}，不是 ${V}。请重新编译，或在命令前写 V=${AV}"
      fi
      cp "$f" "$O/Qcc_term-macos.dmg"; json macos "$O/Qcc_term-macos.dmg" "$ARCH" $SIGNED
      [ $SIGNED = true ] || echo "   注意：没有检测到 Apple 公证，别人的 Mac 会拒绝打开。请用 deploy/mac_release.sh 制作 dmg" ;;
    *.zip)
      echo "== Windows"
      L=$(unzip -Z1 "$f") || die "zip 打不开"
      grep -q 'qcc_term\.exe$' <<<"$L" || die "zip 里没有 qcc_term.exe"
      grep -q 'flutter_windows\.dll$' <<<"$L" || die "zip 里没有 flutter_windows.dll：要压缩整个 Release 目录，不能只放 exe"
      grep -qi 'vcruntime140\.dll$' <<<"$L" || echo "   注意：没有带 VC++ 运行库（msvcp140.dll、vcruntime140.dll、vcruntime140_1.dll），新装的 Windows 可能打不开"
      cp "$f" "$O/Qcc_term-windows.zip"; json windows "$O/Qcc_term-windows.zip" x64 false ;;
    *) die "只接受 .dmg 和 .zip：$f" ;;
  esac
done
echo; echo "完成：$PWD/$O"; ls "$O"