#!/bin/sh
set -eu

PROJECT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
TEST_COUNT=0

fail_test() {
    printf 'FAIL: %s\n' "$1" >&2
    exit 1
}

assert_equal() {
    expected=$1
    actual=$2
    message=$3
    TEST_COUNT=$((TEST_COUNT + 1))
    [ "$expected" = "$actual" ] || \
        fail_test "$message: expected=$expected actual=$actual"
}

assert_contains() {
    text=$1
    expected=$2
    message=$3
    TEST_COUNT=$((TEST_COUNT + 1))
    printf '%s' "$text" | grep -F "$expected" >/dev/null || \
        fail_test "$message"
}

assert_not_contains() {
    text=$1
    unexpected=$2
    message=$3
    TEST_COUNT=$((TEST_COUNT + 1))
    if printf '%s' "$text" | grep -F "$unexpected" >/dev/null; then
        fail_test "$message"
    fi
}

assert_true() {
    message=$1
    shift
    TEST_COUNT=$((TEST_COUNT + 1))
    "$@" || fail_test "$message"
}

assert_false() {
    message=$1
    shift
    TEST_COUNT=$((TEST_COUNT + 1))
    if "$@"; then
        fail_test "$message"
    fi
}

PROGRAM='router-provisioner'
VERSION='2.17.0'
DRY_RUN=0
ASSUME_YES=0
DIAGNOSE_ONLY=0
TMP_DIR=''
CONFIG_BACKUP=''

# shellcheck source=../lib/common.sh
. "$PROJECT_DIR/lib/common.sh"
# shellcheck source=../lib/system.sh
. "$PROJECT_DIR/lib/system.sh"
# shellcheck source=../lib/netshift.sh
. "$PROJECT_DIR/lib/netshift.sh"
# shellcheck source=../lib/youtubeunblock.sh
. "$PROJECT_DIR/lib/youtubeunblock.sh"
# shellcheck source=../lib/adblock.sh
. "$PROJECT_DIR/lib/adblock.sh"
# shellcheck source=../lib/pinning.sh
. "$PROJECT_DIR/lib/pinning.sh"
# shellcheck source=../lib/lifecycle.sh
. "$PROJECT_DIR/lib/lifecycle.sh"
# shellcheck source=../lib/hub.sh
. "$PROJECT_DIR/lib/hub.sh"

