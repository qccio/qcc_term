#!/bin/bash
# 在自己的 Mac 上编译、签名、公证，生成可以直接分发的 dmg。证书与密码只在本机钥匙串里。
#
# 第一次使用前（只做一次）：
#   1. Xcode → Settings → Accounts 登录开发者账号 → Manage Certificates → + → Developer ID Application
#   2. 在 account.apple.com 生成“App 专用密码”，然后执行：
#      xcrun notarytool store-credentials qcc --apple-id 你的AppleID --team-id 你的TeamID
#
# 用法：  bash deploy/mac_release.sh 你的TeamID [--upload]
#   --upload  把 dmg 传到 GitHub 上同版本的 Release（需要 gh，并且 Windows 版已经发布）
set -euo pipefail
cd "$(dirname "$0")/.."
TEAM=${1:-}
[[ $TEAM =~ ^[A-Z0-9]{10}$ ]] || { sed -n 2,10p "$0" | sed 's/^# \{0,1\}//'; exit 2; }
V=$(sed -n 's/^version: \([0-9.]*\).*/\1/p' pubspec.yaml)
OUT=build/mac; DMG="$OUT/Qcc_term-$V-macos.dmg"
security find-identity -v -p codesigning | grep -q "Developer ID Application.*($TEAM)" || { echo "钥匙串里没有 Developer ID Application 证书（${TEAM}），见脚本开头第 1 步"; exit 1; }
xcrun notarytool history --keychain-profile qcc >/dev/null 2>&1 || { echo "没有保存公证凭据，见脚本开头第 2 步"; exit 1; }
rm -rf "$OUT"; mkdir -p "$OUT/dmg"

echo "== 编译"
flutter pub get
flutter build macos --release --config-only
xcodebuild archive -quiet -workspace macos/Runner.xcworkspace -scheme Runner -configuration Release \
  -destination 'generic/platform=macOS' -archivePath "$OUT/app.xcarchive" -allowProvisioningUpdates \
  DEVELOPMENT_TEAM="$TEAM" CODE_SIGN_STYLE=Automatic ENABLE_HARDENED_RUNTIME=YES

echo "== 用 Developer ID 签名"
cat >"$OUT/export.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>method</key><string>developer-id</string>
<key>signingStyle</key><string>automatic</string>
<key>teamID</key><string>$TEAM</string>
</dict></plist>
P
xcodebuild -exportArchive -quiet -archivePath "$OUT/app.xcarchive" -exportOptionsPlist "$OUT/export.plist" -exportPath "$OUT/export" -allowProvisioningUpdates
APP=$(find "$OUT/export" -maxdepth 1 -name '*.app' | head -1)
codesign --verify --deep --strict "$APP"

echo "== 制作 dmg 并公证（一般几分钟）"
cp -R "$APP" "$OUT/dmg/"; ln -s /Applications "$OUT/dmg/Applications"
hdiutil create -quiet -volname Qcc_term -srcfolder "$OUT/dmg" -format UDZO "$DMG"
codesign --sign "Developer ID Application" --timestamp "$DMG" 2>/dev/null || codesign --sign "$(security find-identity -v -p codesigning | grep "Developer ID Application.*($TEAM)" | head -1 | awk '{print $2}')" --timestamp "$DMG"
xcrun notarytool submit "$DMG" --keychain-profile qcc --wait | tee "$OUT/notary.log"
grep -q "status: Accepted" "$OUT/notary.log" || { ID=$(sed -n 's/^ *id: //p' "$OUT/notary.log" | head -1); xcrun notarytool log "$ID" --keychain-profile qcc; echo "公证没有通过，原因见上"; exit 1; }
xcrun stapler staple "$DMG"
spctl -a -vv -t install "$DMG" || true
(cd "$OUT" && shasum -a 256 "$(basename "$DMG")" >"$(basename "$DMG").sha256")
echo "完成：$DMG"
if [[ ${2:-} == --upload ]]; then gh release upload "v$V" "$DMG" "$DMG.sha256" --clobber; fi
