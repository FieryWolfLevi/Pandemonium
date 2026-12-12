#!/usr/bin/env bash
# Sign release files with minisign (ed25519).
#
#   MINISIGN_SECRET_KEY="$(cat release.key)" \
#   MINISIGN_PASSWORD="..." \
#   tools/minisign_sign.sh dist/release.json dist/SHA256SUMS
#
# MINISIGN_SECRET_KEY may be the key text (a GitHub secret) or a path to an
# existing secret key file. If it is unset, signing is skipped with a warning
# so forks and local dry runs still produce a release. In CI (CI=true) a
# missing key is an error: a release must never ship unsigned. Encrypted keys need
# MINISIGN_PASSWORD; unencrypted keys (-G -W) do not.
set -euo pipefail

if [[ $# -lt 1 ]]; then
    echo "usage: tools/minisign_sign.sh FILE [FILE ...]" >&2
    exit 2
fi

if [[ -z "${MINISIGN_SECRET_KEY:-}" ]]; then
    if [[ "${CI:-}" == "true" ]]; then
        echo "error: MINISIGN_SECRET_KEY is not set in CI; refusing to publish an unsigned release" >&2
        exit 1
    fi
    echo "warning: MINISIGN_SECRET_KEY is not set; skipping signing" >&2
    exit 0
fi

command -v minisign >/dev/null || {
    echo "error: minisign is not installed (apt install minisign)" >&2
    exit 1
}

tmpdir=""
cleanup() {
    if [[ -n "$tmpdir" ]]; then
        rm -rf "$tmpdir"
    fi
}
trap cleanup EXIT

if [[ -f "$MINISIGN_SECRET_KEY" ]]; then
    key="$MINISIGN_SECRET_KEY"
else
    if [[ "$MINISIGN_SECRET_KEY" != *"untrusted comment:"* ]]; then
        echo "error: MINISIGN_SECRET_KEY is neither a key file nor key text" >&2
        exit 1
    fi
    tmpdir="$(mktemp -d)"
    umask 077
    key="$tmpdir/minisign.key"
    printf '%s\n' "$MINISIGN_SECRET_KEY" > "$key"
fi

sign_one() {
    local file="$1"
    local sig="$file.minisig"
    rm -f "$sig"

    if [[ -n "${MINISIGN_PASSWORD:-}" ]]; then
        command -v expect >/dev/null || {
            echo "error: expect is required for password-protected keys" >&2
            exit 1
        }
        # minisign reads the passphrase from a tty; expect supplies a pty.
        MINISIGN_PASSWORD="$MINISIGN_PASSWORD" \
        MINISIGN_FILE="$file" \
        MINISIGN_KEY="$key" \
        expect -c '
            set timeout 120
            log_user 0
            spawn minisign -S -q -s $env(MINISIGN_KEY) -m $env(MINISIGN_FILE) -x $env(MINISIGN_FILE).minisig
            expect {
                -re "(?i)(password|passphrase)" { send -- "$env(MINISIGN_PASSWORD)\r"; exp_continue }
                eof
            }
            catch wait result
            exit [lindex $result 3]
        '
    else
        minisign -S -q -s "$key" -m "$file" -x "$sig"
    fi

    if [[ ! -f "$sig" ]]; then
        echo "error: signing failed for $file" >&2
        exit 1
    fi
    echo "signed: $sig"
}

for file in "$@"; do
    if [[ ! -f "$file" ]]; then
        echo "error: cannot sign missing file: $file" >&2
        exit 1
    fi
    sign_one "$file"
done