test_hub_page_is_wired_into_the_stack() {
    caddy=$(cat "$PROJECT_DIR/server/deploy/Caddyfile")
    compose=$(cat "$PROJECT_DIR/server/deploy/compose.yaml")
    envex=$(cat "$PROJECT_DIR/server/deploy/env.example")
    assert_contains "$caddy" 'path /hub/metrics /hub/metrics/*' \
        'the subpaths of metrics are closed too'
    assert_contains "$caddy" 'not method POST' \
        'routers still deliver their reports to /hub/metrics/<label>'
    assert_contains "$caddy" 'redir /hub /hub/ 308' \
        'the address without a trailing slash reaches the page'
    assert_contains "$caddy" 'handle @metrics {' \
        'metrics are answered in Caddy, not proxied'
    # Caddy picks the first matching handle, so the closed paths must precede
    # the proxy and the catch-all or the closing is dead text. Read each
    # block's first body line and the line numbers with plain awk.
    caddyfile="$PROJECT_DIR/server/deploy/Caddyfile"
    layout=$(awk '
        /^\thandle @metrics \{$/ { m = NR; getline; mb = $1 " " $2 }
        /^\thandle \/favicon.ico \{$/ { f = NR; getline; fb = $1 " " $2 }
        /^\thandle_path \/hub\/\* \{$/ { p = NR }
        /^\thandle \{$/ { c = NR }
        END {
            print mb; print fb
            print (m && f && p && c && m < p && f < c && p < c) ? "ordered" : "misordered"
        }' "$caddyfile")
    assert_equal 'respond 404
respond 204
ordered' "$layout" \
        'metrics 404 and favicon 204 sit before the proxy and catch-all'
    assert_contains "$caddy" 'handle /favicon.ico' \
        'favicon is answered so the catch-all 404 does not feed fail2ban'
    assert_contains "$compose" 'HUB_ADMIN_PASSWORD_HASH' \
        'the hub receives the admin password hash'
    assert_contains "$compose" 'hub-ui.html:/app/hub-ui.html:ro' \
        'the page is mounted read-only next to the hub'
    assert_contains "$envex" 'HUB_ADMIN_PASSWORD_HASH=' \
        'env.example documents the hash'
    assert_contains "$envex" 'router-hub.py --hash-password' \
        'env.example says how to get the hash'
    assert_equal '2.33.0' "$(cat "$PROJECT_DIR/VERSION")" 'version is bumped'
    assert_contains "$(cat "$PROJECT_DIR/CHANGELOG.md")" '## [2.31.0]' \
        'changelog has the release'
}

test_hub_enroll_token_is_extracted() {
    token='jwd5QZS9XqNejWRAoc5Tqg'
    assert_equal "$token" "$(extract_enroll_token "$token")" \
        'a bare code is taken as is'
    assert_equal "$token" "$(extract_enroll_token \
        "uclient-fetch -4 -q -O- https://anfisson.duckdns.org/hub/enroll/$token | sh")" \
        'the code is pulled out of a pasted command'
    assert_false 'a word is not a code' extract_enroll_token 'да'
    assert_false 'a short string is not a code' extract_enroll_token 'abc'
    assert_false 'a command is not a code' extract_enroll_token 'rm -rf /'

    dir=$(mktemp -d)
    printf '#!/bin/ash\nset -e\ncat > /etc/router-provisioner/hub.conf <<EOF\n' \
        > "$dir/good"
    printf '<html>\n' > "$dir/html"
    assert_true 'a genuine enrol script is accepted' \
        enroll_script_ok "$dir/good"
    assert_false 'an html page is refused' enroll_script_ok "$dir/html"
    rm -rf "$dir"
}

test_hub_step_never_aborts_the_run() {
    main_sh=$(cat "$PROJECT_DIR/lib/main.sh")
    hub_sh=$(cat "$PROJECT_DIR/lib/hub.sh")
    launcher=$(cat "$PROJECT_DIR/router-provisioner.sh")
    # The call sits right between the closing fi of the NetShift block and the
    # final report, so it runs with or without NetShift.
    order=$(grep -B2 -A2 '^    configure_hub$' "$PROJECT_DIR/lib/main.sh" | \
        tr -d ' \n')
    assert_equal 'ficonfigure_hubprint_final_report' "$order" \
        'configure_hub runs after the NetShift block and before the report'
    assert_contains "$main_sh" '    configure_hub' 'main calls configure_hub'
    assert_not_contains "$hub_sh" 'fatal' 'the hub step never aborts the run'
    assert_contains "$launcher" 'lifecycle hub main' \
        'the launcher downloads the hub module'
}

test_version_comparison() {
    assert_true 'newer OpenWrt must pass' \
        version_ge '25.12.5' '24.10.0'
    assert_true 'equal version must pass' \
        version_ge '24.10.0' '24.10.0'
    assert_false 'older OpenWrt must fail' \
        version_ge '23.05.5' '24.10.0'
}

test_public_key_validation() {
    assert_true 'ed25519 key must pass' \
        valid_public_key 'ssh-ed25519 AAAAC3Nza example'
    assert_false 'private key must fail' \
        valid_public_key '-----BEGIN OPENSSH PRIVATE KEY-----'
}

test_fetcher_selection() {
    fixture=$(mktemp -d)
    mkdir -p "$fixture/bin"
    cat > "$fixture/bin/uclient-fetch" <<'EOF_FETCH'
#!/bin/sh
while [ "$#" -gt 0 ]; do
    if [ "$1" = '-O' ]; then
        destination=$2
        break
    fi
    shift
done
printf 'ok' > "$destination"
EOF_FETCH
    chmod +x "$fixture/bin/uclient-fetch"

    PATH="$fixture/bin:$PATH" \
        fetch_to_file 'https://example.test/file' "$fixture/result"
    assert_equal 'ok' "$(cat "$fixture/result")" \
        'uclient-fetch invocation is incorrect'
    rm -rf "$fixture"
}

test_fetcher_prefers_ipv4_then_falls_back() {
    fixture=$(mktemp -d)
    mkdir -p "$fixture/bin"

    # Records every invocation and fails the -4 attempt, the way a router
    # without an IPv6 route fails the AAAA connection with EPERM.
    cat > "$fixture/bin/uclient-fetch" <<'EOF_FETCH'
#!/bin/sh
forced=0
destination=''
for argument in "$@"; do
    [ "$argument" = '-4' ] && forced=1
done
printf '%s\n' "$forced" >> "$FETCH_LOG"
[ "$forced" -eq 1 ] && exit 1
while [ "$#" -gt 0 ]; do
    if [ "$1" = '-O' ]; then
        destination=$2
        break
    fi
    shift
done
printf 'fallback' > "$destination"
EOF_FETCH
    chmod +x "$fixture/bin/uclient-fetch"

    FETCH_LOG="$fixture/log"
    export FETCH_LOG
    : > "$FETCH_LOG"

    PATH="$fixture/bin:$PATH" \
        fetch_to_file 'https://example.test/file' "$fixture/result"

    assert_equal '1' "$(head -n 1 "$FETCH_LOG")" \
        'IPv4 must be forced on the first attempt'
    assert_equal '0' "$(sed -n '2p' "$FETCH_LOG")" \
        'a failed IPv4 attempt must fall back to the unforced call'
    assert_equal 'fallback' "$(cat "$fixture/result")" \
        'the fallback attempt must still produce the file'

    unset FETCH_LOG
    rm -rf "$fixture"
}

test_uplink_detection_is_interface_agnostic() {
    fixture=$(mktemp -d)
    mkdir -p "$fixture/bin"

    # A Wi-Fi client uplink: the device is phy1-sta0, not "wan". This is the
    # layout that made the hardcoded wan check time out on a real router.
    cat > "$fixture/bin/ip" <<'EOF_IP'
#!/bin/sh
printf 'default via 192.168.1.1 dev phy1-sta0  src 192.168.1.144 \n'
printf '192.168.1.0/24 dev br-lan scope link  src 10.65.77.1 \n'
EOF_IP
    chmod +x "$fixture/bin/ip"

    assert_equal 'phy1-sta0' \
        "$(PATH="$fixture/bin:$PATH" default_route_device)" \
        'the default route device must be detected for a Wi-Fi client uplink'

    PATH="$fixture/bin:$PATH" assert_true 'wait_for_wan must accept any uplink' \
        wait_for_wan 2

    cat > "$fixture/bin/ip" <<'EOF_IP_EMPTY'
#!/bin/sh
exit 0
EOF_IP_EMPTY
    chmod +x "$fixture/bin/ip"

    assert_equal '' "$(PATH="$fixture/bin:$PATH" default_route_device)" \
        'no default route must yield an empty device'

    rm -rf "$fixture"
}

test_dry_run_redacts_subscriptions() {
    fixture=$(mktemp -d)
    TMP_DIR=$fixture
    DIRECT_LIST="$fixture/direct.lst"
    DRY_RUN=1
    ASSUME_YES=1

    uci() {
        return 0
    }

    secret='https://example.test/private-token'
    output=$(printf '%s\n' "$secret" | configure_netshift 2>&1)

    assert_not_contains "$output" "$secret" \
        'subscription URL leaked into output'
    assert_contains "$output" '[REDACTED]' \
        'redacted subscription marker is missing'

    unset -f uci 2>/dev/null || true
    DRY_RUN=0
    ASSUME_YES=0
    TMP_DIR=''
    rm -rf "$fixture"
}

test_guarded_boot_contract() {
    source=$(cat "$PROJECT_DIR/runtime/router-provisioner-netshift-start")
    lifecycle=$(cat "$PROJECT_DIR/lib/lifecycle.sh")

    assert_contains "$source" 'uplink not reachable after 240 seconds' \
        'uplink readiness timeout is missing'
    assert_not_contains "$source" 'network.interface.wan' \
        'the uplink must not be hardcoded to an interface named wan'
    # A default route can point at the LAN bridge seconds into boot, so
    # readiness must be proven by an actual download, not by the route alone.
    assert_contains "$source" 'verifying reachability' \
        'a bare default route must not be trusted as a ready uplink'
    assert_contains "$source" 'ping -c 1 -W 2' \
        'reachability must be proved against a literal address'
    # A stop after list_update wipes /tmp/sing-box/rulesets, and the next
    # start skips regenerating them on an unchanged config hash.
    assert_not_contains "$source" 'prepare_lists' \
        'the extra stop/list_update dance destroys the local rule-set files'
    assert_contains "$source" 'first start failed; retrying once' \
        'bounded second attempt is missing'
    assert_contains "$source" \
        'stopping it to restore ordinary DNS and routing' \
        'fail-open cleanup is missing'
    assert_contains "$lifecycle" '/etc/init.d/netshift disable' \
        'native NetShift boot must be disabled'
    assert_contains "$lifecycle" 'START=99' \
        'guard service must start after ordinary network services'
    # NetShift's own subscription cron lands on :17 for every interval it
    # offers; two updaters rewriting the same cache collide there.
    assert_not_contains "$lifecycle" "printf '17 * * * * " \
        'the refresh cron must not share a minute with NetShift own updater'
}

test_refresh_contract() {
    source=$(cat "$PROJECT_DIR/runtime/router-provisioner-netshift-refresh")

    assert_contains "$source" 'cp -a /etc/netshift/subscriptions' \
        'refresh must back up subscription cache'
    assert_contains "$source" 'restoring previous cache' \
        'refresh rollback is missing'
    assert_contains "$source" 'service remains stopped' \
        'failed rollback must leave a safe stopped state'
}

test_launcher_preserves_interactive_stdin() {
    source=$(cat "$PROJECT_DIR/router-provisioner.sh")

    assert_contains "$source" 'Не используйте curl | sh.' \
        'launcher must explain why pipe execution is unsupported'
    assert_contains "$source" \
        'exec /bin/sh "$RUNTIME_DIR/main.sh" "$@"' \
        'launcher must execute the runtime file and forward arguments'
    assert_contains "$source" 'runtime/$helper' \
        'launcher must download lifecycle runtime helpers'
}

test_netshift_upgrades_to_latest() {
    fixture=$(mktemp -d)
    TMP_DIR=$fixture

    netshift_installed_version() {
        printf '%s\n' "$STUB_INSTALLED_VERSION"
    }
    github_latest_tag() {
        printf '%s\n' "$STUB_LATEST_TAG"
    }
    fetch_to_file() {
        printf 'exit 0\n' > "$2"
    }

    STUB_INSTALLED_VERSION='0.9.6'
    STUB_LATEST_TAG='0.9.6'
    output=$(install_netshift 2>&1)
    assert_contains "$output" 'NetShift уже последней версии.' \
        'up-to-date NetShift must not be reinstalled'

    STUB_LATEST_TAG='v0.9.7'
    DRY_RUN=1
    output=$(install_netshift 2>&1)
    assert_contains "$output" 'обновил бы NetShift до 0.9.7' \
        'outdated NetShift must be upgraded to the latest release'
    DRY_RUN=0

    STUB_INSTALLED_VERSION=''
    DRY_RUN=1
    output=$(install_netshift 2>&1)
    assert_contains "$output" 'установщик NetShift был бы запущен' \
        'missing NetShift must be installed'
    DRY_RUN=0

    unset -f netshift_installed_version github_latest_tag fetch_to_file
    TMP_DIR=''
    rm -rf "$fixture"
}

test_github_asset_selection() {
    fixture=$(mktemp -d)
    TMP_DIR=$fixture

    cat > "$fixture/gh-release-$(cache_key 'Waujito/youtubeUnblockv1.3.1').json" \
        <<'EOF_RELEASE'
{"assets":[
{"browser_download_url":"https://example.test/luci-app-youtubeUnblock-1.3.1-1-abc.apk"},
{"browser_download_url":"https://example.test/youtubeUnblock-1.3.1-1-abc-aarch64_generic-openwrt-24.10.ipk"},
{"browser_download_url":"https://example.test/youtubeUnblock-1.3.1-1-abc-aarch64_generic-openwrt-25.12.apk"},
{"browser_download_url":"https://example.test/youtubeUnblock-1.3.1-1-abc-mipsel_24kc-openwrt-25.12.apk"}
]}
EOF_RELEASE

    url=$(github_asset_url 'Waujito/youtubeUnblock' 'v1.3.1' \
        '/youtubeUnblock-[^/]*-aarch64_generic-openwrt-[^/]*\.apk$')
    assert_equal \
        'https://example.test/youtubeUnblock-1.3.1-1-abc-aarch64_generic-openwrt-25.12.apk' \
        "$url" 'apk asset for the running architecture must be selected'

    url=$(github_asset_url 'Waujito/youtubeUnblock' 'v1.3.1' \
        '/youtubeUnblock-[^/]*-aarch64_generic-openwrt-[^/]*\.ipk$')
    assert_equal \
        'https://example.test/youtubeUnblock-1.3.1-1-abc-aarch64_generic-openwrt-24.10.ipk' \
        "$url" 'ipk asset for the running architecture must be selected'

    assert_false 'unknown architecture must not resolve an asset' \
        github_asset_url 'Waujito/youtubeUnblock' 'v1.3.1' \
        '/youtubeUnblock-[^/]*-powerpc_missing-openwrt-[^/]*\.apk$'

    TMP_DIR=''
    rm -rf "$fixture"
}

test_youtubeunblock_matches_reference() {
    DRY_RUN=1

    uci() {
        return 0
    }

    output=$(configure_youtubeunblock 2>&1)

    assert_contains "$output" 'youtubeUnblock.youtubeUnblock.queue_num=537' \
        'nfqueue number must match the reference router'
    assert_contains "$output" \
        'youtubeUnblock.youtubeUnblock.packet_mark=32768' \
        'packet mark must match the reference router'
    assert_contains "$output" 'conf_strat=ui_flags' \
        'configuration strategy must match the reference router'
    assert_contains "$output" 'faking_strategy=pastseq' \
        'faking strategy must match the reference router'
    assert_contains "$output" 'sni_domains=googlevideo.com' \
        'googlevideo.com must be handled by youtubeUnblock'
    assert_contains "$output" 'sni_domains=l.google.com' \
        'the full reference SNI domain list must be written'
    assert_contains "$output" 'udp_filter_quic=parse' \
        'QUIC filtering must match the reference router'

    unset -f uci 2>/dev/null || true
    DRY_RUN=0
}

test_netshift_settings_match_reference() {
    fixture=$(mktemp -d)
    TMP_DIR=$fixture
    DIRECT_LIST="$fixture/direct.lst"
    DRY_RUN=1
    ASSUME_YES=1

    uci() {
        return 0
    }

    output=$(printf 'https://example.test/sub\n' | configure_netshift 2>&1)

    assert_contains "$output" 'netshift.settings.dns_type=doh' \
        'DNS type must match the reference router'
    assert_contains "$output" \
        'netshift.settings.dns_server=dns.adguard-dns.com' \
        'DNS server must match the reference router'
    assert_contains "$output" 'netshift.VPN.subscription_insecure=0' \
        'NetShift only knows subscription_insecure, not the *_allow_* spelling'
    assert_not_contains "$output" 'subscription_allow_insecure' \
        'the unsupported subscription option must be gone'
    assert_not_contains "$output" 'netshift.settings.global_proxy' \
        'global_proxy is a per-section option, not a settings option'
    assert_contains "$output" 'netshift.settings.exclude_bittorrent=1' \
        'BitTorrent must bypass the tunnel'

    unset -f uci 2>/dev/null || true
    DRY_RUN=0
    ASSUME_YES=0
    TMP_DIR=''
    rm -rf "$fixture"
}

test_subscription_is_optional() {
    fixture=$(mktemp -d)
    TMP_DIR=$fixture
    ASSUME_YES=0

    # Redirect from a file rather than a pipe: a pipe would run the function
    # in a subshell and SUBSCRIPTION_COUNT would never reach this scope.
    printf '\n' > "$fixture/empty"
    read_subscriptions > "$fixture/out" 2>&1 < "$fixture/empty"
    output=$(cat "$fixture/out")

    assert_equal '0' "$SUBSCRIPTION_COUNT" \
        'an empty answer must leave no subscriptions'
    assert_contains "$output" 'NetShift настроен, но запускаться не будет' \
        'the user must be told NetShift stays stopped'
    assert_contains "$output" 'LuCI' \
        'the user must be told where to add the subscription later'

    printf 'https://example.test/a\nhttps://example.test/b\n' > "$fixture/two"
    read_subscriptions > "$fixture/out" 2>&1 < "$fixture/two"
    output=$(cat "$fixture/out")

    assert_equal '2' "$SUBSCRIPTION_COUNT" \
        'two subscriptions must be accepted'
    assert_not_contains "$output" 'example.test' \
        'subscription URLs must never be echoed'

    SUBSCRIPTION_COUNT=0
    SUBSCRIPTIONS=''
    TMP_DIR=''
    rm -rf "$fixture"
}

test_repeated_paste_is_refused() {
    fixture=$(mktemp -d)
    TMP_DIR=$fixture
    ASSUME_YES=0

    assert_true 'a URL pasted twice must be caught' \
        repeated_paste 'https://example.test/ahttps://example.test/a'
    assert_true 'a DoH address pasted twice must be caught' \
        repeated_paste 'd.adguard-dns.com/dns-query/idhttps://d.adguard-dns.com/dns-query/id'
    assert_false 'a single URL must pass' \
        repeated_paste 'https://example.test/a'
    assert_false 'a single DoH address without a scheme must pass' \
        repeated_paste 'd.adguard-dns.com/dns-query/id'

    # The glued answer is asked again under the same number, not counted.
    printf 'https://example.test/ahttps://example.test/a\nhttps://example.test/a\n\n' \
        > "$fixture/glued"
    read_subscriptions > "$fixture/out" 2>&1 < "$fixture/glued"
    output=$(cat "$fixture/out")

    assert_equal '1' "$SUBSCRIPTION_COUNT" \
        'only the clean paste must be accepted'
    assert_equal 'https://example.test/a' "$SUBSCRIPTIONS" \
        'the accepted subscription must be the single copy'
    assert_contains "$output" 'несколько раз подряд' \
        'the user must be told the paste was repeated'
    assert_not_contains "$output" 'example.test' \
        'subscription URLs must never be echoed'

    SUBSCRIPTION_COUNT=0
    SUBSCRIPTIONS=''
    TMP_DIR=''
    rm -rf "$fixture"
}

test_ssh_key_keeps_password_login() {
    fixture=$(mktemp -d)
    DRY_RUN=1
    ASSUME_YES=0
    SHADOW_FILE=$fixture/shadow
    printf 'root:$1$abc$def:19000:0:99999:7:::\n' > "$SHADOW_FILE"

    printf 'y\nssh-ed25519 AAAAC3Nza example\n22\n' > "$fixture/answers"
    configure_ssh > "$fixture/out" 2>&1 < "$fixture/answers"
    output=$(cat "$fixture/out")

    assert_contains "$output" 'PasswordAuth=on' \
        'adding a key must leave password login on'
    assert_contains "$output" 'RootPasswordAuth=on' \
        'adding a key must leave root password login on'
    assert_not_contains "$output" 'PasswordAuth=off' \
        'password login must stay on while root has a password'

    # A fresh OpenWrt root has no password, and Dropbear then lets anyone on
    # the LAN in. With a key, the door must be closed, not left open.
    printf 'root:::0:99999:7:::\n' > "$SHADOW_FILE"
    configure_ssh > "$fixture/out" 2>&1 < "$fixture/answers"
    output=$(cat "$fixture/out")

    assert_contains "$output" 'PasswordAuth=off' \
        'without a root password, a key must switch password login off'
    assert_not_contains "$output" 'PasswordAuth=on' \
        'an empty root password must never be left open to the LAN'
    assert_contains "$output" 'У root нет пароля' \
        'the owner must be told why password login is off'

    # Without a key, switching it off would lock the owner out: warn instead.
    printf 'y\n\n22\n' > "$fixture/answers"
    configure_ssh > "$fixture/out" 2>&1 < "$fixture/answers"
    output=$(cat "$fixture/out")

    assert_not_contains "$output" 'PasswordAuth=off' \
        'without a key, password login must not be switched off'
    assert_contains "$output" 'SSH пускает без пароля' \
        'the owner must be warned the router is open'

    assert_true 'a hashed root password must count' \
        sh -c 'printf "root:\$1\$a\$b:1::::::\n" > "$1"; SHADOW_FILE=$1; . "$2/lib/common.sh"; . "$2/lib/system.sh"; root_has_password' \
        _ "$fixture/s2" "$PROJECT_DIR"

    DRY_RUN=0
    SHADOW_FILE=''
    rm -rf "$fixture"
}

test_netshift_stays_stopped_without_subscription() {
    lifecycle=$(cat "$PROJECT_DIR/lib/netshift.sh")
    boot=$(cat "$PROJECT_DIR/runtime/router-provisioner-netshift-start")

    assert_contains "$lifecycle" 'Подписки нет, NetShift не запускается.' \
        'the installer must refuse to start NetShift without a subscription'
    assert_contains "$boot" 'no subscription configured' \
        'the boot guard must refuse to start NetShift without a subscription'
    assert_contains "$boot" 'netshift.VPN.subscription_url' \
        'the boot guard must read the subscription from UCI'
}

test_boot_guard_is_not_respawned() {
    lifecycle=$(cat "$PROJECT_DIR/lib/lifecycle.sh")

    assert_not_contains "$lifecycle" 'procd_set_param respawn' \
        'respawn restarts the one-shot helper forever and flaps NetShift'
    assert_contains "$lifecycle" 'One-shot boot task' \
        'the reason respawn is absent must stay documented'
}

test_adblock_defaults_to_adguard() {
    fixture=$(mktemp -d)
    TMP_DIR=$fixture
    DRY_RUN=1
    ASSUME_YES=1

    uci() {
        return 0
    }

    output=$(configure_adblock 2>&1)

    assert_contains "$output" 'netshift.settings.dns_type=doh' \
        'ad blocking must switch the upstream resolver to DoH'
    assert_contains "$output" '[REDACTED]' \
        'the resolver address must not be echoed'
    assert_contains "$output" 'через DNS не блокируется' \
        'in-stream video ads must be called out as not blocked'

    assert_true 'a personal AdGuard endpoint must be accepted' \
        valid_doh_url 'https://d.adguard-dns.com/dns-query/abc123'
    assert_true 'the public AdGuard endpoint must be accepted' \
        valid_doh_url "$ADGUARD_DEFAULT_DOH"
    assert_false 'a bare hostname must be rejected' \
        valid_doh_url 'dns.adguard-dns.com'
    assert_false 'a bootstrap IP must be rejected' \
        valid_doh_url '94.140.14.49'

    unset -f uci 2>/dev/null || true
    DRY_RUN=0
    ASSUME_YES=0
    TMP_DIR=''
    rm -rf "$fixture"
}

test_reconciliation_primitives_preserve_user_values() {
    fixture=$(mktemp -d)
    UCI_DB="$fixture/db"
    : > "$UCI_DB"
    DRY_RUN=0

    # Minimal stateful uci: enough to prove we read before writing.
    uci() {
        [ "$1" = '-q' ] && shift
        action=$1
        shift
        case "$action" in
            get)
                value=$(sed -n "s|^$1=||p" "$UCI_DB" | head -n 1)
                [ -n "$value" ] || return 1
                printf '%s\n' "$value"
                ;;
            set|add_list)
                key=${1%%=*}
                new=${1#*=}
                previous=$(sed -n "s|^$key=||p" "$UCI_DB" | head -n 1)
                grep -v "^$key=" "$UCI_DB" > "$UCI_DB.tmp" 2>/dev/null || true
                mv "$UCI_DB.tmp" "$UCI_DB"
                if [ "$action" = add_list ] && [ -n "$previous" ]; then
                    printf '%s=%s %s\n' "$key" "$previous" "$new" >> "$UCI_DB"
                else
                    printf '%s=%s\n' "$key" "$new" >> "$UCI_DB"
                fi
                ;;
            *) return 0 ;;
        esac
    }

    # The owner turned the global proxy off by hand; a re-run must not undo it.
    printf 'netshift.VPN.global_proxy=0\n' > "$UCI_DB"
    uci_set_default netshift.VPN.global_proxy 1
    assert_equal '0' "$(uci_value netshift.VPN.global_proxy)" \
        'an existing user value must survive a re-run'

    uci_set_default netshift.VPN.urltest_tolerance 50
    assert_equal '50' "$(uci_value netshift.VPN.urltest_tolerance)" \
        'a missing option must be filled in'

    # Correctness-critical options are repaired even when already set.
    printf 'netshift.settings.config_path=/wrong/path.json\n' >> "$UCI_DB"
    uci_set_required netshift.settings.config_path /etc/sing-box/config.json
    assert_equal '/etc/sing-box/config.json' \
        "$(uci_value netshift.settings.config_path)" \
        'a required option must be corrected'

    uci_add_list_once netshift.RU_DIRECT.community_lists youtube
    uci_add_list_once netshift.RU_DIRECT.community_lists youtube
    assert_equal 'youtube' \
        "$(uci_value netshift.RU_DIRECT.community_lists)" \
        'a list entry must not be added twice'

    unset -f uci 2>/dev/null || true
    rm -rf "$fixture"
}

test_uci_helpers_do_not_clobber_caller_variables() {
    fixture=$(mktemp -d)
    UCI_DB="$fixture/db"
    : > "$UCI_DB"
    DRY_RUN=0

    uci() {
        [ "$1" = '-q' ] && shift
        action=$1
        shift
        case "$action" in
            get)
                v=$(sed -n "s|^$1=||p" "$UCI_DB" | head -n 1)
                [ -n "$v" ] || return 1
                printf '%s\n' "$v"
                ;;
            set|add_list)
                printf '%s\n' "$1" >> "$UCI_DB"
                ;;
            *) return 0 ;;
        esac
    }

    # POSIX sh has no locals. A helper that assigns to "section", "option" or
    # "value" silently rewrites the caller's variable of the same name, and the
    # caller then builds nonsense keys out of it.
    section='@section[0]'
    option='keep-me'
    value='keep-me-too'
    type='keep-this'

    uci_ensure_section 'youtubeUnblock.youtubeUnblock' youtubeUnblock
    uci_set_default "youtubeUnblock.$section.name" 'Default section'
    uci_set_required "youtubeUnblock.$section.enabled" 1
    uci_add_list_once "youtubeUnblock.$section.sni_domains" youtube.com
    uci_delete "youtubeUnblock.$section.stale"

    assert_equal '@section[0]' "$section" \
        'uci helpers must not overwrite the caller section variable'
    assert_equal 'keep-me' "$option" \
        'uci helpers must not overwrite a caller variable named option'
    assert_equal 'keep-me-too' "$value" \
        'uci helpers must not overwrite a caller variable named value'
    assert_equal 'keep-this' "$type" \
        'uci helpers must not overwrite a caller variable named type'

    # The written keys must stay single-prefixed, not youtubeUnblock.<section>.
    assert_false 'a doubled config prefix means the section was clobbered' \
        grep -q 'youtubeUnblock\.youtubeUnblock\.youtubeUnblock' "$UCI_DB"

    unset -f uci 2>/dev/null || true
    unset section option value type 2>/dev/null || true
    rm -rf "$fixture"
}

