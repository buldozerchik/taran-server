#!/bin/sh
# Keenetic / Entware: standalone server, existing WireGuard backend.
set -eu
umask 077
PATH="/opt/bin:/opt/sbin:$PATH"
export PATH

PREFIX=${TARAN_PREFIX:-/opt/taran-server}
INIT_DIR=${TARAN_INIT_DIR:-/opt/etc/init.d}
REPO=buldozerchik/taran-server
INSTALLER=$0

die() { printf 'Ошибка: %s\n' "$*" >&2; exit 1; }

paths() {
    case "$PREFIX:$INIT_DIR" in *[!a-zA-Z0-9/._:-]*) die 'Недопустимый путь установки' ;; esac
    case "$PREFIX" in /*) ;; *) die 'PREFIX должен быть абсолютным' ;; esac
    case "$INIT_DIR" in /*) ;; *) die 'INIT_DIR должен быть абсолютным' ;; esac
    BIN=$PREFIX/server
    CONF=$PREFIX/entware.conf
    PIDFILE=$PREFIX/server.pid
    LOG=$PREFIX/server.log
    MANAGER=$PREFIX/entware.sh
    INIT=$INIT_DIR/S99taran-server
}

load_config() {
    LISTEN_PORT=53530
    CONNECT=127.0.0.1:41495
    PUBLIC_HOST=slezyistal.netcraze.link
    KEY=
    VERSION=latest
    ARCH=
    AUTOSTART=1
    [ ! -f "$CONF" ] || . "$CONF"
}

valid_port() {
    case "$1" in ''|*[!0-9]*|0*) return 1 ;; esac
    [ "${#1}" -le 5 ] && [ "$1" -le 65535 ]
}

valid_key() {
    [ "${#1}" -eq 64 ] || return 1
    case "$1" in *[!0-9a-fA-F]*) return 1 ;; esac
}

validate() {
    valid_port "$LISTEN_PORT" || die 'listen-port: ожидается 1..65535'
    printf '%s\n' "$CONNECT" | grep -Eq '^([[:alnum:]_.-]+|\[[[:xdigit:]:]+\]):[0-9]+$' ||
        die 'connect: ожидается host:port или [IPv6]:port'
    valid_port "${CONNECT##*:}" || die 'Недопустимый порт VPN-бэкенда'
    case "$PUBLIC_HOST" in ''|*[!a-zA-Z0-9.:-]*) die 'Недопустимое DNS-имя/IP сервера' ;; esac
    case "$VERSION" in ''|*[!a-zA-Z0-9._-]*) die 'Недопустимая версия релиза' ;; esac
    [ -z "$KEY" ] || valid_key "$KEY" || die 'Ключ должен содержать 64 hex-символа'
    case "$AUTOSTART" in 0|1) ;; *) die 'Недопустимый AUTOSTART' ;; esac
}

server_asset() {
    if [ -z "$ARCH" ]; then
        case "$(uname -m)" in
            x86_64|amd64) ARCH=amd64 ;;
            aarch64|arm64) ARCH=arm64 ;;
            armv7*) ARCH=armv7 ;;
            i?86) ARCH=386 ;;
            riscv64) ARCH=riscv64 ;;
            mips*)
                if [ "$(printf '\001\000' | od -An -tx2 -N2 | tr -d ' \n')" = 0001 ]; then
                    case "$(uname -m)" in mips64*) ARCH=mips64le-softfloat ;; *) ARCH=mipsle-softfloat ;; esac
                else
                    ARCH=mips-softfloat
                    case "$(uname -m)" in mips64*) die 'Big-endian MIPS64 не поддерживается' ;; esac
                fi ;;
            *) die 'Неизвестная архитектура; укажи --arch явно' ;;
        esac
    fi
    case "$ARCH" in amd64|arm64|armv7|386|riscv64|mipsle-softfloat|mips-softfloat|mips64le-softfloat) ;;
        *) die 'Неподдерживаемая архитектура' ;; esac
    printf 'server-linux-%s\n' "$ARCH"
}

fetch() {
    if command -v curl >/dev/null 2>&1; then
        curl -fSL --connect-timeout 15 --max-time 300 --retry 2 -o "$2" "$1"
    elif command -v wget >/dev/null 2>&1; then
        wget -T 60 -O "$2" "$1"
    else
        die 'Нужен curl или wget: opkg update && opkg install curl ca-bundle'
    fi
}

download_server() {
    asset=$(server_asset)
    if [ "$VERSION" = latest ]; then
        base=https://github.com/$REPO/releases/latest/download
    else
        base=https://github.com/$REPO/releases/download/$VERSION
    fi
    printf 'Скачивание %s (%s)…\n' "$asset" "$VERSION"
    fetch "$base/$asset" "$WORK/server"
    fetch "$base/checksums.txt" "$WORK/checksums.txt"
    expected=$(awk -v name="$asset" '$2 == name || $2 == "*" name {print $1}' "$WORK/checksums.txt")
    valid_key "$expected" || die 'В checksums.txt нет единственной SHA-256 для бинарника'
    actual=$(sha256sum "$WORK/server" | awk '{print $1}')
    [ "$actual" = "$expected" ] || die 'SHA-256 скачанного бинарника не совпадает'
    chmod 700 "$WORK/server"
    # Also verifies CPU/kernel compatibility before stopping the installed service.
    generated=$("$WORK/server" -gen-obf-key) || die 'Бинарник не запускается на этом CPU/ядре'
    valid_key "$generated" || die 'Бинарник вернул некорректный ключ'
    [ -n "$KEY" ] || KEY=$generated
}

running() {
    [ -f "$PIDFILE" ] || return 1
    pid=$(cat "$PIDFILE")
    case "$pid" in ''|*[!0-9]*|0|1) return 1 ;; esac
    kill -0 "$pid" 2>/dev/null || return 1
    # Do not stop an unrelated process if the OS has reused the PID.
    [ -r "/proc/$pid/cmdline" ] || return 1
    tr '\000' '\n' < "/proc/$pid/cmdline" | grep -Fx "$BIN" >/dev/null
}

start_server() {
    if running; then printf 'taran-server уже работает (PID %s)\n' "$pid"; return 0; fi
    [ -x "$BIN" ] && [ -f "$CONF" ] || die 'Сначала выполни install'
    valid_key "$KEY" || die 'В конфигурации отсутствует ключ'
    # Keep only the previous session's log; avoid unlimited growth on each restart.
    [ ! -f "$LOG" ] || mv -f "$LOG" "$LOG.previous"
    nohup "$BIN" -listen "0.0.0.0:$LISTEN_PORT" -connect "$CONNECT" \
        -mode udp -obf-profile rtpopus3 -obf-key "$KEY" > "$LOG" 2>&1 < /dev/null &
    printf '%s\n' "$!" > "$PIDFILE"
    sleep 2
    if running; then printf 'taran-server запущен (PID %s)\n' "$pid"; return 0; fi
    printf 'Не удалось запустить сервер. Лог: %s\n' "$LOG" >&2
    # Do not dump arguments or keys into installation errors.
    return 1
}

stop_server() {
    if running; then
        stop_pid=$pid
        kill "$stop_pid"
        tries=0
        while running; do
            tries=$((tries + 1))
            [ "$tries" -lt 10 ] || { printf 'Сервер не остановился\n' >&2; return 1; }
            sleep 1
        done
        printf 'taran-server остановлен\n'
    fi
    rm -f "$PIDFILE"
}

show_key() {
    [ -f "$CONF" ] || die 'Сначала выполни install'
    printf '\nСервер: %s:%s\nWireGuard-бэкенд: %s\nРежим: UDP\nОбфускация: rtpopus3\nКлюч: %s\n' \
        "$PUBLIC_HOST" "$LISTEN_PORT" "$CONNECT" "$KEY"
    printf 'В Android можно использовать Relay или Direct; для Relay нужна ссылка на звонок.\n'
}

write_init() {
    mkdir -p "$INIT_DIR"
    init_tmp=$(mktemp "$INIT_DIR/.taran-init.XXXXXX")
    {
        printf '#!/bin/sh\n# managed-by: taran-entware\n'
        printf "export TARAN_PREFIX='%s'\nexport TARAN_INIT_DIR='%s'\n" "$PREFIX" "$INIT_DIR"
        # A bare init-script invocation must start the service, never reinstall it.
        printf '[ "$#" -gt 0 ] || set -- start\n'
        printf 'exec sh "%s" "$@"\n' "$MANAGER"
    } > "$init_tmp"
    chmod 700 "$init_tmp"
    mv -f "$init_tmp" "$INIT"
}

set_autostart() {
    [ -x "$MANAGER" ] && [ -f "$CONF" ] || die 'Сначала выполни install'
    if [ -e "$INIT" ] && ! grep -q '^# managed-by: taran-entware$' "$INIT"; then
        die 'Файл автозапуска уже существует и создан не этим скриптом'
    fi
    AUTOSTART=$1
    if [ "$AUTOSTART" = 1 ]; then write_init; else rm -f "$INIT"; fi
    conf_tmp=$(mktemp "$PREFIX/.conf.XXXXXX")
    sed '/^AUTOSTART=/d' "$CONF" > "$conf_tmp"
    printf "AUTOSTART='%s'\n" "$AUTOSTART" >> "$conf_tmp"
    chmod 600 "$conf_tmp"
    mv -f "$conf_tmp" "$CONF"
    if [ "$AUTOSTART" = 1 ]; then
        printf 'Автозапуск включён: %s\n' "$INIT"
    else
        printf 'Автозапуск отключён; текущий процесс продолжает работать\n'
    fi
}

install_server() {
    [ "$(id -u)" -eq 0 ] || die 'Запусти установку от root в SSH Entware'
    [ "$(uname -s)" = Linux ] || die 'Установка предназначена для Linux / Entware'
    [ -f "$INSTALLER" ] || die 'Сначала сохрани скрипт в файл, затем запусти через sh'
    command -v sha256sum >/dev/null 2>&1 || die 'Не найдена команда sha256sum'
    [ ! -f "$PREFIX/install.conf" ] || die 'Здесь уже установлен VPS-вариант; используй отдельный TARAN_PREFIX'
    if [ "$AUTOSTART" = 1 ] && [ -e "$INIT" ] && ! grep -q '^# managed-by: taran-entware$' "$INIT"; then
        die 'Файл автозапуска уже существует и создан не этим скриптом'
    fi
    mkdir -p "$PREFIX"
    chmod 700 "$PREFIX"
    WORK=$(mktemp -d "$PREFIX/.install.XXXXXX")
    trap 'rm -f "$WORK/server" "$WORK/checksums.txt" "$WORK/server.old" "$WORK/conf.old" "$WORK/manager"; rmdir "$WORK"' EXIT
    download_server
    was_running=0
    if running; then was_running=1; fi
    [ ! -f "$BIN" ] || cp "$BIN" "$WORK/server.old"
    [ ! -f "$CONF" ] || cp "$CONF" "$WORK/conf.old"
    stop_server
    mv -f "$WORK/server" "$BIN"
    {
        printf "LISTEN_PORT='%s'\nCONNECT='%s'\nPUBLIC_HOST='%s'\n" "$LISTEN_PORT" "$CONNECT" "$PUBLIC_HOST"
        printf "KEY='%s'\nVERSION='%s'\nARCH='%s'\nAUTOSTART='%s'\n" "$KEY" "$VERSION" "$ARCH" "$AUTOSTART"
    } > "$CONF"
    chmod 600 "$CONF"
    if ! start_server; then
        # Restore a previously managed installation if a new binary fails to bind/start.
        [ ! -f "$WORK/server.old" ] || mv -f "$WORK/server.old" "$BIN"
        if [ -f "$WORK/conf.old" ]; then mv -f "$WORK/conf.old" "$CONF"; fi
        if [ "$was_running" = 1 ]; then load_config; start_server || true; fi
        die 'Запуск не удался. Проверь лог и занятость порта; ручной экземпляр нужно остановить отдельно'
    fi
    # Save the manager only after a successful start. This also supports repeat installs.
    cp "$INSTALLER" "$WORK/manager"
    chmod 700 "$WORK/manager"
    mv -f "$WORK/manager" "$MANAGER"
    if [ "$AUTOSTART" = 1 ]; then
        write_init
        printf 'Автозапуск: %s\n' "$INIT"
    elif [ -f "$INIT" ] && grep -q '^# managed-by: taran-entware$' "$INIT"; then
        rm -f "$INIT"
    fi
    show_key
    printf '\nУправление: sh %s {start|stop|restart|status|enable|disable|key|logs}\n' "$MANAGER"
    printf 'Разреши входящий UDP %s на Keenetic, если правило ещё не создано.\n' "$LISTEN_PORT"
}

usage() {
    cat <<'EOF'
Использование: sh install-entware.sh [install] [параметры]
  --connect HOST:PORT   существующий WireGuard (default 127.0.0.1:41495)
  --listen-port PORT    внешний UDP-порт taran (default 53530)
  --host DNS           адрес для вывода (default slezyistal.netcraze.link)
  --key HEX            сохранить существующий ключ; иначе сгенерировать при первой установке
  --version TAG        версия релиза (default latest; пример v4.1.0)
  --arch ARCH          архитектура ассета (обычно определяется автоматически)
  --no-autostart       не добавлять службу автозапуска
  --autostart          включить автозапуск (в том числе при повторной установке)
Команды: start, stop, restart, status, enable, disable, key, logs.
enable/disable управляют автозапуском без запуска/остановки текущего процесса.
Ссылки taran:// не генерируются.
EOF
}

main() {
    paths
    load_config
    action=${1:-install}
    [ "$#" -eq 0 ] || shift
    # rc.unslung can also send these service actions.
    case "$action" in check) action=start ;; kill) action=stop ;; reconfigure) action=restart ;; esac
    case "$action" in
        -h|--help|help) usage; return ;;
        install) ;;
        start|stop|restart|status|enable|disable|key|logs)
            [ "$#" -eq 0 ] || die 'Параметры доступны только для install'
            case "$action" in
                start) start_server ;;
                stop) stop_server ;;
                restart) stop_server; start_server ;;
                enable) set_autostart 1 ;;
                disable) set_autostart 0 ;;
                status) if running; then printf 'Работает (PID %s)\n' "$pid"; else printf 'Остановлен\n'; return 1; fi ;;
                key) show_key ;;
                logs) tail -n 80 "$LOG" ;;
            esac
            return ;;
        --*) set -- "$action" "$@" ;;
        *) die 'Неизвестная команда; см. --help' ;;
    esac
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --no-autostart) AUTOSTART=0; shift; continue ;;
            --autostart) AUTOSTART=1; shift; continue ;;
            --connect|--listen-port|--host|--key|--version|--arch)
                [ "$#" -ge 2 ] || die "Нет значения для $1"
                case "$1" in
                    --connect) CONNECT=$2 ;; --listen-port) LISTEN_PORT=$2 ;; --host) PUBLIC_HOST=$2 ;;
                    --key) KEY=$2 ;; --version) VERSION=$2 ;; --arch) ARCH=$2 ;;
                esac ;;
            *) die "Неизвестный параметр: $1" ;;
        esac
        shift 2
    done
    validate
    install_server
}

if [ "${TARAN_ENTWARE_SOURCE_ONLY:-0}" != 1 ]; then main "$@"; fi
