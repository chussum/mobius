#!/bin/bash
# MobiusApp 실행파일 → dist/Mobius.app 번들 조립 + ad-hoc 서명
set -euo pipefail
cd "$(dirname "$0")/.."
# Bundle.module 금지(이슈 #27): 번들 최상위/빌드 Mac 절대경로만 찾고 없으면 fatalError —
# 이 스크립트는 번들을 Contents/Resources에 넣으므로 배포본이 다른 Mac에서 크래시한다.
# 리소스는 L10n.resourceBundle처럼 Bundle.main.resourceURL로 직접 찾을 것.
if grep -rn "Bundle\.module\b" Sources --include='*.swift' | grep -v '^[^:]*:[0-9]*: *///\?' | grep -q .; then
  echo "ERROR: Sources에서 Bundle.module 사용 발견 — 배포본 크래시(이슈 #27). L10n.resourceBundle 방식을 쓸 것:"
  grep -rn "Bundle\.module\b" Sources --include='*.swift' | grep -v '^[^:]*:[0-9]*: *///\?'
  exit 1
fi
swift build -c release
# 실행파일에 기록된 SDK 버전 확인 (이슈 #31). Swift 6.4(Xcode 27)의 기본 빌드 시스템은 SDK 27.x로
# 컴파일·링크해도 LC_BUILD_VERSION의 sdk 칸에 배포 최소 버전(14.0)을 적는다. SwiftUI는 이 값에 따라
# 동작을 바꿔서, 그렇게 만든 앱은 팝오버를 다시 열어도 onAppear가 오지 않았다.
# → 기록값이 설치된 SDK보다 낮으면 vtool로 sdk 칸만 실제 SDK로 바로잡는다(minos는 그대로 둔다).
#   실제로 그 SDK로 빌드됐으므로 틀린 기록을 고치는 것이다. #31 제보자가 같은 방법으로 증상이 사라짐을 확인했다.
#   바로잡은 뒤에도 낮으면 멈춘다. 서명은 아래에서 번들 전체를 다시 하므로 vtool이 깨뜨린 서명은 문제없다.
EXPECTED_SDK=$(xcrun --show-sdk-version)
BIN=.build/release/MobiusApp
# otool 출력을 먼저 변수에 담는다 — awk가 일찍 끝나 파이프가 닫히면 pipefail로 조용히 멈출 수 있다.
read_build_version() {   # $1 = minos | sdk
  local lc
  lc=$(otool -l "$BIN")
  awk -v key="$1" '/LC_BUILD_VERSION/{f=1} f && $1==key && !done {print $2; done=1}' <<<"$lc"
}
sdk_is_low() {
  ! [[ "$BUILT_SDK" =~ ^[0-9]+ && "$EXPECTED_SDK" =~ ^[0-9]+ ]] ||
    [ "${BUILT_SDK%%.*}" -lt "${EXPECTED_SDK%%.*}" ]
}
BUILT_SDK=$(read_build_version sdk)
if sdk_is_low && [[ "$EXPECTED_SDK" =~ ^[0-9]+ ]]; then
  MINOS=$(read_build_version minos)
  if [[ "$MINOS" =~ ^[0-9]+ ]]; then
    echo "🔧 MobiusApp에 기록된 SDK '${BUILT_SDK:-없음}' → $EXPECTED_SDK 로 바로잡음 (이슈 #31, minos $MINOS 유지)"
    xcrun vtool -set-build-version macos "$MINOS" "$EXPECTED_SDK" -replace -output "$BIN.sdkfix" "$BIN"
    mv "$BIN.sdkfix" "$BIN"
    chmod +x "$BIN"
    BUILT_SDK=$(read_build_version sdk)
  fi
fi
if sdk_is_low; then
  echo "ERROR: MobiusApp에 기록된 SDK가 '${BUILT_SDK:-없음}'인데 설치된 SDK는 $EXPECTED_SDK 입니다."
  echo "  SwiftUI가 옛 SDK 동작으로 돌아가 팝오버 사용량 조회가 멈출 수 있습니다(이슈 #31)."
  echo "  확인: otool -l $BIN | grep -A4 LC_BUILD_VERSION"
  exit 1
