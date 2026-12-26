#!/bin/bash
# Собирает исполняемый файл Doze через SwiftPM и упаковывает dist/Doze.app.
# Кэши SwiftPM остаются в .build и не зависят от домашних каталогов.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PRODUCT="Doze"
DIST="$ROOT/dist"
APP="$DIST/$PRODUCT.app"
PLIST="$ROOT/Resources/Info.plist"
ICON="$ROOT/Resources/AppIcon.icns"

cd "$ROOT"

/usr/bin/plutil -lint "$PLIST" >/dev/null

# Локальный кэш модулей Clang: сборка не зависит от общего кэша пользователя
# и от каталогов, недоступных для записи в ограниченной среде.
export CLANG_MODULE_CACHE_PATH="$ROOT/.build/clang-module-cache"

SWIFTPM_FLAGS=(
  --scratch-path "$ROOT/.build"
  --cache-path "$ROOT/.build/swiftpm-cache"
  --config-path "$ROOT/.build/swiftpm-config"
  --security-path "$ROOT/.build/swiftpm-security"
  --manifest-cache local
)

# В среде, которая уже запущена в песочнице и не умеет вкладывать sandbox-exec,
# задайте DOZE_DISABLE_SANDBOX=1: SwiftPM получит --disable-sandbox.
if [[ "${DOZE_DISABLE_SANDBOX:-0}" == "1" ]]; then
  SWIFTPM_FLAGS+=(--disable-sandbox)
fi

# Необязательный выбор SDK: DOZE_SDK=/путь/к/MacOSX.sdk. По умолчанию SwiftPM
# использует SDK, выбранный средствами разработчика.
if [[ -n "${DOZE_SDK:-}" ]]; then
  SWIFTPM_FLAGS+=(--sdk "$DOZE_SDK")
fi

# Проверяет, что удалить можно только ожидаемый каталог приложения внутри
# настоящего (не символического) dist. Вызывается до сборки и прямо перед
# удалением: если dist или dist/Doze.app подменили ссылкой, скрипт остановится.
ensure_safe_dist() {
  if [[ -L "$DIST" ]]; then
    echo "Каталог dist — символическая ссылка; сборка остановлена." >&2
    exit 1
  fi
  if [[ -e "$DIST" && ! -d "$DIST" ]]; then
    echo "dist существует, но это не каталог; сборка остановлена." >&2
    exit 1
  fi
  mkdir -p "$DIST"
  if [[ "$(cd "$DIST" && pwd -P)" != "$DIST" ]]; then
    echo "dist указывает за пределы ожидаемого каталога; сборка остановлена." >&2
    exit 1
  fi

  if [[ -L "$APP" ]]; then
    echo "dist/Doze.app — символическая ссылка; удаление остановлено." >&2
    exit 1
  fi
  if [[ -e "$APP" && ! -d "$APP" ]]; then
    echo "dist/Doze.app существует, но это не каталог приложения; удаление остановлено." >&2
    exit 1
  fi
}

ensure_safe_dist

swift build \
  --configuration release \
  --product "$PRODUCT" \
  "${SWIFTPM_FLAGS[@]}"

BIN_DIR="$(
  swift build \
    --configuration release \
    "${SWIFTPM_FLAGS[@]}" \
    --show-bin-path
)"
BINARY="$BIN_DIR/$PRODUCT"

if [[ ! -x "$BINARY" ]]; then
  echo "Не найден собранный исполняемый файл: $BINARY" >&2
  exit 1
fi

# Повторная проверка непосредственно перед удалением: удаляем только
# dist/Doze.app, если dist остался настоящим каталогом внутри проекта.
ensure_safe_dist
if [[ -d "$APP" ]]; then
  rm -rf -- "$APP"
fi

if [[ ! -f "$ICON" ]]; then
  echo "Не найден значок приложения: $ICON" >&2
  exit 1
fi

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
/usr/bin/install -m 0755 "$BINARY" "$APP/Contents/MacOS/$PRODUCT"
/usr/bin/install -m 0644 "$PLIST" "$APP/Contents/Info.plist"
/usr/bin/install -m 0644 "$ICON" "$APP/Contents/Resources/AppIcon.icns"
printf 'APPL????' > "$APP/Contents/PkgInfo"

/usr/bin/codesign --force --sign - --timestamp=none "$APP"
/usr/bin/codesign --verify --strict --verbose=2 "$APP"

SIGNATURE="$(/usr/bin/codesign --display --verbose=2 "$APP" 2>&1)"
if [[ "$SIGNATURE" != *"Signature=adhoc"* ]]; then
  echo "Подпись приложения не является ad hoc" >&2
  exit 1
fi

echo "Готово: $APP (ad hoc)"
