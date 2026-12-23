#!/usr/bin/env bash
# Image smoke test (needs Docker; no network access to Appbox):
#   - fresh install: the admin account is created, public registration is
#     closed, the account can log in and its keys decrypt, the admin panel
#     accepts the token, no credential reaches the container log, and the
#     server reports the manifest version;
#   - restart: the account still logs in and the install does not run again;
#   - interrupted: a container killed during setup finishes it when started
#     again;
#   - rejected: an account Vaultwarden refuses stops the install, and a new
#     container with valid details finishes it;
#   - other account: a pending install that already has someone else's account
#     is stopped, and so is one whose account has another password; with the
#     right details it finishes;
#   - update (with a previous image): an account created by the previous image
#     logs in after a new container of this image starts on the same /data,
#     and the admin token is kept.
# tests/signup_probe.py asks for a sign-up throughout each first start, and none
# may be accepted. The previous image is the control for the probe.
#
# Usage: tests/smoke.sh <image> [<previous-image>]
set -Eeuo pipefail

cd "$(dirname "$0")/.."

if [[ $# -lt 1 || $# -gt 2 ]]; then
    echo "usage: tests/smoke.sh <image> [<previous-image>]" >&2
    exit 2
fi
image=$1
previous=${2:-}
want_version=$(sed -n 's/^  version: "\(.*\)"$/\1/p' appbox.yml)

run_id="vwsmoke-$$-${RANDOM}"
work=$(mktemp -d)
containers=()
volumes=()
cleanup() {
    local c v
    touch "${work}/stop"
    wait
    rm -rf "${work}"
    for c in "${containers[@]+"${containers[@]}"}"; do docker rm -f "${c}" >/dev/null 2>&1 || true; done
    for v in "${volumes[@]+"${volumes[@]}"}"; do docker volume rm "${v}" >/dev/null 2>&1 || true; done
}
trap cleanup EXIT

random_hex() { head -c "$1" /dev/urandom | od -An -tx1 | tr -d ' \n'; }

# Throwaway test account, with the characters complexPassword allows.
USERNAME="smoke$(random_hex 4)@example.test"
PASSWORD="Smoke '\"\\\$HOME \`id\` $(random_hex 12)"
ADMIN_TOKEN="$(random_hex 24)"
export USERNAME PASSWORD ADMIN_TOKEN

fail() {
    echo "FAIL $1" >&2
    if [[ -n "${2:-}" ]]; then
        local log
        log=$(docker logs "$2" 2>&1 | tail -40)
        log=${log//"${PASSWORD}"/<password>}
        echo "${log//"${ADMIN_TOKEN}"/<admin-token>}" >&2
    fi
    exit 1
}
pass() { echo "ok   $*"; }

start() {
    local name=$1 img=$2 volume=$3
    docker run -d --name "${name}" \
        -e USERNAME -e PASSWORD -e ADMIN_TOKEN \
        -e DOMAIN=http://localhost -e INSTANCE_ID=smoke -e SKIP_APPBOX_CALLBACK=1 \
        -v "${volume}:/data" "${img}" >/dev/null
    containers+=("${name}")
}

new_volume() {
    docker volume create "$1" >/dev/null
    volumes+=("$1")
}

# log_has <container> <text>...: whether any of the texts is in the container's
# log. The log goes through a file: with pipefail, grep -q leaving a pipe early
# would read as "not found".
log_has() {
    docker logs "$1" >"${work}/log" 2>&1
    shift
    grep -qF "${@/#/-e}" "${work}/log"
}

# wait_for_log <container> <text> [<seconds>]
wait_for_log() {
    local i
    for ((i = 0; i < ${3:-180}; i++)); do
        log_has "$1" "$2" && return 0
        log_has "$1" 'ERROR: account setup failed' && fail "$1: account creation failed" "$1"
        [[ "$(docker inspect -f '{{.State.Running}}' "$1")" == true ]] || fail "$1: container stopped" "$1"
        sleep 1
    done
    fail "$1: no '$2' in the log after ${3:-180}s" "$1"
}

# Wait until the entrypoint has exec'd the final Vaultwarden (PID 1) and it
# answers. During a fresh install a temporary Vaultwarden with signups enabled
# runs first; checks must not reach it.
wait_alive() {
    local i
    for ((i = 0; i < 180; i++)); do
        if [[ "$(docker exec "$1" cat /proc/1/cmdline 2>/dev/null | tr '\0' ' ')" == '/vaultwarden ' ]] \
            && docker exec "$1" curl -sf http://localhost:80/alive >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
    done
    fail "$1: the final Vaultwarden did not answer" "$1"
}

# wait_failed <container>: the install must stop with exit status 1 and keep
# its installed callback pending.
wait_failed() {
    local i
    for ((i = 0; i < 180; i++)); do
        [[ "$(docker inspect -f '{{.State.Status}}' "$1")" == exited ]] && break
        sleep 1
    done
    [[ "$(docker inspect -f '{{.State.Status}} {{.State.ExitCode}}' "$1")" == 'exited 1' ]] \
        || fail "$1: did not stop with exit status 1" "$1"
    log_has "$1" 'ERROR: account setup failed' || fail "$1: no setup error in the log" "$1"
    docker cp "$1:/etc/appbox_callback_pending" - >/dev/null || fail "$1: the installed callback is no longer pending"
}

probe_start() {
    rm -f "${work}/stop"
    python3 -I tests/signup_probe.py "$1" "${work}/$1.probe" "${work}/stop" &
}

# probe_stop <container> <answer>...: only these answers, each at least once.
# "limited" may come as well.
probe_stop() {
    local container=$1 got
    shift
    touch "${work}/stop"
    wait
    got=$(grep -v '^limited ' "${work}/${container}.probe" | cut -d' ' -f1 | tr '\n' ' ')
    [[ "${got}" == "$* " ]] || fail "${container}: sign-up probe saw '${got}', expected '$*'" "${container}"
    pass "${container}: sign-up probe saw $(paste -sd, "${work}/${container}.probe")"
}

check() { docker exec -i "$1" python3 -I - "$2" <tests/vault_check.py || fail "$1: $2 check" "$1"; }

config_value() {
    docker exec "$1" cat /data/config.json | python3 -c 'import json,sys; print(json.load(sys.stdin).get(sys.argv[1]))' "$2"
}

no_credentials_logged() {
    # The last characters of the password are hex, so escaping cannot hide them.
    if log_has "$1" "${PASSWORD: -24}" "${ADMIN_TOKEN}"; then
        fail "$1: a credential appears in the container log"
    fi
    pass "$1: no credential in the container log"
}

# --- fresh install ---------------------------------------------------------------
fresh="${run_id}-fresh"
new_volume "${fresh}"
probe_start "${fresh}"
start "${fresh}" "${image}" "${fresh}"
wait_for_log "${fresh}" 'Admin account created. Disabling public registration.'
wait_alive "${fresh}"
pass "fresh install created the admin account"

[[ "$(config_value "${fresh}" signups_allowed)" == False ]] || fail "signups_allowed is not false in config.json" "${fresh}"
[[ "$(config_value "${fresh}" admin_token)" == '$argon2'* ]] || fail "admin_token is not an Argon2 hash" "${fresh}"
pass "config.json: signups closed, admin token hashed"

check "${fresh}" login
check "${fresh}" signups-closed
check "${fresh}" admin
probe_stop "${fresh}" closed refused
got_version=$(check "${fresh}" version)
[[ "${got_version}" == "${want_version%%-*}" ]] || fail "server reports ${got_version}, manifest says ${want_version}"
pass "server version ${got_version}"
echo "info web vault $(docker exec "${fresh}" cat /web-vault/vw-version.json)"
no_credentials_logged "${fresh}"

# --- restart ---------------------------------------------------------------------
docker restart "${fresh}" >/dev/null
wait_alive "${fresh}"
check "${fresh}" login
[[ "$(docker logs "${fresh}" 2>&1 | grep -cF 'Fresh install detected')" == 1 ]] || fail "install ran again after a restart" "${fresh}"
pass "restart kept the account and did not reinstall"

# --- other account ---------------------------------------------------------------
# The fresh volume, marked as an install that has not finished, has an account
# that a different owner did not create.
docker rm -f "${fresh}" >/dev/null
docker run --rm -v "${fresh}:/data" --entrypoint touch "${image}" /data/.appbox_install_pending
other="${run_id}-other"
owner=${USERNAME}
USERNAME="other-${owner}"
probe_start "${other}"
start "${other}" "${image}" "${fresh}"
wait_failed "${other}"
probe_stop "${other}" closed
USERNAME=${owner}
pass "an install that already has another account is stopped"

# The account exists and setup has not finished, as after a kill in between.
right_password=${PASSWORD}
PASSWORD="Other $(random_hex 12)"
start "${other}-password" "${image}" "${fresh}"
wait_failed "${other}-password"
no_credentials_logged "${other}-password"
PASSWORD=${right_password}
pass "an account with another password is not accepted"
start "${other}-resumed" "${image}" "${fresh}"
wait_alive "${other}-resumed"
check "${other}-resumed" login
check "${other}-resumed" signups-closed
docker exec "${other}-resumed" test ! -e /data/.appbox_install_pending || fail "the install is still pending" "${other}-resumed"
docker rm -f "${other}-resumed" >/dev/null
pass "an interrupted setup accepts the account it had created"

# --- interrupted -----------------------------------------------------------------
interrupted="${run_id}-interrupted"
new_volume "${interrupted}"
probe_start "${interrupted}"
start "${interrupted}" "${image}" "${interrupted}"
until docker exec "${interrupted}" test -s /data/db.sqlite3; do
    [[ "$(docker inspect -f '{{.State.Running}}' "${interrupted}")" == true ]] || fail "stopped before it created a database" "${interrupted}"
    sleep 0.1
done
docker kill "${interrupted}" >/dev/null
docker cp "${interrupted}:/data/.appbox_install_pending" - >/dev/null \
    || fail "setup finished before the container was killed" "${interrupted}"
docker start "${interrupted}" >/dev/null
wait_alive "${interrupted}"
check "${interrupted}" login
check "${interrupted}" signups-closed
probe_stop "${interrupted}" closed refused
pass "setup killed part-way finishes on the next start"

# --- rejected --------------------------------------------------------------------
rejected="${run_id}-rejected"
new_volume "${rejected}"
USERNAME='not-an-address'
probe_start "${rejected}"
start "${rejected}" "${image}" "${rejected}"
wait_failed "${rejected}"
probe_stop "${rejected}" closed
no_credentials_logged "${rejected}"
USERNAME=${owner}
start "${rejected}-again" "${image}" "${rejected}"
wait_alive "${rejected}-again"
check "${rejected}-again" login
check "${rejected}-again" signups-closed
pass "a refused account stops the install; valid details finish it"

# --- update from the previous image ----------------------------------------------
if [[ -n "${previous}" ]]; then
    update="${run_id}-update"
    new_volume "${update}"
    probe_start "${update}-old"
    start "${update}-old" "${previous}" "${update}"
    wait_for_log "${update}-old" 'Admin account created'
    wait_alive "${update}-old"
    check "${update}-old" login
    probe_stop "${update}-old" closed open refused
    old_token=$(config_value "${update}-old" admin_token)
    docker rm -f "${update}-old" >/dev/null

    start "${update}-new" "${image}" "${update}"
    wait_for_log "${update}-new" 'Upgrade detected'
    wait_alive "${update}-new"
    check "${update}-new" login
    check "${update}-new" admin
    check "${update}-new" signups-closed
    [[ "$(config_value "${update}-new" admin_token)" == "${old_token}" ]] || fail "the update replaced the admin token" "${update}-new"
    no_credentials_logged "${update}-new"
    pass "update from ${previous} kept the account and the admin token"
fi

echo "smoke test passed for ${image}"
