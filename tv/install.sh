#!/usr/bin/env bash
# Пульт YaMUC: установка на Android TV с Mac или Linux.
#   bash -c "$(curl -fsSL https://raw.githubusercontent.com/Mag1c3R/YaMUC-iOS/main/tv/install.sh)"
# Ничего не ставит на компьютер: adb от Google скачивается во временную папку и в конце удаляется.

BASE=https://raw.githubusercontent.com/Mag1c3R/YaMUC-iOS/main/tv
PKG=io.github.mag1c3r.yamuc.remote
SERVICE=$PKG/$PKG.RemoteService

say()  { printf '%s\n' "$*"; }
step() { printf '\n\033[1m%s\033[0m\n' "$*"; }
die()  { printf '\n\033[31m%s\033[0m\n' "$*" >&2; exit 1; }
ask()  { printf '%s' "$1"; IFS= read -r REPLY < /dev/tty || exit 1; REPLY=$(printf '%s' "$REPLY" | tr -d '[:space:]'); }

TMP=$(mktemp -d) || exit 1
ADB=
finish() { [ -n "$ADB" ] && "$ADB" kill-server >/dev/null 2>&1; rm -rf "$TMP"; }
trap finish EXIT
trap 'exit 130' INT TERM
# Свой порт: adb, который уже запущен на компьютере, не трогаем.
export ANDROID_ADB_SERVER_PORT=5137

get_adb() {
    if command -v adb >/dev/null 2>&1; then ADB=$(command -v adb); return; fi
    case "$(uname -s)" in
        Darwin) os=darwin ;;
        Linux)  os=linux
                case "$(uname -m)" in x86_64|amd64) ;; *) die "Для этого процессора у Google нет готового adb. Поставьте пакет adb своей системы и запустите команду ещё раз." ;; esac ;;
        *) die "Этот скрипт для macOS и Linux. Для Windows есть команда для PowerShell." ;;
    esac
    command -v unzip >/dev/null 2>&1 || die "Нужна программа unzip. Поставьте её и запустите команду ещё раз."
    say "Скачиваю adb с сайта Google…"
    curl -fL --progress-bar -o "$TMP/adb.zip" "https://dl.google.com/android/repository/platform-tools-latest-$os.zip" || die "Не скачалось. Проверьте интернет."
    unzip -q "$TMP/adb.zip" -d "$TMP" || die "Архив с adb не открылся. Запустите команду ещё раз."
    ADB=$TMP/platform-tools/adb
}

tv() { "$ADB" -s "$TV" "$@" < /dev/null 2>&1 | tr -d '\r'; }
state() { "$ADB" devices < /dev/null 2>/dev/null | tr -d '\r' | awk -v t="$TV" '$1 == t { print $2 }'; }

# Ждёт, пока на телевизоре нажмут «Разрешить».
reach() {
    "$ADB" connect "$TV" < /dev/null >/dev/null 2>&1
    told= n=0
    while [ $n -lt 45 ]; do
        s=$(state)
        [ "$s" = device ] && return 0
        if [ "$s" = unauthorized ] && [ -z "$told" ]; then
            told=1
            say "На телевизоре появился вопрос об отладке. Отметьте «Всегда разрешать» и нажмите «Разрешить»."
        fi
        # Телевизора по этому адресу нет: долго ждать нечего.
        [ -z "$s" ] && [ $n -ge 2 ] && return 1
        [ "$s" = offline ] && { "$ADB" disconnect "$TV"; "$ADB" connect "$TV"; } < /dev/null >/dev/null 2>&1
        sleep 2; n=$((n + 1))
    done
    return 1
}

