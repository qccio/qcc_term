#!/usr/bin/env bash
# 在自己的 Mac 上编译、签名、公证，生成别人能直接打开的 dmg。流程与 Qmail 的脚本相同。
#   bash deploy/mac_release.sh
# 需要（只准备一次）：
#   1. 钥匙串里有 Developer ID Application 证书（与 Qmail 同一张）
#   2. 公证凭据 osn-notary（与 Qmail 同一份）
#   3. Qcc_term 自己的描述文件：~/qcc-keys/qcc_term.provisionprofile
# 可用环境变量改：SIGN_ID、NOTARY_PROFILE、QCC_TERM_PROFILE；SKIP_NOTARY=1 只签名不公证，用来先试一遍
if [ -z "${BASH_VERSION:-}" ] || shopt -oq posix 2>/dev/null; then exec /bin/bash "$0" "$@"; fi
set -euo pipefail
cd "$(dirname "$0")/.."

BUNDLE_ID="com.qccio.qccTerm"
TEAM_ID="SVF2YAFAGZ"
SIGN_ID="${SIGN_ID:-Developer ID Application: Chen YINHUA (${TEAM_ID})}"
NOTARY_PROFILE="${NOTARY_PROFILE:-osn-notary}"
PROFILE="${QCC_TERM_PROFILE:-$HOME/qcc-keys/qcc_term.provisionprofile}"
ENT_SRC="macos/Runner/Release.entitlements"
OUT="build/mac"; DMG="$OUT/Qcc_term-macos.dmg"
PB="${PB:-/usr/libexec/PlistBuddy}"

die() { echo "错误：$*" >&2; exit 1; }
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
V=$(sed -n 's/^version: \([0-9.]*\).*/\1/p' pubspec.yaml)
[ -n "$V" ] && [ -d macos ] || die "请在 qcc_term 工程里运行"

# ═══ 先检查，全部通过才编译 ═══════════════════════════════════════
echo "== 1. 签名证书"
SHAS="$(security find-identity -v -p codesigning | grep -F "$SIGN_ID" | awk '{print $2}' | tr 'a-f' 'A-F' || true)"
[ -n "$SHAS" ] || { security find-identity -v -p codesigning; die "钥匙串里没有：${SIGN_ID}"; }

echo "== 2. 公证凭据"
if [ "${SKIP_NOTARY:-0}" != 1 ]; then
  xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1 || die "公证凭据 ${NOTARY_PROFILE} 不可用（也可能是网络不通）。重新保存：xcrun notarytool store-credentials ${NOTARY_PROFILE} --apple-id 你的AppleID --team-id ${TEAM_ID}"
fi

echo "== 3. 描述文件"
if [ ! -f "$PROFILE" ]; then
  cat >&2 <<T
错误：没有找到描述文件 $PROFILE
Qcc_term 使用钥匙串访问组，没有描述文件时一启动就会被系统杀掉。生成方法（只做一次）：
  1. 打开 https://developer.apple.com/account/resources/identifiers/list
     没有 ${BUNDLE_ID} 就新建：App IDs → App → 平台 macOS → Explicit，填 ${BUNDLE_ID}（大小写要一致），不用勾选任何能力
  2. Profiles → + → Distribution 下面选 Developer ID → App ID 选 ${BUNDLE_ID}
  3. 证书选钥匙串里这一张（和 Qmail 用的相同）→ 下载
  4. mkdir -p ~/qcc-keys && mv ~/Downloads/下载的文件.provisionprofile ~/qcc-keys/qcc_term.provisionprofile
T
  exit 1
fi
PP="$WORK/profile.plist"; PENT="$WORK/profile-ent.plist"
security cms -D -i "$PROFILE" >"$PP" 2>/dev/null || die "描述文件读不出来"
"$PB" -x -c 'Print :Entitlements' "$PP" >"$PENT"
P_APP="$("$PB" -c 'Print :Entitlements:com.apple.application-identifier' "$PP" 2>/dev/null || true)"
P_ALL="$("$PB" -c 'Print :ProvisionsAllDevices' "$PP" 2>/dev/null || true)"
echo "   ${P_APP}，到期 $("$PB" -c 'Print :ExpirationDate' "$PP" 2>/dev/null || echo '?')"
[ "$P_APP" = "${TEAM_ID}.${BUNDLE_ID}" ] || die "描述文件是给 ${P_APP} 的，需要 ${TEAM_ID}.${BUNDLE_ID}"
[ "$P_ALL" = true ] || die "这不是 Developer ID 类型的描述文件"
# 签名用的证书必须在描述文件里，否则启动即 Killed: 9。钥匙串有多张同名证书时，自动选对应的那一张
SIGN=""; i=0
while plutil -extract "DeveloperCertificates.$i" raw -o "$WORK/c.b64" "$PP" 2>/dev/null; do
  h="$(base64 -D -i "$WORK/c.b64" | shasum -a 1 | awk '{print toupper($1)}')"
  for s in $SHAS; do [ "$s" = "$h" ] && SIGN="$s"; done
  i=$((i+1))
done
[ -n "$SIGN" ] || die "描述文件里没有钥匙串中的这张证书（$(echo $SHAS)）。重新生成描述文件，选这一张"
echo "   签名证书 $SIGN"