fi
APP=dist/Mobius.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
# 주의: 기본 APFS는 대소문자 구분이 없어 "Mobius"와 "mobius"가 같은 파일로 충돌한다.
# 앱 실행파일은 MobiusApp으로 두고 CLI를 mobius로 유지한다
# (SettingsView의 Bundle.main.url(forAuxiliaryExecutable: "mobius")가 이 이름에 의존).
cp .build/release/MobiusApp "$APP/Contents/MacOS/MobiusApp"
cp .build/release/mobius "$APP/Contents/MacOS/mobius"
# 다국어 리소스 번들 (L10n.resourceBundle이 Contents/Resources에서 찾는다)
mkdir -p "$APP/Contents/Resources"
cp -R .build/release/Mobius_MobiusApp.bundle "$APP/Contents/Resources/"
# 앱 아이콘 (설정창을 열 때 독에 표시됨)
cp Assets/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>MobiusApp</string>
  <key>CFBundleIdentifier</key><string>dev.chussum.mobius</string>
  <key>CFBundleName</key><string>Mobius</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>NSHumanReadableCopyright</key><string>© 2026 Mobius Contributors. MIT License.</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleShortVersionString</key><string>0.6.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <!-- LSUIElement 미사용: macOS 26 Tahoe에서 LSUIElement 앱의 MenuBarExtra 아이콘이
       등록되지 않는 회귀가 있어(실측 확인), AppDelegate의 setActivationPolicy(.accessory)로 대체 -->
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
# 서명 정체성 우선순위: MOBIUS_SIGN_IDENTITY 환경변수 > Developer ID Application(자동 감지,
#   공증 가능) > 'Mobius Dev Signing'(setup-signing.sh 자체서명) > ad-hoc 폴백.
# 고정 정체성으로 서명해야 Keychain "항상 허용"이 리빌드 후에도 유지된다.
SIGN_IDENTITY="${MOBIUS_SIGN_IDENTITY:-}"
IS_DEVID=0
case "$SIGN_IDENTITY" in "Developer ID Application"*) IS_DEVID=1 ;; esac
if [ -z "$SIGN_IDENTITY" ]; then
  DEVID_HASH=$(security find-identity -v -p codesigning | grep "Developer ID Application" | head -1 | awk '{print $2}')
  if [ -n "$DEVID_HASH" ]; then SIGN_IDENTITY="$DEVID_HASH"; IS_DEVID=1; fi
fi
if [ -z "$SIGN_IDENTITY" ] && security find-identity -v -p codesigning | grep -q "Mobius Dev Signing"; then
  SIGN_IDENTITY="Mobius Dev Signing"
fi
if [ -n "$SIGN_IDENTITY" ]; then
  # Developer ID면 공증 필수 조건인 --options runtime(하드닝 런타임) + --timestamp(Apple TSA,
  # 네트워크 필요)로 서명 → Scripts/make-dmg.sh가 공증까지 한다. 중첩 Mach-O(mobius CLI)를
  # 먼저 개별 서명한다(--deep는 Apple 비권장). 메인 실행파일은 앱 번들 서명 시 함께 봉인.
  EXTRA=""
  if [ "$IS_DEVID" = "1" ]; then
    EXTRA="--options runtime --timestamp"
    echo "🔏 Developer ID 서명 + 하드닝 런타임"
    codesign --force $EXTRA -s "$SIGN_IDENTITY" "$APP/Contents/MacOS/mobius"
  else
    echo "🔏 고정 서명: $SIGN_IDENTITY"
  fi
  # 서명 실패(중복 인증서로 ambiguous 등)를 조용히 지나치면 linker-signed adhoc으로
  # 남아 전환마다 승인창이 뜬다 — 명시적으로 실패시킨다.
  codesign --force $EXTRA -s "$SIGN_IDENTITY" "$APP" || {
    echo "ERROR: 서명 실패 — '$SIGN_IDENTITY' 중복/신뢰 상태를 확인:"
    echo "  security find-certificate -a -c '$SIGN_IDENTITY' -Z ~/Library/Keychains/login.keychain-db | grep SHA-1"
    exit 1
  }
else
  echo "⚠️  'Mobius Dev Signing' 인증서 없음 → ad-hoc 서명 폴백."
  echo "   ad-hoc은 리빌드마다 정체성이 바뀌어 Keychain '항상 허용'이 리셋된다"
  echo "   (전환 시 승인창 2회 재발). Scripts/setup-signing.sh 를 1회 실행할 것."
  codesign --force -s - "$APP"
fi
echo "OK: $APP (open $APP 으로 실행)"