test_configuration_is_reconciled_not_rewritten() {
    netshift=$(cat "$PROJECT_DIR/lib/netshift.sh")
    youtubeunblock=$(cat "$PROJECT_DIR/lib/youtubeunblock.sh")

    assert_not_contains "$netshift" 'uci_delete netshift.VPN' \
        'the VPN section must never be wiped'
    assert_not_contains "$netshift" 'uci_delete netshift.RU_DIRECT' \
        'the exclusion section must never be wiped'
    assert_contains "$netshift" 'find_exclusion_section' \
        'a renamed exclusion section must be reused, not duplicated'
    assert_not_contains "$youtubeunblock" 'remove_youtubeunblock_sections' \
        'the youtubeUnblock section must not be recreated from scratch'
    assert_contains "$youtubeunblock" 'remove_extra_youtubeunblock_sections' \
        'only duplicate youtubeUnblock sections may be removed'
}

test_declining_a_step_never_aborts_the_run() {
    entrypoint=$(cat "$PROJECT_DIR/lib/main.sh")
    netshift=$(cat "$PROJECT_DIR/lib/netshift.sh")
    youtubeunblock=$(cat "$PROJECT_DIR/lib/youtubeunblock.sh")

    # Every optional block is gated by a question and returns instead of exiting.
    assert_contains "$entrypoint" 'Установить и настроить NetShift?' \
        'NetShift installation must be a question'
    assert_contains "$entrypoint" 'Установить youtubeUnblock?' \
        'youtubeUnblock installation must be a question'
    assert_contains "$entrypoint" 'Установить сторожевой запуск' \
        'the guarded lifecycle must be a question'

    # A failed component must report and return, never kill the whole run.
    assert_not_contains "$netshift" "fatal 'Установка NetShift завершилась" \
        'a failed NetShift install must not abort the run'
    assert_not_contains "$youtubeunblock" \
        "fatal 'Установка youtubeUnblock завершилась" \
        'a failed youtubeUnblock install must not abort the run'
    assert_contains "$entrypoint" 'зависимые шаги пропускаются' \
        'skipping dependent steps must be explained'
}