echo "== 4. 权限"
ENT="$WORK/app.entitlements"
sed -e "s/\$(AppIdentifierPrefix)/${TEAM_ID}./g" -e "s/\$(TeamIdentifierPrefix)/${TEAM_ID}./g" -e "s/\$(PRODUCT_BUNDLE_IDENTIFIER)/${BUNDLE_ID}/g" "$ENT_SRC" >"$ENT"
! grep -q '\$(' "$ENT" || die "$ENT_SRC 里还有没替换的变量"
items() { "$PB" -c "Print :$2" "$1" 2>/dev/null | sed -n 's/^ *\([^{} ][^{} ]*\) *$/\1/p' | grep -v '^Array$' || true; }
HAVE="$(items "$PENT" keychain-access-groups)"
for w in $(items "$ENT" keychain-access-groups); do
  ok=0; set -f; for a in $HAVE; do case "$w" in $a) ok=1 ;; esac; done; set +f
  [ $ok = 1 ] || die "描述文件没有授权钥匙串访问组 $w"
done
"$PB" -c 'Delete :com.apple.application-identifier' "$ENT" 2>/dev/null || true
"$PB" -c "Add :com.apple.application-identifier string ${TEAM_ID}.${BUNDLE_ID}" "$ENT"
"$PB" -c 'Delete :com.apple.developer.team-identifier' "$ENT" 2>/dev/null || true
"$PB" -c "Add :com.apple.developer.team-identifier string ${TEAM_ID}" "$ENT"
plutil -lint "$ENT" >/dev/null || die "权限文件格式不对"

# ═══ 编译 ═════════════════════════════════════════════════════════
echo "== 5. 编译 Qcc_term $V"
flutter build macos --release 2>&1 | tee "$WORK/build.log"
bid() { "$PB" -c 'Print :CFBundleIdentifier' "$1/Contents/Info.plist" 2>/dev/null || true; }
BUILT="$(sed -n 's/.*Built \(.*\.app\).*/\1/p' "$WORK/build.log" | tail -1)"; SRC=""
for c in "$BUILT" build/macos/Build/Products/Release/*.app; do
  if [ -n "$c" ] && [ -d "$c" ] && [ "$(bid "$c")" = "$BUNDLE_ID" ]; then SRC="$c"; break; fi
done
[ -n "$SRC" ] || die "找不到 Bundle ID 为 ${BUNDLE_ID} 的 App"
# 复制出来再签名，不改 Flutter 的产物
mkdir -p "$WORK/app"; APP="$WORK/app/$(basename "$SRC")"; ditto "$SRC" "$APP"
AV="$("$PB" -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
[ "$AV" = "$V" ] || die "App 的版本是 ${AV}，pubspec.yaml 是 ${V}"
EXE="$APP/Contents/MacOS/$("$PB" -c 'Print :CFBundleExecutable' "$APP/Contents/Info.plist")"

echo "== 6. 签名"
cp "$PROFILE" "$APP/Contents/embedded.provisionprofile"
if [ -d "$APP/Contents/Frameworks" ]; then
  find "$APP/Contents/Frameworks" -depth \( -name '*.framework' -o -name '*.dylib' \) -print0 >"$WORK/nested"
  while IFS= read -r -d '' f; do echo "   $(basename "$f")"; codesign --force --options runtime --timestamp --sign "$SIGN" "$f"; done <"$WORK/nested"
fi
codesign --force --options runtime --timestamp --entitlements "$ENT" --sign "$SIGN" "$APP"
codesign --verify --deep --strict "$APP" || die "签名核对没有通过"

echo "== 7. 试启动 5 秒"
"$EXE" >"$WORK/run.log" 2>&1 & PID=$!
sleep "${SMOKE_SECONDS:-5}"
if kill -0 "$PID" 2>/dev/null; then kill "$PID" 2>/dev/null || true; wait "$PID" 2>/dev/null || true; echo "   正常"
else
  RC=0; wait "$PID" || RC=$?
  tail -20 "$WORK/run.log" >&2
  log show --last 1m --style compact --predicate 'sender == "AppleMobileFileIntegrity" OR process == "amfid"' 2>/dev/null | grep -i "$(basename "$EXE")" | tail -10 >&2 || true
  die "App 启动后退出（代码 ${RC}）。137 = 被系统杀掉，一般是描述文件与证书或权限不对应"
fi

# ═══ 公证 ═════════════════════════════════════════════════════════
notarize() {
  [ "${SKIP_NOTARY:-0}" != 1 ] || return 0
  local r="$WORK/notary.plist" id st
  xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --wait --output-format plist >"$r" || true
  id="$("$PB" -c 'Print :id' "$r" 2>/dev/null || true)"; st="$("$PB" -c 'Print :status' "$r" 2>/dev/null || true)"
  echo "   ${st:-没有结果}  $id"
  if [ "$st" != Accepted ]; then
    if [ -n "$id" ]; then xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" >&2 || true; fi
    die "公证没有通过，原因见上"
  fi
}
echo "== 8. 公证 App（一般几分钟）"
ditto -c -k --keepParent "$APP" "$WORK/app.zip"; notarize "$WORK/app.zip"
[ "${SKIP_NOTARY:-0}" = 1 ] || { xcrun stapler staple -q "$APP"; spctl -a -t exec "$APP" || die "系统仍然不接受这个 App"; }

echo "== 9. 制作并公证 dmg"
mkdir -p "$OUT" "$WORK/dmg"; ditto "$APP" "$WORK/dmg/$(basename "$APP")"; ln -s /Applications "$WORK/dmg/Applications"
hdiutil create -quiet -volname Qcc_term -srcfolder "$WORK/dmg" -ov -format UDZO "$DMG"
codesign --force --timestamp --sign "$SIGN" "$DMG"
notarize "$DMG"
if [ "${SKIP_NOTARY:-0}" = 1 ]; then echo; echo "只签名、没有公证，不能发给别人：$PWD/$DMG"; exit 0; fi
xcrun stapler staple -q "$DMG"; xcrun stapler validate -q "$DMG"
spctl -a -t open --context context:primary-signature "$DMG" || die "系统不接受这个 dmg"

echo "== 10. 生成网站的下载文件"
bash deploy/site_release.sh "$DMG"