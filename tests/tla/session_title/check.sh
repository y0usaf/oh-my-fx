#!/bin/sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
SessionTitle session-title -
SessionTitle session-title-static -
SessionTitle session-title-today-stale-title TitleFirstSendUsesStore
SessionTitle session-title-today-gives-up TitleGivesUpOnlyWhenUnrecoverable
SessionTitle session-title-today-second-title AtMostOneTitleRequest
SessionTitle session-title-today-catalog CatalogFallsBackOnlyWhenUnrecoverable
SessionTitle session-title-mutation-no-reload TitleFirstSendUsesStore
SessionTitle session-title-mutation-no-replay TitleGivesUpOnlyWhenUnrecoverable
SessionTitle session-title-mutation-double-replay TitleAtMostOneReplay
SessionTitle session-title-mutation-background-refresh BackgroundNeverRefreshes
SessionTitle session-title-mutation-authority-unchecked NeverSendsOtherTeam
SessionTitle session-title-mutation-replay-static-key StaticKeyNeverReplays
SessionTitle session-title-mutation-history-gate AtMostOneTitleRequest
SessionTitle session-title-mutation-catalog-no-reload CatalogFirstSendUsesStore
SessionTitle session-title-mutation-catalog-no-replay CatalogFallsBackOnlyWhenUnrecoverable
VERDICTS
