#!/usr/bin/env bash
# carnelian-xtx: schrijft het run-config opnieuw uit crn.conf (bv. na een andere CONTEXT) en herstart de service.
#   crn-apply.sh               opnieuw schrijven + herstarten
#   crn-apply.sh --no-restart  alleen het config schrijven
. "$(dirname "$(readlink -f "$0")")/crn-lib.sh"
need_root
restart=1
for a in "$@"; do case "$a" in --no-restart) restart=0 ;; *) die "onbekende optie $a" ;; esac; done
apply_config
[ $restart -eq 1 ] || exit 0
systemctl restart "$SERVICE"
wait_loaded "$UPDATE_SMOKE_TIMEOUT" && smoke_test && ok "service draait (context $CONTEXT)" || die "service niet gezond: journalctl -u $SERVICE -n 100"
