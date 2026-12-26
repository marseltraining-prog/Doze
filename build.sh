#!/bin/bash
# Собирает исполняемый файл Doze через SwiftPM и упаковывает dist/Doze.app.
# Кэши SwiftPM остаются в .build и не зависят от домашних каталогов.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PRODUCT="Doze"
APP="$ROOT/dist/Doze.app"
PLIST="$ROOT/Resources/Info.plist"

cd "$ROOT"

/usr/bin/plutil -lint "$PLIST" >/dev/null

swift build \
  --configuration release \
  --product "$PRODUCT" \
  --scratch-path "$ROOT/.build" \
  --cache-path "$ROOT/.build/swiftpm-cache" \
  --config-path "$ROOT/.build/swiftpm-config" \
  --security-path "$ROOT/.build/swiftpm-security" \
  --manifest-cache local

BIN_DIR="$(
  swift build \
    --configuration release \
    --scratch-path "$ROOT/.build" \
    --cache-path "$ROOT/.build/swiftpm-cache" \
    --config-path "$ROOT/.build/swiftpm-config" \
    --security-path "$ROOT/.build/swiftpm-security" \
    --manifest-cache local \
    --show-bin-path
)"
BINARY="$BIN_DIR/$PRODUCT"

if [[ ! -x "$BINARY" ]]; then
  echo "Не найден собранный исполняемый файл: $BINARY" >&2
  exit 1
fi

rm -rf -- "$APP"
mkdir -p "$APP/Contents/MacOS"
/usr/bin/install -m 0755 "$BINARY" "$APP/Contents/MacOS/$PRODUCT"
/usr/bin/install -m 0644 "$PLIST" "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"

/usr/bin/codesign --force --sign - --timestamp=none "$APP"
/usr/bin/codesign --verify --strict --verbose=2 "$APP"

SIGNATURE="$(/usr/bin/codesign --display --verbose=2 "$APP" 2>&1)"
if [[ "$SIGNATURE" != *"Signature=adhoc"* ]]; then
  echo "Подпись приложения не является ad hoc" >&2
  exit 1
fi

echo "Готово: $APP (ad hoc)"