test_pinned_sections_are_optional_and_ordered() {
    pinning=$(cat "$PROJECT_DIR/lib/pinning.sh")
    boot=$(cat "$PROJECT_DIR/runtime/router-provisioner-netshift-start")

    assert_contains "$pinning" 'Направить отдельные сервисы через фиксированные' \
        'pinning must be offered, not forced'
    # NetShift builds rules in section order and the first match wins, so a
    # pinned section is useless unless it is moved ahead of the broad ones.
    assert_contains "$pinning" 'uci reorder' \
        'a pinned section must be moved ahead of the broad sections'
    assert_contains "$boot" 'router-provisioner-pin' \
        'boot must restore pinned nodes instead of waiting for cron'

    assert_true 'a plain section name must pass' \
        section_name_is_valid 'ANTHROPIC'
    assert_false 'a name with a dot must fail' \
        section_name_is_valid 'my.section'
    assert_false 'an empty name must fail' \
        section_name_is_valid ''
}

test_pin_helper_contract() {
    pin=$(cat "$PROJECT_DIR/runtime/router-provisioner-pin")

    assert_contains "$pin" 'endswith("-urltest-out")' \
        'OpenWrt jq has no regex, so keyword matching must avoid test()'
    assert_contains "$pin" "sed 's/ /%20/g'" \
        'this BusyBox has no od, so only spaces may be escaped'

    # Switching a selector closes every connection on the old node and shows the
    # service a new exit address. One unlucky probe must never cost a session -
    # but neither may a real outage wait three minutes for the cron to agree.
    # Evidence is gathered densely instead of slowly.
    assert_contains "$pin" 'BURST_PROBES=8' \
        'a miss on the primary must be re-asked, not believed'
    assert_contains "$pin" 'BURST_GAP=2' \
        'the burst must confirm a real outage in well under a minute'
    assert_contains "$pin" 'RECOVER_THRESHOLD=5' \
        'the return trip kills sessions too, and nothing is broken while it waits'
    assert_contains "$pin" 'primary and reserve are both silent' \
        'a dead uplink must not be mistaken for a dead node'
    assert_contains "$pin" 'state_store' \
        'counters must survive between cron runs'
    assert_not_contains "$pin" 'primary is back, switched to' \
        'the immediate switch-back is what dropped the session'
}

test_youtube_takes_the_direct_route() {
    netshift=$(cat "$PROJECT_DIR/lib/netshift.sh")

    # The page must leave from the owner's own address, same as the video it
    # describes. Left on the proxy it reaches Google from whichever country the
    # subscription picked, and YouTube answers in that language with that
    # country's ads - none of which Google sells into Russia.
    assert_contains "$netshift" 'googlevideo.com' \
        'the video CDN must stay on the direct route'
    assert_contains "$netshift" 'youtu.be' \
        'short links must follow the page'
    assert_contains "$netshift" 'jnn-pa.googleapis.com' \
        'attestation answered from another country invites a challenge'

    # The control plane is blocked far harder than the CDN. A blocked API host
    # loads the page but never starts playback - the failure that looks like
    # "YouTube is broken" while every other check passes.
    assert_not_contains "$netshift" 'youtubei.googleapis.com' \
        'the YouTube API must not be routed directly'
    assert_not_contains "$netshift" 'youtubeembeddedplayer.googleapis.com' \
        'the embedded player API must not be routed directly'

    assert_contains "$netshift" 'drop_youtube_community_list' \
        'the upstream youtube community list must be removed on re-run'

    # local_domain_lists is a uci list: pointing at the new name without
    # removing the old one leaves NetShift reading a file that is gone, which
    # yields an empty ruleset and sends YouTube back down the tunnel silently.
    assert_contains "$netshift" 'direct-route.lst' \
        'the list is named for what it does, not for the first user of it'
    assert_contains "$netshift" 'migrate_direct_list' \
        'an existing router must be migrated, not just pointed elsewhere'
    assert_contains "$netshift" 'uci del_list' \
        'the stale path must be removed from the uci list'
    assert_not_contains "$netshift" \
        'uci_add_list_once netshift.RU_DIRECT.community_lists youtube' \
        'the youtube community list must not be added back'
}

test_unconfigured_proxy_sections_are_removed() {
    netshift=$(cat "$PROJECT_DIR/lib/netshift.sh")

    # NetShift ships a "main" placeholder with proxy_config_type=url and no
    # proxy_string. It aborts the whole config generation on it, so sing-box
    # never gets a config and refuses to start on the package default.
    assert_contains "$netshift" 'remove_unconfigured_proxy_sections' \
        'an unfinished proxy section must be removed before configuring'
    assert_contains "$netshift" 'proxy_string' \
        'the placeholder is recognised by its empty proxy string'

    # The installer validation must use the same probe as the boot helper.
    assert_contains "$netshift" 'resolver_answers' \
        'validation must accept any answer from the sing-box resolver'
    assert_not_contains "$netshift" \
        'nslookup www.gstatic.com 127.0.0.42' \
        'gstatic never returns a FakeIP and must not be probed'
}

