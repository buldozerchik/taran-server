#!/bin/sh
# Isolated installer checks: no router, downloads, root privileges or live VPN needed.
set -eu
SCRIPT=$(cd "$(dirname "$0")/.." && pwd)/install-entware.sh
ROOT=$(mktemp -d)
trap 'rm -rf "$ROOT"' EXIT
export TARAN_ENTWARE_SOURCE_ONLY=1
. "$SCRIPT"

assert() { "$@" || { printf 'FAIL: %s\n' "$*" >&2; exit 1; }; }
setup() {
    PREFIX=$ROOT/$1/prefix
    INIT_DIR=$ROOT/$1/init
    paths
    load_config
    mkdir -p "$PREFIX"
    FAKE_KEY=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
    BAD_HASH=0
    START_FAIL=0
    ARCH=arm64
    VERSION=v4.1.0
    # Installation normally copies itself; in these tests $0 is the test driver.
    INSTALLER=$SCRIPT
}

# Only the host/root probe and downloads are mocked. Binary checksum and execution are real.
id() { printf '0\n'; }
uname() { case "$1" in -s) printf 'Linux\n' ;; -m) printf '%s\n' "${CPU:-aarch64}" ;; esac; }
fetch() {
    case "$1" in
        */checksums.txt)
            sum=$(sha256sum "$WORK/server" | awk '{print $1}')
            [ "$BAD_HASH" = 0 ] || sum=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
            printf '%s  server-linux-%s\n' "$sum" "$ARCH" > "$2" ;;
        *) printf '#!/bin/sh\nprintf "%%s\\n" "%s"\n' "$FAKE_KEY" > "$2" ;;
    esac
}
running() { [ -f "$PREFIX/mock.running" ]; }
stop_server() { rm -f "$PREFIX/mock.running"; }
start_server() {
    if [ "$START_FAIL" = 1 ]; then START_FAIL=0; return 1; fi
    : > "$PREFIX/mock.running"
}

test_defaults() {
    setup defaults
    assert test "$LISTEN_PORT" = 53530
    assert test "$CONNECT" = 127.0.0.1:41495
    assert valid_port 65535
    assert valid_key "$FAKE_KEY"
    assert test "$(server_asset)" = server-linux-arm64
    for bad in 0 65536 053530 '1;id'; do
        if valid_port "$bad"; then exit 1; fi
    done
    for bad in '' xyz "$FAKE_KEY$FAKE_KEY"; do
        if valid_key "$bad"; then exit 1; fi
    done
    ARCH=; CPU=mips
    od() { printf '0001\n'; }
    assert test "$(server_asset)" = server-linux-mipsle-softfloat
    od() { printf '0100\n'; }
    assert test "$(server_asset)" = server-linux-mips-softfloat
    CONNECT='localhost:41495;touch /tmp/not-allowed'
    if (validate) >/dev/null 2>&1; then exit 1; fi
}

test_install_and_repeat() {
    setup repeat
    install_server > "$PREFIX/output"
    assert test -f "$CONF"
    assert test -x "$INIT"
    assert test -x "$MANAGER"
    assert cmp -s "$SCRIPT" "$MANAGER"
    assert grep -q "$FAKE_KEY" "$PREFIX/output"
    assert grep -q '53530' "$CONF"
    assert grep -q 'rtpopus3' "$PREFIX/output"
    original=$KEY
    FAKE_KEY=cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc
    load_config
    install_server > "$PREFIX/output"
    assert test "$KEY" = "$original"
    AUTOSTART=0
    install_server > "$PREFIX/output"
    assert test ! -e "$INIT"
}

test_bad_download_keeps_install() {
    setup checksum
    install_server > "$PREFIX/output"
    before=$(sha256sum "$BIN" "$CONF")
    BAD_HASH=1
    if (install_server) > "$PREFIX/error" 2>&1; then exit 1; fi
    assert test "$(sha256sum "$BIN" "$CONF")" = "$before"
    assert test -f "$PREFIX/mock.running"
}

test_failed_restart_rolls_back() {
    setup rollback
    install_server > "$PREFIX/output"
    before=$(sha256sum "$BIN" "$CONF")
    FAKE_KEY=dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd
    START_FAIL=1
    if (install_server) > "$PREFIX/error" 2>&1; then exit 1; fi
    assert test "$(sha256sum "$BIN" "$CONF")" = "$before"
    assert test -f "$PREFIX/mock.running"
}

test_existing_key() {
    setup existing
    KEY=eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee
    install_server > "$PREFIX/output"
    assert grep -q "$KEY" "$CONF"
    assert grep -q "$KEY" "$PREFIX/output"
}

test_foreign_init() {
    setup foreign
    mkdir -p "$INIT_DIR"
    printf '# someone else\n' > "$INIT"
    if (install_server) > "$PREFIX/error" 2>&1; then exit 1; fi
    assert grep -q 'someone else' "$INIT"
    assert test ! -f "$BIN"
}

test_process_lifecycle() {
    # Restore the real process-management functions for this scenario.
    . "$SCRIPT"
    setup lifecycle
    foreign_pid=
    trap 'stop_server >/dev/null 2>&1 || true; [ -z "$foreign_pid" ] || kill "$foreign_pid" 2>/dev/null || true' EXIT
    cat > "$BIN" <<'EOF'
#!/bin/sh
trap 'exit 0' TERM INT
while :; do sleep 1; done
EOF
    chmod 700 "$BIN"
    KEY=$FAKE_KEY
    printf "KEY='%s'\n" "$KEY" > "$CONF"
    start_server > "$PREFIX/output"
    assert running
    first_pid=$(cat "$PIDFILE")
    start_server >> "$PREFIX/output"
    assert test "$(cat "$PIDFILE")" = "$first_pid"
    stop_server >> "$PREFIX/output"
    assert test ! -f "$PIDFILE"
    # An unrelated process referenced by a stale PID file must survive stop.
    sleep 60 &
    foreign_pid=$!
    printf '%s\n' "$foreign_pid" > "$PIDFILE"
    if running; then exit 1; fi
    stop_server >> "$PREFIX/output"
    assert kill -0 "$foreign_pid"
}

for check in test_defaults test_install_and_repeat test_bad_download_keeps_install test_failed_restart_rolls_back test_existing_key test_foreign_init test_process_lifecycle; do
    ( "$check" )
    printf 'PASS %s\n' "$check"
done
