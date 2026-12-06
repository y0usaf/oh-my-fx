#!/bin/sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
SecretWipe secret-wipe -
SecretWipe secret-wipe-deep -
SecretWipe secret-wipe-witness NoSecretEverHeld
SecretWipe secret-wipe-head NoSecretMoved
SecretWipe secret-wipe-today NoSecretReleased
SecretWipe secret-wipe-mutation-free-no-wipe NoSecretReleased
SecretWipe secret-wipe-mutation-remap-moves NoSecretReleased
SecretWipe secret-wipe-mutation-shrink-keeps-tail NoSecretReleased
SecretWipe secret-wipe-mutation-parse-unwrapped NoSecretReleased
SecretWipe secret-wipe-mutation-writer-unwrapped NoSecretReleased
SecretWipe secret-wipe-mutation-reply-plain-free NoSecretReleased
SecretWipe secret-wipe-mutation-napi-plain-free NoSecretReleased
VERDICTS
