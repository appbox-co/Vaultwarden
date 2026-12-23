#!/bin/bash
# No `set -x`: the trace wrote USERNAME, PASSWORD, ADMIN_TOKEN and the SMTP
# password into the container log.

CONFIG_FLAG="/etc/app_configured"
DATA_DIR="/data"
DATA_DB="/data/db.sqlite3"
CONFIG_JSON="/data/config.json"
# In the volume from a new install's first start until its account is verified
# and sign-ups are off, so setup that fails or is interrupted runs again.
INSTALL_PENDING="/data/.appbox_install_pending"
APP_USER="1000:1000"
LOCAL_URL="http://localhost:80"
CALLBACK_PENDING_FLAG="/etc/appbox_callback_pending"
CALLBACK_HELPER="/usr/local/bin/appbox-installed-callback"

wait_for_http() {
    local url="$1"
    local attempts="${2:-60}"
    local sleep_seconds="${3:-2}"
    local i=0

    until curl -sf "${url}" >/dev/null 2>&1; do
        i=$((i + 1))
        if [[ "${i}" -ge "${attempts}" ]]; then
            echo "Timed out waiting for ${url}"
            return 1
        fi
        sleep "${sleep_seconds}"
    done
}

# register_user.py reads USERNAME and PASSWORD from the environment.
create_admin_user() {
    local attempts=15
    local i=0

    while [[ "${i}" -lt "${attempts}" ]]; do
        if python3 /register_user.py "${LOCAL_URL}" "${DATA_DB}"; then
            return 0
        fi
        i=$((i + 1))
        sleep 2
    done
    return 1
}

close_signups() {
    if [[ -s "${CONFIG_JSON}" ]]; then
        jq '.signups_allowed = false' "${CONFIG_JSON}" \
            > "${CONFIG_JSON}.tmp" && mv "${CONFIG_JSON}.tmp" "${CONFIG_JSON}"
    else
        jq -n '{signups_allowed: false}' > "${CONFIG_JSON}"
    fi && chown 1000:1000 "${CONFIG_JSON}" && signups_closed
}

signups_closed() {
    jq -e '.signups_allowed == false' "${CONFIG_JSON}" >/dev/null 2>&1
}

# Send the pending Appbox installed callback once Vaultwarden answers. This
# runs in the background: the API accepts one installed callback per install
# or update and rejects the rest (401 once the token has been used or cleared,
# or when serverapi has already called back), so waiting for it in front of
# `exec` kept Vaultwarden down forever. The helper retries network errors,
# 408, 429 and 5xx, logs any other status once and stops. It never traces
# INSTANCE_ID or CALLBACK_TOKEN.
send_pending_callback() {
    set +e

    if ! wait_for_http "${LOCAL_URL}/alive" 150 2; then
        echo "WARNING: Vaultwarden did not answer; sending the installed callback anyway."
    fi

    "${CALLBACK_HELPER}"
    rm -f "${CALLBACK_PENDING_FLAG}"
}

chown 1000:1000 "${DATA_DIR}"

# Store admin token as an Argon2 hash in config.json rather than passing it
# as a plaintext env var. This allows moduser.sh to update the token and have
# the change survive container restarts (env vars are re-injected by the
# platform on every start and would overwrite config.json if left set).
if [[ -n "${ADMIN_TOKEN}" ]] && { [[ ! -f "${CONFIG_JSON}" ]] || ! jq -e '.admin_token' "${CONFIG_JSON}" >/dev/null 2>&1; }; then
    HASHED=$(printf '%s\n%s\n' "${ADMIN_TOKEN}" "${ADMIN_TOKEN}" \
        | script -qc "/vaultwarden hash --preset owasp" /dev/null 2>&1 \
        | grep "ADMIN_TOKEN=" \
        | sed "s/.*ADMIN_TOKEN='//;s/'.*//")

    if [[ -z "${HASHED}" ]]; then
        HASHED="${ADMIN_TOKEN}"
    fi

    if [[ -s "${CONFIG_JSON}" ]]; then
        jq --arg token "${HASHED}" '.admin_token = $token' "${CONFIG_JSON}" \
            > "${CONFIG_JSON}.tmp" && mv "${CONFIG_JSON}.tmp" "${CONFIG_JSON}"
    else
        jq -n --arg token "${HASHED}" '{admin_token: $token}' > "${CONFIG_JSON}"
    fi
    chown 1000:1000 "${CONFIG_JSON}"
fi
unset ADMIN_TOKEN

if [[ -z "${SMTP_HOST}" ]]; then
    unset SMTP_HOST SMTP_FROM SMTP_PORT SMTP_SECURITY SMTP_USERNAME SMTP_PASSWORD
else
    for _var in SMTP_FROM SMTP_PORT SMTP_SECURITY SMTP_USERNAME SMTP_PASSWORD; do
        [[ -z "${!_var}" ]] && unset "${_var}"
    done
fi

if [[ ! -f "${CONFIG_FLAG}" ]]; then
    # Only mark the callback pending (before CONFIG_FLAG, so a crash during
    # setup cannot lose it); it is sent in the background before `exec`.
    touch "${CALLBACK_PENDING_FLAG}"
    touch "${CONFIG_FLAG}"

    if [[ -f "${DATA_DB}" && ! -f "${INSTALL_PENDING}" ]]; then
        echo "Upgrade detected: existing data found at ${DATA_DB}"
    fi
fi

# An install whose sign-ups are already off is not new, even without a database.
if [[ ! -f "${DATA_DB}" ]] && ! signups_closed; then
    touch "${INSTALL_PENDING}" || exit 1
fi

if [[ -f "${INSTALL_PENDING}" ]]; then
    echo "Fresh install detected, bootstrapping Vaultwarden..."

    # The registration API needs signups enabled, so this temporary server
    # listens on 127.0.0.1 only.
    ROCKET_ADDRESS=127.0.0.1 SIGNUPS_ALLOWED=true gosu "${APP_USER}" "$@" &
    APP_PID=$!

    if wait_for_http "${LOCAL_URL}/alive" 90 2 && create_admin_user && close_signups; then
        echo "Admin account created. Disabling public registration."
        rm -f "${INSTALL_PENDING}"
    fi

    kill "${APP_PID}" 2>/dev/null || true
    wait "${APP_PID}" 2>/dev/null || true

    if [[ -f "${INSTALL_PENDING}" ]]; then
        echo "ERROR: account setup failed; Vaultwarden was not started and the install is not reported as finished. It is retried on the next start."
        exit 1
    fi
fi

if [[ -f "${CALLBACK_PENDING_FLAG}" ]]; then
    send_pending_callback </dev/null &
fi

exec gosu "${APP_USER}" "$@"