test_default_topology_routes_by_list() {
    netshift=$(cat "$PROJECT_DIR/lib/netshift.sh")
    adblock=$(cat "$PROJECT_DIR/lib/adblock.sh")

    # Route what is blocked, not everything: a global proxy pushes video
    # through the subscription and takes the whole net down with the proxy.
    assert_contains "$netshift" 'uci_set_default netshift.VPN.global_proxy 0' \
        'the proxy section must route by list, not globally'
    assert_contains "$netshift" \
        'uci_add_list_once netshift.VPN.community_lists russia_inside' \
        'the proxy section must carry the blocked-domains list'
    assert_contains "$netshift" 'netshift.YT_DIRECT' \
        'YouTube needs its own exclusion: russia_inside carries it'
    assert_not_contains "$netshift" 'netshift.RU_DIRECT.community_lists' \
        'Russian sites need no exclusion once nothing is proxied by default'

    # NetShift stores the resolver without a scheme; its diagnostic splits the
    # value on the first slash and would probe a host named "https:".
    assert_equal 'dns.adguard-dns.com/dns-query' \
        "$(strip_url_scheme 'https://dns.adguard-dns.com/dns-query')" \
        'the scheme must be stripped before storing the resolver'
    assert_equal 'd.adguard-dns.com/dns-query/id' \
        "$(strip_url_scheme 'd.adguard-dns.com/dns-query/id')" \
        'a scheme-less address must pass through untouched'
    assert_true 'the address shown by AdGuard must be accepted' \
        valid_doh_url 'https://d.adguard-dns.com/dns-query/id'
    assert_true 'the form the interface expects must be accepted too' \
        valid_doh_url 'd.adguard-dns.com/dns-query/id'
    assert_false 'a bare host is not a DoH endpoint' \
        valid_doh_url 'dns.adguard-dns.com'
    assert_not_contains "$adblock" "ADGUARD_DEFAULT_DOH='https://" \
        'the public resolver must be stored without a scheme'
}

test_maintenance_runs_at_night() {
    lifecycle=$(cat "$PROJECT_DIR/lib/lifecycle.sh")
    boot=$(cat "$PROJECT_DIR/runtime/router-provisioner-netshift-start")

    # Every refresh restarts sing-box, and a restart drops the pinned node,
    # which reads to a service as a new exit address and a fresh login prompt.
    assert_contains "$lifecycle" "printf '0 3 * * * %s" \
        'the subscription refresh must run nightly, not hourly'
    assert_not_contains "$lifecycle" "printf '41 * * * * %s" \
        'an hourly refresh restarts sing-box 24 times a day'

    # NetShift hardcodes 09:13 and 09:17 and rewrites the crontab on every
    # start, so the times can only be corrected afterwards.
    assert_contains "$boot" 'retime_netshift_cron' \
        'NetShift own schedule must be moved out of working hours'
    assert_contains "$boot" '30 3 * * * /usr/bin/netshift list_update' \
        'the list update must land at night'
    assert_contains "$boot" \
        "grep -v '/usr/bin/netshift subscription_update'" \
        'NetShift own subscription job duplicates the helper that can roll back'
}

test_half_working_ipv6_is_withdrawn() {
    netshift=$(cat "$PROJECT_DIR/lib/netshift.sh")
    entrypoint=$(cat "$PROJECT_DIR/lib/main.sh")

    # NetShift routes IPv4 only. A LAN that still advertises IPv6 gives clients
    # an address nothing forwards, and Happy Eyeballs makes every app try it
    # first and wait out the timeout - random multi-second hangs.
    assert_contains "$netshift" 'configure_ipv6_advertisement' \
        'a LAN advertising unusable IPv6 must be detected'
    assert_contains "$netshift" 'lan_advertises_ipv6' \
        'the check must look at what the LAN actually advertises'
    assert_contains "$netshift" 'Перестать раздавать IPv6 клиентам?' \
        'withdrawing IPv6 must be offered, not forced'
    assert_contains "$entrypoint" 'configure_ipv6_advertisement' \
        'the IPv6 step must run as part of the NetShift block'

    DRY_RUN=0
    uci() { return 1; }
    assert_false 'a LAN with nothing configured does not advertise IPv6' \
        lan_advertises_ipv6
    unset -f uci 2>/dev/null || true
}

test_uplink_check_survives_fakeip() {
    boot=$(cat "$PROJECT_DIR/runtime/router-provisioner-netshift-start")

    # The check used to download a ruleset from GitHub. Once
    # objects.githubusercontent.com was routed through the proxy - which is what
    # makes the list update work at all - that name started resolving to a
    # FakeIP address the router itself cannot reach, so the check failed every
    # time NetShift was running. The helper then stopped a healthy service and
    # left the household without a VPN for fifteen hours.
    assert_not_contains "$boot" 'allow-domains/releases' \
        'reachability must not depend on a name the proxy may capture'
    assert_not_contains "$boot" 'download_ruleset_preflight' \
        'the ruleset download must not be the uplink test'
    assert_contains "$boot" 'uplink_reachable' \
        'reachability is proved by literal addresses, which FakeIP cannot touch'
    assert_contains "$boot" '77.88.8.8' \
        'at least one probe target must be reachable from Russia'

    # A probe that disagrees with a healthy service is a broken probe.
    assert_contains "$boot" 'but NetShift is healthy, leaving it alone' \
        'a failed probe must never stop a service that is up and working'
}

test_readiness_checks_policy_route() {
    boot=$(cat "$PROJECT_DIR/runtime/router-provisioner-netshift-start")

    # A network or firewall reload drops the policy routing rule while leaving
    # the process, the nftables table and the tproxy rules in place: every
    # surface check passes and not one proxied site opens.
    assert_contains "$boot" 'policy_route_present' \
        'readiness must verify the policy routing rule'
    assert_contains "$boot" "lookup netshift" \
        'the rule is what actually delivers marked packets to sing-box'
}

