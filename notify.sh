#!/usr/bin/env bash
# Report a maintenance problem. Called by the timers' OnFailure= hook
# (gitlab-maint-alert@.service) and by the other scripts.
#
#   sudo ./notify.sh "<message>"      report this message
#   sudo ./notify.sh --unit <unit>    report that a systemd unit failed
#   sudo ./notify.sh --test           send a test message (checks ALERT_URL)
#
# Every message is written to the journal (tag gitlab-maint), appended to
# /var/log/gitlab-maint-alerts.log and shown on logged-in terminals (wall).
# If ALERT_URL is set in .env, it is also sent there as a plain-text HTTP POST
# (works with ntfy, a healthchecks.io "/fail" URL, or your own endpoint).
# Without ALERT_URL nobody is told actively: someone has to look at the log.
# It reads only ALERT_URL from .env, so a broken .env cannot silence it.
set -uo pipefail

cd "$(dirname "$(readlink -f "$0")")" || exit 1
ALERT_LOG=/var/log/gitlab-maint-alerts.log

case "${1:-}" in
  --unit) [[ -n "${2:-}" ]] || { echo "--unit needs a unit name" >&2; exit 2; }
          msg="$2 FAILED. Details: sudo journalctl -u $2 -e" ;;
  --test) msg="test message from $(pwd)/notify.sh" ;;
  -h|--help) sed -n '2,14p' "$0"; exit 0 ;;
  "") echo "usage: $0 <message> | --unit <unit> | --test" >&2; exit 2 ;;
  *)  msg="$*" ;;
esac
msg="[gitlab-maint] $(hostname -f 2>/dev/null || hostname): $msg"

rc=1
printf '%s\n' "$msg" >&2
logger -t gitlab-maint -p daemon.alert -- "$msg" 2>/dev/null && rc=0
if ( umask 077; printf '%s %s\n' "$(date '+%F %T')" "$msg" >> "$ALERT_LOG" ) 2>/dev/null; then rc=0; fi
wall -- "$msg" 2>/dev/null || true

# Last ALERT_URL line of .env, without quotes. Not sourced, not validated further.
url=$(sed -n 's/^ALERT_URL=//p' .env 2>/dev/null | tail -n1 | sed -e 's/\r$//' -e 's/[[:space:]]#.*$//' -e 's/[[:space:]]*$//' -e "s/^\(['\"]\)\(.*\)\1\$/\2/")
if [[ "$url" =~ ^https?://[^[:space:]]+$ ]]; then
  if ! curl -fsS --max-time 20 --retry 2 -H 'Title: GitLab maintenance alert' -d "$msg" "$url" >/dev/null; then
    echo "WARNING: could not deliver the alert to ALERT_URL; it is only in $ALERT_LOG and the journal" >&2
    rc=1
  fi
elif [[ -n "$url" ]]; then
  echo "WARNING: ALERT_URL in .env is not an http(s) URL; alert only in $ALERT_LOG and the journal" >&2
  rc=1
else
  echo "(ALERT_URL is not set in .env: nobody was notified; the alert is in $ALERT_LOG and the journal)" >&2
fi
exit $rc
