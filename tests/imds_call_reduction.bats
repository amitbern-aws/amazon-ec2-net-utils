#!/usr/bin/env bats
# shellcheck disable=SC2154  # Globals are provided by test_helper/lib.sh.

load test_helper

# These tests cover the refresh-path IMDS call reductions: the top-level
# mac is cached per boot, network-card/device-number are reused on refresh,
# and local-ipv4s is fetched once per setup_interface pass.

@test "_is_primary_interface queries the top-level MAC once and caches it" {
    local request_log="${BATS_TEST_TMPDIR}/requests.log"
    get_imds() {
        printf '%s\n' "$*" >> "$request_log"
        printf '00:11:22:33:44:55\n'
    }

    run _is_primary_interface "00:11:22:33:44:55"
    [ "$status" -eq 0 ]
    run _is_primary_interface "00:11:22:33:44:66"
    [ "$status" -eq 1 ]
    run _is_primary_interface "00:11:22:33:44:55"
    [ "$status" -eq 0 ]

    [ "$(wc -l < "$request_log")" -eq 1 ]
    grep -Fx "mac" "$request_log"
    [ "$(cat "${runtimeroot}/.primary-mac")" = "00:11:22:33:44:55" ]
}

@test "_is_primary_interface does not cache a failed MAC lookup" {
    get_imds() {
        return 1
    }

    run _is_primary_interface "00:11:22:33:44:55"
    [ "$status" -eq 1 ]
    [ ! -e "${runtimeroot}/.primary-mac" ]
}

# Shared mocks for setup_interface: record identity lookups and stub out
# configuration generation.
mock_setup_interface_deps() {
    calls="${BATS_TEST_TMPDIR}/calls.log"
    get_token() { :; }
    _get_network_card() {
        printf '_get_network_card %s\n' "$*" >> "$calls"
        printf '1\n'
    }
    _get_device_number() {
        printf '_get_device_number %s\n' "$*" >> "$calls"
        printf '2\n'
    }
    create_interface_config() {
        printf 'create_interface_config %s\n' "$*" >> "$calls"
        printf '1\n'
    }
    _is_primary_interface() { return 1; }
    create_rules() {
        printf 'create_rules %s\n' "$*" >> "$calls"
        printf '0\n'
    }
    create_ipv4_aliases() { printf '0\n'; }
}

@test "setup_interface reuses cached network-card and device-number on refresh" {
    mock_setup_interface_deps
    printf '00:11:22:33:44:66 1 2\n' > "${runtimeroot}/devinfo-ens6"

    run setup_interface "ens6" "00:11:22:33:44:66"

    [ "$status" -eq 0 ]
    run grep -E '^_get_(network_card|device_number)' "$calls"
    [ "$status" -eq 1 ]
    grep -Fx "create_interface_config ens6 2 1 00:11:22:33:44:66" "$calls"
    grep -Fx "create_rules ens6 2 1 4" "$calls"
}

@test "setup_interface queries and records device info when none is cached" {
    mock_setup_interface_deps

    run setup_interface "ens6" "00:11:22:33:44:66"

    [ "$status" -eq 0 ]
    grep -Fx "_get_network_card ens6 00:11:22:33:44:66" "$calls"
    grep -Fx "_get_device_number ens6 00:11:22:33:44:66 1" "$calls"
    [ "$(cat "${runtimeroot}/devinfo-ens6")" = "00:11:22:33:44:66 1 2" ]
}

@test "setup_interface re-queries device info when the cached MAC differs" {
    mock_setup_interface_deps
    printf '00:11:22:33:44:77 3 4\n' > "${runtimeroot}/devinfo-ens6"

    run setup_interface "ens6" "00:11:22:33:44:66"

    [ "$status" -eq 0 ]
    grep -Fx "_get_device_number ens6 00:11:22:33:44:66 1" "$calls"
    grep -Fx "create_interface_config ens6 2 1 00:11:22:33:44:66" "$calls"
    [ "$(cat "${runtimeroot}/devinfo-ens6")" = "00:11:22:33:44:66 1 2" ]
}

@test "setup_interface ignores cached device info during initial setup" {
    mock_setup_interface_deps
    printf '00:11:22:33:44:66 3 4\n' > "${runtimeroot}/devinfo-ens6"
    export EC2_IF_INITIAL_SETUP=1

    run setup_interface "ens6" "00:11:22:33:44:66"

    [ "$status" -eq 0 ]
    grep -Fx "_get_device_number ens6 00:11:22:33:44:66 1" "$calls"
    grep -Fx "create_interface_config ens6 2 1 00:11:22:33:44:66" "$calls"
}

@test "local-ipv4s is fetched once per pass for policy rules and aliases" {
    local request_log="${BATS_TEST_TMPDIR}/requests.log"
    get_token() { :; }
    _get_network_card() { printf '1\n'; }
    _get_device_number() { printf '2\n'; }
    create_interface_config() { printf '0\n'; }
    _is_primary_interface() { return 1; }
    subnet_supports_ipv4() { return 0; }
    subnet_supports_ipv6() { return 1; }
    _install_and_reload() { printf '0\n'; }
    get_and_validate_imds() {
        printf '%s\n' "$2" >> "$request_log"
        printf '10.0.0.10\n10.0.0.11\n'
    }
    get_iface_imds() {
        printf '%s\n' "$2" >> "$request_log"
        return 1
    }

    run setup_interface "ens6" "00:11:22:33:44:66"

    [ "$status" -eq 0 ]
    [ "$(grep -cFx local-ipv4s "$request_log")" -eq 1 ]
    grep -Fx "From=10.0.0.11" "${unitdir}/70-ens6.network.d/ec2net_policy_4.conf.new" ||
        grep -rFx "From=10.0.0.11" "${unitdir}/70-ens6.network.d/"
    grep -rFx "Address=10.0.0.11/32" "${unitdir}/70-ens6.network.d/"
    [ ! -e "${runtimeroot}/.local-ipv4s-$$" ]
}

@test "setup-policy-routes remove deletes cached device info for the interface" {
    local runtime_root="${BATS_TEST_TMPDIR}/run/amazon-ec2-net-utils"
    local unit_dir="${BATS_TEST_TMPDIR}/run/systemd/network"
    mkdir -p "$runtime_root" "$unit_dir"
    printf '00:11:22:33:44:66 1 2\n' > "${runtime_root}/devinfo-missing0"
    printf '00:11:22:33:44:77 0 3\n' > "${runtime_root}/devinfo-other0"

    run env \
        CALL_LOG="${BATS_TEST_TMPDIR}/remove-calls.log" \
        LIBDIR_OVERRIDE="${BATS_TEST_DIRNAME}/fixtures/setup-policy-routes" \
        EC2_NET_UTILS_RUNTIME_ROOT_OVERRIDE="$runtime_root" \
        EC2_NET_UTILS_UNIT_DIR_OVERRIDE="$unit_dir" \
        bash "${BATS_TEST_DIRNAME}/../bin/setup-policy-routes.sh" \
        "missing0" "remove"

    [ "$status" -eq 0 ]
    [ ! -e "${runtime_root}/devinfo-missing0" ]
    [ -e "${runtime_root}/devinfo-other0" ]
}