test_router_reports_its_own_health() {
    report=$(cat "$PROJECT_DIR/runtime/router-provisioner-report")
    lifecycle=$(cat "$PROJECT_DIR/lib/lifecycle.sh")
    launcher=$(cat "$PROJECT_DIR/router-provisioner.sh")

    # NetShift was stopped by a broken check and stayed down fifteen hours; the
    # way it was found out was the owner noticing. The router knew all along.
    assert_contains "$report" 'router_last_seen_timestamp' \
        'silence must be detectable, which needs a heartbeat'
    assert_contains "$report" 'router_policy_route_present' \
        'the routing rule is invisible to every other check'
    assert_contains "$report" 'router_pin_respected' \
        'a group drifting off its primary costs the owner a signed-in session'
    assert_contains "$report" 'router_component_version' \
        'an outdated sing-box looks like a dead subscription and nothing else'

    # Delivery must not depend on the thing it reports about.
    assert_contains "$report" 'for attempt in direct proxy' \
        'a broken proxy must not take the alarm down with it'

    # Reading the delays sing-box already measured costs nothing; probing 26
    # nodes every five minutes would not.
    assert_contains "$report" '.history[-1].delay' \
        'node health must come from measurements that already exist'

    assert_contains "$lifecycle" "printf '*/5 * * * * %s" \
        'the report must be scheduled often enough to matter'
    assert_contains "$lifecycle" 'VERSION_FILE' \
        'the router must publish its own script version'
    assert_contains "$launcher" 'router-provisioner-report' \
        'the launcher must download the report helper'

    # The bot token is the owner's to place; the provisioner must never carry,
    # print or commit it, and the proxy endpoint differs between routers - one
    # binds 127.0.0.1:4534, another 192.168.x.1:2080. Assuming it looks exactly
    # like "Telegram is blocked".
    logship=$(cat "$PROJECT_DIR/runtime/router-provisioner-logship")
    assert_contains "$logship" 'proxy_url' \
        'the proxy endpoint must be read from the config, not assumed'
    assert_contains "$logship" 'select(.type=="mixed")' \
        'the mixed inbound is where the router can reach a blocked API'
    assert_not_contains "$logship" 'BOT_TOKEN=1' \
        'no token may ever be baked into the helper'
    assert_contains "$lifecycle" "printf '0 9 */3 * * %s" \
        'the archive must be shipped on a schedule'

    # Nothing can reach a router behind NAT, so it asks. A bot token leaks far
    # too easily to let a message mean "execute anything".
    command=$(cat "$PROJECT_DIR/runtime/router-provisioner-command")
    assert_contains "$command" 'select((.message.chat.id | tostring) == $chat)' \
        'only the configured chat may be obeyed'
    assert_contains "$command" 'MAX_AGE' \
        'a command typed hours ago must not fire on the next boot'
    assert_contains "$command" 'clash_api' \
        'the API address must be read from the config, not assumed'
    assert_not_contains "$command" 'eval' \
        'no message text may ever reach a shell'
    assert_contains "$lifecycle" "printf '*/2 * * * * %s" \
        'the command channel must be polled often enough to be useful'

    # Where Telegram is blocked the direct attempt never succeeds, so a generous
    # timeout makes every reply wait out the full clock before falling back.
    assert_contains "$command" 'DIRECT_TIMEOUT=6' \
        'the doomed direct attempt must not be paid for in full every time'

    # The command channel cannot rescue a dead tunnel: no tunnel, no Telegram,
    # no instruction. The guard runs at boot and nothing watched the afternoon.
    report=$(cat "$PROJECT_DIR/runtime/router-provisioner-report")
    assert_contains "$report" 'DOWN_MARKER' \
        'a service that dies at noon must not wait for a reboot'
    assert_contains "$report" 'waiting one cycle before acting' \
        'a slow start must not be mistaken for a corpse'

    # Telegram only answers through the tunnel, so it is silent in exactly the
    # outage worth reporting. The hub sits in the same country as the router and
    # needs no tunnel at all.
    assert_contains "$report" 'HUB_CONFIG' \
        'the router must be able to report where the tunnel is not needed'
    assert_contains "$command" 'task/$LABEL' \
        'tasks must be fetched over the path that survives a dead tunnel'
    assert_contains "$report" '[ -n "$LABEL" ] && ROUTER_NAME=$LABEL' \
        'reports signed with an unrenamed hostname are indistinguishable'

    # Three of 288 pushes never reached the server in a day - absent from its
    # access log, with the server idle - so the loss was in the router's uplink.
    # A report nobody receives is the same as no report.
    assert_contains "$report" 'hub did not take the report, twice' \
        'a report must be retried before it is given up on'

    # On AKB_LAB the sing-box API missed every five-minute report while
    # answering a status task a minute later: ask again, and say it was silent.
    assert_contains "$report" 'for attempt in 1 2 3' \
        'the node count must be retried before it is left out'
    assert_contains "$report" 'metric router_clash_api_up 0' \
        'a silent sing-box API must be reported, not just leave a gap'

    hub=$(cat "$PROJECT_DIR/server/router-hub.py")
    assert_contains "$hub" 'threading.RLock()' \
        'reading and clearing a task under one lock deadlocks on a plain Lock'
    assert_contains "$hub" 'ACTIONS = ("fix", "logs", "status", "config", "route", "resub", "update", "move", "dns-google", "none")' \
        'a task is a word from a fixed list, never a command'

    # A node that changes address leaves every router dialing the old one until
    # its daily subscription pull, and "fix" only restarts NetShift on the
    # cached copy. The refresh helper is what re-reads the subscription.
    assert_contains "$command" '/usr/bin/router-provisioner-netshift-refresh >/dev/null 2>&1' \
        'the resub task must re-fetch the subscription, not restart the cache'

    # The hub is reached by name, and on 2 November 2026 the provider holding
    # that name went down with the names of every node: the channel for the day
    # the tunnel dies was itself unreachable. Every helper that talks to the hub
    # must fall back to its address.
    for helper_src in "$command" "$report" "$logship"; do
        assert_contains "$helper_src" 'hub_curl()' \
            'a helper that talks to the hub must survive the hub name not resolving'
    done
    assert_contains "$hub" "HUB_IP='{PUBLIC_IP}'" \
        'enrolment must hand the router the address behind the hub name'

    # The router refuses this too, but a refusal that only reaches the router's
    # own journal is one nobody reads. It was pushed as a proxy list once, and
    # VK, mail.ru, Yandex and the radio went out through a Dutch exit.
    assert_contains "$hub" 'if "russia_outside" in names:' \
        'the browser must be told, not just the router journal'
    # Whether an update landed is the commonest question asked of this server,
    # and answering it meant reading the raw metrics by hand.
    assert_contains "$hub" 'def reported_version(label):' \
        'the status page must say which version each router is running'

    # Config that may be pushed is one setting - which routing lists a section
    # uses - and every name is checked before it is stored, then checked again
    # on the router against what that NetShift build actually knows.
    assert_contains "$hub" 'COMMUNITY_SERVICES' \
        'a pushed list name must be validated, not trusted'
    assert_contains "$command" 'refusing push' \
        'an unknown name must refuse the whole push, not half-apply it'
    assert_contains "$command" 'constants.sh' \
        'the router checks against its own NetShift, not a copied list'

    # The two channels are independent. Requiring a bot token before the hub was
    # consulted locked the path that survives a dead tunnel behind the one that
    # does not, and a hub-only router did nothing at all, silently.
    assert_contains "$command" '[ "$TELEGRAM" -eq 1 ] || [ "$HUB" -eq 1 ] || exit 0' \
        'either channel alone must be enough to act on'

    # A broken tunnel is what one usually wants the logs for, and Telegram needs
    # that tunnel. The hub needs neither tunnel nor token.
    assert_contains "$logship" 'HUB_URL/logs/$LABEL' \
        'the archive must have a destination that survives a dead tunnel'
    assert_contains "$logship" '[ "$TELEGRAM" -eq 1 ] || [ "$HUB" -eq 1 ]' \
        'either destination alone must be enough to ship to'
    assert_contains "$command" 'helper update requested' \
        'a fix must reach a router nobody can ssh into'
    # A status report is usually asked for right after a restart, when the
    # Clash API has not started listening. Printing nothing there reads as
    # "no nodes at all", which is a far worse thing than "not up yet".
    assert_contains "$command" '${nodes:-' \
        'an unanswered node count must say so rather than come back blank'

    # mkdir is atomic, but a helper killed outright never runs its trap, and the
    # directory it leaves behind silences every later run. Both failures were
    # seen on the same 234 MB router: 258 helper processes alive at once when
    # memory ran out, then a stale lock that made the helper a no-op for hours.
    for helper in pin report command upgrade; do
        body=$(cat "$PROJECT_DIR/runtime/router-provisioner-$helper")
        assert_contains "$body" 'take_lock' \
            "$helper must use a lock that survives being killed"
        assert_contains "$body" '[ -d "/proc/$owner" ]' \
            "$helper must check whether the lock owner still exists"
        assert_not_contains "$body" 'mkdir "$LOCK" 2>/dev/null || exit 0' \
            "$helper must not obey a lock left by a dead process"
        # A live pid is not proof either. Pids are recycled, and a lock whose
        # number has been handed to some unrelated long-lived process reads as
        # held for ever: AKB_LAB kept pushing metrics, so it looked healthy,
        # while its command channel had been wedged this way and nothing could
        # be sent to it.
        assert_contains "$body" 'lock_expired' \
            "$helper must not obey a lock older than any run can last"
        assert_contains "$body" 'find "$LOCK" -maxdepth 0 -mmin' \
            "$helper must decide staleness by the age of the lock"
        # The trap has to be installed before the lock is taken, or a helper
        # killed in between leaves the directory behind. That means the run
        # that loses the race must not delete the lock of the run that won it -
        # otherwise nothing is excluded from anything, which is how one router
        # ended up running 258 of these at once.
        assert_contains "$body" '"$(cat "$LOCK/pid" 2>/dev/null)" = "$$"' \
            "$helper must only remove a lock it owns"
    done
}

test_component_upgrade_is_scheduled_and_quiet() {
    upgrade=$(cat "$PROJECT_DIR/runtime/router-provisioner-upgrade")
    lifecycle=$(cat "$PROJECT_DIR/lib/lifecycle.sh")
    launcher=$(cat "$PROJECT_DIR/router-provisioner.sh")

    # An outdated sing-box does not report itself - it looks like a subscription
    # where every node is unreachable, while the same nodes answer fine from
    # any other client.
    assert_contains "$upgrade" 'check_update' \
        'the upgrade must ask NetShift what the current version is'
    assert_contains "$upgrade" 'install_extended' \
        'an outdated sing-box must actually be upgraded'
    # Restarting when nothing changed drops the pinned node for no reason.
    assert_contains "$upgrade" "if [ \"\$status\" = 'latest' ]; then" \
        'an already current component must not trigger a restart'
    assert_contains "$upgrade" 'restore_pinned_nodes' \
        'an upgrade restart must put the pinned nodes back'
    # A silent run cannot be told apart from a run that never happened.
    assert_contains "$upgrade" 'is current' \
        'a nightly run must leave a trace even when there is nothing to do'
    # NetShift own installer is interactive and can reset the configuration.
    assert_contains "$upgrade" 'upgrade it by hand' \
        'NetShift itself must be reported, not upgraded unattended'
    assert_contains "$upgrade" 'sing_box_upgrade_fits || return 1' \
        'a sing-box upgrade that cannot fit in RAM must not be attempted'
    assert_contains "$upgrade" "/^MemAvailable:/" \
        'the RAM check must use available memory, not free memory'

    # A router that updates sing-box but never itself carries every fixed bug
    # forward, and the fix then needs someone standing on that network - the
    # trip this whole arrangement exists to avoid.
    assert_contains "$upgrade" 'refresh_helpers' \
        'the router must be able to update its own helpers'
    assert_contains "$upgrade" 'mv "$temporary" "/usr/bin/$helper"' \
        'this helper replaces itself, so it must rename rather than truncate'
    assert_contains "$upgrade" "head -n 1 \"\$temporary\" | grep -q '^#!'" \
        'a truncated download must never replace a working helper'

    assert_contains "$lifecycle" 'router-provisioner-upgrade' \
        'the upgrade helper must be installed and scheduled'
    assert_contains "$launcher" 'router-provisioner-upgrade' \
        'the launcher must download the upgrade helper'
}

test_log_buffer_survives_the_pin_cron() {
    pinning=$(cat "$PROJECT_DIR/lib/pinning.sh")

    # The pin helper runs every minute. busybox crond announces every job it
    # starts, so the helper alone writes 1440 lines a day into a ring buffer
    # that lives in RAM and defaults to 128 KB. An intermittent fault reported
    # the same evening had already been overwritten by those announcements.
    assert_contains "$pinning" 'keep_log_buffer_usable' \
        'installing a per-minute cron must also keep the log readable'
    assert_contains "$pinning" "'system.@system[0].cronloglevel' '9'" \
        'crond must stop announcing every run of the pin helper'
    assert_contains "$pinning" "'system.@system[0].log_size' '512'" \
        'the ring buffer must hold more than a single evening'
    assert_contains "$pinning" '/etc/init.d/log restart' \
        'a new buffer size only takes effect once log is restarted'
}