connect() {
    step "Подключение к телевизору"
    say "IP-адрес есть на телевизоре: Настройки → Сеть и интернет → ваша сеть."
    while :; do
        ask "IP-адрес телевизора: "
        case "$REPLY" in *[!0-9.:]*|'') say "Нужен адрес из цифр, например 192.168.1.50"; continue ;; esac
        ip=${REPLY%%:*}
        case "$REPLY" in *:*) TV=$REPLY ;; *) TV=$ip:5555 ;; esac
        reach && return
        say ""
        say "Телевизор $TV не ответил."
        say "  1 - ввести адрес ещё раз (проверьте, что отладка включена, а сеть у компьютера и телевизора одна)"
        say "  2 - на телевизоре включена «Отладка по Wi-Fi», есть код подключения"
        ask "Выберите 1 или 2: "
        [ "$REPLY" = 2 ] || continue
        say "На телевизоре: Отладка по Wi-Fi → Подключить устройство с помощью кода."
        ask "Порт рядом с кодом (цифры после двоеточия): "; port=$REPLY
        ask "Код из 6 цифр: "; code=$REPLY
        out=$("$ADB" pair "$ip:$port" "$code" < /dev/null 2>&1)
        case "$out" in *"Successfully paired"*) ;; *) say "Код не подошёл. Откройте на телевизоре новый код и попробуйте ещё раз."; continue ;; esac
        say "Теперь закройте окно с кодом. На экране «Отладка по Wi-Fi» есть строка «IP-адрес и порт»."
        ask "Порт из этой строки: "; TV=$ip:$REPLY
        reach && return
        say "Не получилось подключиться к $TV."
    done
}

installed() { tv shell pm list packages "$PKG" | grep -qx "package:$PKG"; }
services() { v=$(tv shell settings get secure enabled_accessibility_services); [ "$v" = null ] && v=; printf '%s' "$v"; }

install() {
    sdk=$(tv shell getprop ro.build.version.sdk)
    [ "${sdk:-0}" -ge 26 ] 2>/dev/null || die "Нужен Android TV 8 или новее."
    step "Установка"
    apk=$TMP/yamuc-remote.apk
    if [ -f "${YAMUC_APK:-}" ]; then cp "$YAMUC_APK" "$apk"
    else curl -fsSL -o "$apk" "$BASE/yamuc-remote.apk" || die "Помощник не скачался. Проверьте интернет."; fi
    out=$(tv install -r "$apk")
    case "$out" in
        *UPDATE_INCOMPATIBLE*) tv uninstall "$PKG" >/dev/null; out=$(tv install "$apk") ;;
    esac
    case "$out" in *Success*) ;; *) installed && case "$out" in *INSTALL_FAILED*|*rror*|*ailure*) false ;; esac || die "Телевизор не принял помощника: $out" ;; esac
    # Чтобы помощник мог ставить свои новые версии.
    tv shell "appops set $PKG REQUEST_INSTALL_PACKAGES allow; appops set --uid $PKG REQUEST_INSTALL_PACKAGES allow 2>/dev/null; true" >/dev/null
    # Чужие службы в этом списке остаются: наша только добавляется.
    list=$(services)
    case ":$list:" in *":$PKG/"*) ;; *) list=${list:+$list:}$SERVICE ;; esac
    tv shell "settings put secure enabled_accessibility_services '$list'" >/dev/null
    tv shell settings put secure accessibility_enabled 1 >/dev/null
    sleep 2
    # На главный экран: помощник узнаёт, какая программа открыта, только когда она сменяется.
    tv shell input keyevent 3 >/dev/null
    case ":$(services):" in *":$PKG/"*) ;; *) die "Помощник установлен, но не включился. Включите его сами: Настройки → Система → Спец. возможности → Пульт YaMUC." ;; esac
    step "Готово: «Пульт YaMUC» установлен и включён."
    say "Включите музыку в YaMUC на iPhone и выведите экран на телевизор."
}

remove() {
    step "Удаление"
    installed || { say "Помощника на телевизоре нет."; return; }
    tv uninstall "$PKG" >/dev/null
    installed && die "Не удалилось. Удалите сами: Настройки → Приложения → Пульт YaMUC."
    step "Готово: «Пульт YaMUC» удалён."
}

step "Пульт YaMUC для Android TV"
say "  1 - установить или обновить"
say "  2 - удалить"
ask "Выберите 1 или 2: "
what=$REPLY
case "$what" in 1|2) ;; *) die "Нужно 1 или 2." ;; esac
get_adb
connect
if [ "$what" = 2 ]; then remove; else install; fi