test_rerun_delivers_fixes_without_reanswering() {
    pinning=$(cat "$PROJECT_DIR/lib/pinning.sh")
    lifecycle=$(cat "$PROJECT_DIR/lib/lifecycle.sh")
    entrypoint=$(cat "$PROJECT_DIR/lib/main.sh")

    # Declining a step means declining a change of setup, not asking to keep a
    # stale helper. The helpers carry the failover and upgrade logic, so a
    # router left on an old copy keeps old bugs through every later release.
    assert_contains "$pinning" 'refresh_pinned_helper' \
        'a pinned router must get helper fixes whatever the owner answers'
    assert_contains "$lifecycle" 'refresh_lifecycle_helpers' \
        'a guarded router must get helper fixes whatever the owner answers'
    assert_contains "$entrypoint" 'refresh_lifecycle_helpers' \
        'the declined branch must still refresh what is already installed'

    # Answering yes and then pressing Enter at the first prompt used to empty
    # the pinned file before a single service had been entered.
    assert_contains "$pinning" 'staged="$PINNED_DIR/.pinned.$$"' \
        'services must be collected aside, not written over the live file'
    assert_not_contains "$pinning" ': > "$PINNED_FILE"' \
        'the live pinned file must never be emptied before it can be replaced'
    assert_contains "$pinning" 'прежние настройки оставлены как были' \
        'an empty answer must leave the existing pinning alone'

    # Refreshing must not silently re-enable or restart what the owner turned
    # off; only files and schedule are ours to maintain.
    assert_contains "$lifecycle" 'copy_lifecycle_helpers' \
        'the file copy must be reusable by both install and refresh'
    assert_contains "$lifecycle" 'schedule_nightly_maintenance' \
        'the schedule must be reusable by both install and refresh'

    # NetShift puts its own jobs back at 09:13 and 09:17 on every restart. A
    # crontab we are already rewriting must be corrected, or a re-run leaves the
    # router doing maintenance in the middle of the working day.
    assert_contains "$lifecycle" '30 3 * * * /usr/bin/netshift list_update' \
        'a re-run must move the list update back to the small hours'
    assert_contains "$lifecycle" "grep -v '/usr/bin/netshift subscription_update'" \
        'NetShift own subscription job duplicates the helper that can roll back'
}

test_youtubeunblock_is_wired_in() {
    launcher=$(cat "$PROJECT_DIR/router-provisioner.sh")
    entrypoint=$(cat "$PROJECT_DIR/lib/main.sh")

    assert_contains "$launcher" 'youtubeunblock' \
        'launcher must download the youtubeUnblock module'
    assert_contains "$entrypoint" 'install_youtubeunblock' \
        'entrypoint must install youtubeUnblock'
    assert_contains "$entrypoint" 'configure_youtubeunblock' \
        'entrypoint must configure youtubeUnblock'
    assert_contains "$entrypoint" 'start_youtubeunblock' \
        'entrypoint must start youtubeUnblock'
}

test_restarts_are_not_multiplied() {
    boot=$(cat "$PROJECT_DIR/runtime/router-provisioner-netshift-start")
    refresh=$(cat "$PROJECT_DIR/runtime/router-provisioner-netshift-refresh")
    report=$(cat "$PROJECT_DIR/runtime/router-provisioner-report")

    # Every restart takes sing-box down for up to a minute, drops the pinned
    # node and breaks whatever was connected. One router logged eight of them
    # in twenty-one hours, and two of those were ours answering our own work:
    # the refresh calls this helper right after NetShift has already restarted
    # itself, and the helper restarted it again.
    assert_contains "$boot" 'service_ready' \
        'the guard must be able to tell a healthy service from a stopped one'
    assert_contains "$boot" 'NetShift is already healthy; not restarting it' \
        'a healthy NetShift must not be restarted'
    # The rollback puts an older config.json on disk, which only a restart
    # loads, so that one path has to say so explicitly.
    assert_contains "$boot" '"${FORCE_RESTART:-0}" -ne 1' \
        'a caller must still be able to demand a restart'
    assert_contains "$refresh" 'FORCE_RESTART=1 "$START_HELPER"' \
        'the rollback must force the restart it depends on'

    # NetShift recreates its own cron jobs on every restart, so correcting them
    # once at boot lasts exactly until the first one. Left alone, a second
    # subscription updater runs at 09:17 against the cache ours refreshes at
    # 03:00, and the list update returns to the middle of the day.
    assert_contains "$report" 'schedule_polluted' \
        'the schedule must be re-asserted, not corrected once at boot'
    assert_contains "$report" '/usr/bin/netshift subscription_update' \
        "NetShift's own subscription job must be removed again"
    assert_contains "$report" 'awk' \
        'correcting the schedule twice must not accumulate duplicate jobs'
}

test_russian_services_stay_out_of_the_tunnel() {
    netshift=$(cat "$PROJECT_DIR/lib/netshift.sh")
    command=$(cat "$PROJECT_DIR/runtime/router-provisioner-command")

    # The hosting-provider lists match by address, not by name, so a Russian
    # service hosted in Europe is pulled into the tunnel however the domain
    # lists are set and then answers from the wrong country. One router logged
    # 102 failures to push.yandex.ru in a day, plus sdk.mail.ru, vk.com and a
    # radio stream. The exclusion section is consulted before the proxy
    # section, so russia_outside named there is what keeps them direct.
    assert_not_contains "$netshift" 'community_lists russia_outside' \
        'the whole community list is not what the owner wants routed direct'
    assert_contains "$command" "connection_type='exclusion'" \
        'the exclusion section must be found rather than assumed to be named'
    # A router that took the earlier push has the list in its configuration
    # already, and this channel is the only thing that reaches one nobody can
    # ssh into - so it has to be removed, not merely no longer added.
    assert_contains "$command" 'del_list "netshift.$direct.community_lists=russia_outside"' \
        'a list this helper added must be removable through the same channel'

    # The same list in the proxy section does the exact opposite of what it is
    # for. It was pushed that way once: VK, mail.ru, Yandex and the radio went
    # out through a Dutch exit, and 87 requests failed in two and a half hours.
    assert_contains "$command" 'refusing push: russia_outside must not be proxied' \
        'russia_outside must never be accepted as a proxy list'

    # A configuration push has to name every list, which means it can only be
    # sent to a router whose list set someone still knows. The repair action
    # names nothing, so it is the only way this correction reaches the routers
    # that were set up before it existed.
    assert_contains "$command" 'if drop_direct_russia_outside; then' \
        'the repair action must reach routers whose list set nobody knows'
}
test_replies_reach_the_hub() {
    dir=$(mktemp -d)
    sed -n '/^hub_pin() {/,/^HUB_PIN=/p;/^hub_curl() {/,/^}/p;/^reply() {/,/^}/p' \
        "$PROJECT_DIR/runtime/router-provisioner-command" > "$dir/functions"
    cat > "$dir/run.sh" <<'EOS'
dir=$1
. "$dir/functions"
curl() {
    echo called >> "$dir/curl.calls"
    printf '%s\n' "$*" >> "$dir/curl.args"
    for arg in "$@"; do
        case "$arg" in @*) cat "${arg#@}" > "$dir/curl.body" ;; esac
    done
    return "${CURL_RC:-0}"
}
api() { echo called >> "$dir/api.calls"; return 0; }
HUB_URL=https://hub.example HUB_KEY=k LABEL=r1 HUB_IP=''
HUB=$HUB_FLAG TELEGRAM=$TG_FLAG CHAT_ID=1
reply 'тест'
EOS
    HUB_FLAG=1 TG_FLAG=0 sh "$dir/run.sh" "$dir"
    assert_contains "$(cat "$dir/curl.args")" '/reply/r1?key=k' 'reply goes to the hub reply endpoint'
    assert_equal 'тест' "$(cat "$dir/curl.body")" 'reply body reaches the hub'
    assert_true 'telegram is not used when disabled' test ! -e "$dir/api.calls"
    rm -f "$dir"/curl.* "$dir"/api.calls
    HUB_FLAG=0 TG_FLAG=1 sh "$dir/run.sh" "$dir"
    assert_true 'hub is not used when disabled' test ! -e "$dir/curl.calls"
    assert_true 'telegram still gets the reply' test -e "$dir/api.calls"
    rm -f "$dir"/curl.* "$dir"/api.calls
    long=$(awk 'BEGIN { for (i = 0; i < 5000; i++) printf "a" }')
    sed -i.bak "s/^reply 'тест'/reply '$long'/" "$dir/run.sh"
    HUB_FLAG=1 TG_FLAG=0 sh "$dir/run.sh" "$dir"
    assert_equal 4096 "$(wc -c < "$dir/curl.body" | tr -d ' ')" 'hub body is capped at 4096 bytes'
    rm -f "$dir"/curl.* "$dir"/api.calls
    CURL_RC=22 HUB_FLAG=1 TG_FLAG=1 sh "$dir/run.sh" "$dir"
    assert_true 'a failing hub does not stop telegram' test -e "$dir/api.calls"
    rm -rf "$dir"
}

test_move_is_checked_on_the_router() {
    command=$(cat "$PROJECT_DIR/runtime/router-provisioner-command")
    eval "$(sed -n '/^MOVE_HOSTS=/p; /^move_target_ok() {/,/^}/p' \
        "$PROJECT_DIR/runtime/router-provisioner-command")"

    assert_true 'our hub must be accepted' \
        move_target_ok 'https://anfisson.duckdns.org/hub' '1.2.3.4'
    assert_true 'the old hub must be accepted' \
        move_target_ok 'https://kanbanfi.ru/hub' '1.2.3.4'
    assert_false 'a foreign host must be refused' \
        move_target_ok 'https://evil.example/hub' '1.2.3.4'
    assert_false 'a look-alike host must be refused' \
        move_target_ok 'https://anfisson.duckdns.org.evil.example/hub' '1.2.3.4'
    assert_false 'credentials in the url must be refused' \
        move_target_ok 'https://anfisson.duckdns.org@evil.example/hub' '1.2.3.4'
    assert_false 'plain http must be refused' \
        move_target_ok 'http://anfisson.duckdns.org/hub' '1.2.3.4'
    assert_false 'shell characters must be refused' \
        move_target_ok 'https://anfisson.duckdns.org/hub;reboot' '1.2.3.4'
    assert_false 'a non-address must be refused' \
        move_target_ok 'https://anfisson.duckdns.org/hub' 'example'

    # Switching hubs on a router nobody can ssh into is one-way: if the new hub
    # does not answer, the router is lost to both. So it asks first.
    assert_contains "$command" 'refusing move: new hub did not answer' \
        'the new hub must answer before hub.conf is touched'
    assert_contains "$command" 'cp -p "$HUB_CONFIG" "$HUB_CONFIG.prev"' \
        'the previous hub must be kept'
    assert_contains "$command" 'umask 077' \
        'hub.conf carries the key and must never be readable, even briefly'
    assert_contains "$command" 'mv "$HUB_CONFIG.new" "$HUB_CONFIG"' \
        'hub.conf must be replaced by rename, never written in place'
}
test_upgrade_moves_hourly_refresh_to_night() {
    upgrade=$(cat "$PROJECT_DIR/runtime/router-provisioner-upgrade")

    # A router set up before the nightly schedule existed refreshed hourly and
    # only an installer re-run fixed it; the nightly helper must do it itself.
    assert_contains "$upgrade" 'fix_refresh_schedule || true' \
        'the upgrade helper must correct the refresh schedule'
    assert_contains "$upgrade" "wanted='0 3 * * * /usr/bin/router-provisioner-netshift-refresh'" \
        'the refresh belongs at 03:00'
}
test_enroll_link_is_single_use() {
    hub=$(cat "$PROJECT_DIR/server/router-hub.py")

    # The pasted line carries a token, never the hub key; the key lives only in
    # the script it fetches, and a spent or expired token gets a plain 404.
    assert_contains "$hub" 'os.remove(path)' 'an enrol token must be spent on use'
    assert_contains "$hub" 'ENROLL_TTL' 'an enrol token must expire'
}
test_route_push_is_a_filter_not_a_command() {
    hub=$(cat "$PROJECT_DIR/server/router-hub.py")
    command=$(cat "$PROJECT_DIR/runtime/router-provisioner-command")

    # Only a piece of a node name travels from the hub; the domains are fixed on
    # the router, so a leaked key cannot redirect anything but which nodes carry
    # Anthropic.
    assert_contains "$hub" 'KEYWORD_RE' 'the keyword must be validated on the hub'
    assert_contains "$command" "ROUTE_DOMAINS='claude.ai anthropic.com claude.com'" \
        'the domains are fixed on the router, not sent'
    assert_contains "$command" 'refusing route: bad keyword' \
        'the router must check the keyword again'
    # A restart that leaves sing-box down takes DNS with it for the whole site.
    assert_contains "$command" 'restoring the previous config' \
        'a failed route must be rolled back'
    assert_contains "$command" 'uci reorder "$s=0"' \
        'the section must precede russia_inside, which already carries claude.ai'
}

test_hub_errors_are_not_taken_as_delivery() {
    report=$(cat "$PROJECT_DIR/runtime/router-provisioner-report")
    command=$(cat "$PROJECT_DIR/runtime/router-provisioner-command")
    logship=$(cat "$PROJECT_DIR/runtime/router-provisioner-logship")

    # The hub answers a wrong key or path with 404 on purpose, and plain curl
    # exits 0 on it: a router with a mistyped HUB_KEY looked connected and
    # logged nothing. Every hub request must fail on an HTTP error.
    assert_contains "$report" 'hub_curl -m 20 --data-binary "@$OUTPUT"' \
        'a rejected report must not count as delivered'
    assert_contains "$logship" 'hub_curl -m 60 --data-binary "@$archive"' \
        'a rejected archive must not count as uploaded'
    # The body of a 404 is "not found"; it must not be read as a task or as
    # the names of lists.
    assert_contains "$command" 'hub_curl -m 20 "$HUB_URL/task/' \
        'an error page must not be read as a task'
    assert_contains "$command" 'hub_curl -m 20 "$HUB_URL/config/' \
        'an error page must not be read as a list of lists'
    for source in "$report" "$command" "$logship"; do
        assert_not_contains "$source" 'curl -s -m 20 "$HUB_URL' \
            'a hub request without -f slipped back in'
    done
}

test_dns_inbound_cannot_loop() {
    helper="$PROJECT_DIR/runtime/router-provisioner-netshift-patch"
    work=$(mktemp -d)
    generator="$work/netshift"

    # The generator line the guard is anchored to, as NetShift 0.9.9 writes it.
    mkdir -p "$work/lib"
    printf 'comma_string_to_json_array() {\n    :\n}\n' > "$work/lib/helpers.sh"
    cat > "$generator" <<'EOF_GENERATOR'
#!/bin/sh
netshift_ipv6_enabled() {
    return 1
}
build_route() {
    local config
    config=$(sing_box_cm_add_hijack_dns_route_rule "$config" "protocol" "dns")
}
EOF_GENERATOR

    assert_true 'the first run must patch the generator' \
        env NETSHIFT_BIN="$generator" NETSHIFT_LIB="$work/lib" sh "$helper"
    patched=$(cat "$generator")
    assert_contains "$patched" '"$config" "inbound"' \
        'everything that reaches dns-in must be hijacked by inbound'
    assert_true 'the patched generator must still parse' sh -n "$generator"
    assert_false 'a second run must leave the generator alone' \
        env NETSHIFT_BIN="$generator" NETSHIFT_LIB="$work/lib" sh "$helper"

    # A NetShift without a function the guard calls is left alone: the guard
    # would make it generate an empty config.
    cp "$generator" "$work/patched"
    sed -i.bak '/dns-in loop guard/,/comma_string_to_json_array "\$dns_inbounds_csv"/d' "$generator"
    rm -f "$work/lib/helpers.sh"
    assert_false 'a NetShift without comma_string_to_json_array must not be patched' \
        env NETSHIFT_BIN="$generator" NETSHIFT_LIB="$work/lib" sh "$helper"
    assert_not_contains "$(cat "$generator")" 'dns-in loop guard' \
        'the generator must stay unpatched when a function is missing'

    # A generator without the known line is never guessed at.
    printf '#!/bin/sh\necho changed upstream\n' > "$generator"
    assert_false 'an unknown generator must not be patched' \
        env NETSHIFT_BIN="$generator" NETSHIFT_LIB="$work/lib" sh "$helper"
    assert_equal 'echo changed upstream' "$(sed -n 2p "$generator")" \
        'an unknown generator must stay byte for byte as it was'
    rm -rf "$work"

    start=$(cat "$PROJECT_DIR/runtime/router-provisioner-netshift-start")
    refresh=$(cat "$PROJECT_DIR/runtime/router-provisioner-netshift-refresh")
    assert_contains "$start" 'router-provisioner-netshift-patch' \
        'a NetShift upgrade must not lose the guard past the next start'
    assert_contains "$refresh" 'router-provisioner-netshift-patch' \
        'the nightly refresh must put the guard back before regenerating'
}

test_version_comparison
test_public_key_validation
test_fetcher_selection
test_fetcher_prefers_ipv4_then_falls_back
test_uplink_detection_is_interface_agnostic
test_dry_run_redacts_subscriptions
test_guarded_boot_contract
test_refresh_contract
test_launcher_preserves_interactive_stdin
test_netshift_upgrades_to_latest
test_github_asset_selection
test_youtubeunblock_matches_reference
test_netshift_settings_match_reference
test_log_buffer_survives_the_pin_cron
test_rerun_delivers_fixes_without_reanswering
test_youtubeunblock_is_wired_in
test_subscription_is_optional
test_netshift_stays_stopped_without_subscription
test_boot_guard_is_not_respawned
test_adblock_defaults_to_adguard
test_reconciliation_primitives_preserve_user_values
test_configuration_is_reconciled_not_rewritten
test_declining_a_step_never_aborts_the_run
test_pinned_sections_are_optional_and_ordered
test_pin_helper_contract
test_youtube_takes_the_direct_route
test_uci_helpers_do_not_clobber_caller_variables
test_unconfigured_proxy_sections_are_removed
test_default_topology_routes_by_list
test_maintenance_runs_at_night
test_half_working_ipv6_is_withdrawn
test_uplink_check_survives_fakeip
test_readiness_checks_policy_route
test_router_reports_its_own_health
test_component_upgrade_is_scheduled_and_quiet
test_restarts_are_not_multiplied
test_russian_services_stay_out_of_the_tunnel
test_repeated_paste_is_refused
test_ssh_key_keeps_password_login
test_hub_errors_are_not_taken_as_delivery
test_route_push_is_a_filter_not_a_command
test_enroll_link_is_single_use
test_upgrade_moves_hourly_refresh_to_night
test_move_is_checked_on_the_router
test_replies_reach_the_hub
test_hub_enroll_token_is_extracted
test_hub_step_never_aborts_the_run
test_hub_page_is_wired_into_the_stack
test_dns_inbound_cannot_loop

printf 'OK: %s assertions\n' "$TEST_COUNT"
