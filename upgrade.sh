#!/usr/bin/env bash
# Upgrade GitLab CE following GitLab's official upgrade path.
#
#   sudo ./upgrade.sh               Upgrade to the newest release, stopping at every
#                                   required stop on the way (verified backup before each hop).
#   sudo ./upgrade.sh --patch-only  Only apply the newest patch of the current minor
#                                   (e.g. 19.5.1 -> 19.5.4).
#   sudo ./upgrade.sh --one-hop     Do a single hop, then stop.
#   sudo ./upgrade.sh --dry-run     Show the planned path, change nothing.
#   --yes                           Don't ask for confirmation.
#   --scheduled                     What the weekly timer runs: like --patch-only --yes if
#                                   AUTO_PATCH=yes in .env; otherwise it upgrades nothing and
#                                   only alerts when a patch is available. Never retries a
#                                   version that was rolled back (see $GITLAB_HOME/.upgrade-hold).
#
# Every run except --dry-run first cleans up after a backup or upgrade run that
# was killed outright: it removes that run's unfinished bundle and archive and
# starts web and background jobs again if they were left stopped. It does so
# only once the guards have passed (no unfinished restore or upgrade, instance
# not frozen), and also when there is nothing to upgrade.
#
# Safety model: a hop happens only when GitLab is healthy, all background
# migrations are finished (none failed), and a verified backup bundle was written
# with web and background jobs stopped, so it holds everything up to the switch.
# While a hop runs, $GITLAB_HOME/.upgrade-in-progress exists. It is removed only
# if ALL of this holds for the new version: it becomes healthy, it runs the
# target version, no database migration is pending, no table has fewer rows than
# in the bundle (of the tables that bundle counted), and gitlab:doctor:secrets
# and gitlab:check are no worse than before. Otherwise the marker stays and
# blocks upgrade.sh and install.sh until a person decides (the daily backup
# continues, labelled "unverified").
# There is NO automatic rollback by starting the old image: the database has
# already been migrated, and an older GitLab on a newer schema corrupts it.
# The only rollback is ./restore.sh with the pre-upgrade bundle; it loses what
# was written after the hop.
set -euo pipefail

cd "$(dirname "$(readlink -f "$0")")"
. ./lib.sh

PATCH_ONLY=0 ONE_HOP=0 DRY_RUN=0 ASSUME_YES=0 SCHEDULED=0
for a in "$@"; do
  case "$a" in
    --patch-only)  PATCH_ONLY=1 ;;
    --scheduled)   SCHEDULED=1; PATCH_ONLY=1; ASSUME_YES=1 ;;
    --one-hop)     ONE_HOP=1 ;;
    --dry-run)     DRY_RUN=1 ;;
    --yes|-y)      ASSUME_YES=1 ;;
    --skip-backup) die "--skip-backup was removed: every hop needs a restorable backup" ;;
    -h|--help)     awk 'NR > 1 && /^#/ {print; next} NR > 1 {exit}' "$0"; exit 0 ;;
    *) echo "unknown option: $a" >&2; exit 2 ;;
  esac
done

require_root
for c in jq curl flock sha256sum; do command -v "$c" >/dev/null || die "$c is required"; done
load_env
# The timer waits for a running backup instead of skipping the week.
take_lock $(( SCHEDULED ? 7200 : 0 ))
if (( SCHEDULED )) && [[ -f "$FROZEN_MARKER" ]]; then
  log "This instance was frozen for a move to another server ($FROZEN_MARKER); nothing is upgraded here any more"
  alert_if_frozen_but_running
  exit 0
fi
preflight
check_container_in_service

# A backup or upgrade run that was killed outright (SIGKILL, power loss) leaves
# an unfinished bundle and archive behind and, if it had stopped web and jobs
# for a snapshot, leaves them stopped. Cleaned up here, before any of the early
# exits below ("up to date", AUTO_PATCH=no, a version on hold), so the weekly
# run does it too. The guards above have passed and the lock is held, so no
# restore, hop or backup is in progress and the instance is not frozen.
# Starting services that run is a no-op. Not under --dry-run: it changes nothing.
if (( ! DRY_RUN )); then
  sweep_backup_leftovers
  start_web_and_jobs
fi

current=$(data_version)
[[ -n "$current" ]] || die "$(explain_no_data ": nothing to upgrade.")"

# --- Data sources ----------------------------------------------------------

# Every stable X.Y.Z release published on Docker Hub, sorted.
fetch_releases() {
  local url="https://hub.docker.com/v2/repositories/gitlab/gitlab-ce/tags?page_size=100&name=-ce.0"
  local page pages=0
  while [[ -n "$url" && "$url" != "null" ]]; do
    page=$(curl -fsS --retry 3 --max-time 30 "$url") || return 1
    jq -r '.results[].name' <<<"$page" || return 1
    url=$(jq -r '.next' <<<"$page")
    (( ++pages < 100 )) || return 1
  done | { grep -E '^[0-9]+\.[0-9]+\.[0-9]+-ce\.0$' || true; } | sed 's/-ce\.0$//' | sort -uV
}

# Required stops (MAJOR.MINOR) from GitLab's own upgrade-path definition.
fetch_required_stops() {
  curl -fsS --retry 3 --max-time 30 https://gitlab.com/gitlab-org/gitlab/-/raw/master/config/upgrade_path.yml |
    awk '/major:/ {maj=$NF} /minor:/ {print maj "." $NF}' | sort -uV
}

latest_patch_of() { grep -E "^${1//./\\.}\.[0-9]+$" <<<"$RELEASES" | tail -n1 || true; }
mm() { cut -d. -f1,2 <<<"$1"; }
ver_gt() { [[ "$1" != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" == "$1" ]]; }

log "Fetching release list from Docker Hub"
RELEASES=$(fetch_releases) || die "could not fetch tags from Docker Hub"
[[ -n "$RELEASES" ]] || die "empty tag list from Docker Hub"
grep -qxF "$current" <<<"$RELEASES" || warn "current version $current is not in Docker Hub's list (continuing)"
latest=$(tail -n1 <<<"$RELEASES")

if (( ! PATCH_ONLY )); then
  log "Fetching GitLab required upgrade stops"
  STOPS=$(fetch_required_stops) || die "could not fetch upgrade_path.yml; refusing to cross minor versions blind (use --patch-only)"
  [[ $(wc -l <<<"$STOPS") -ge 5 ]] || die "upgrade_path.yml parsed to almost nothing; refusing to guess the path"
  # GitLab's rule since 17.5: required stops are X.2, X.5, X.8 and X.11. Every one
  # of them between the current minor and the newest one must be in the list that
  # was just fetched, or that list is incomplete and a stop could be skipped.
  cur_mm=$(mm "$current"); latest_mm=$(mm "$latest")
  for (( major = ${cur_mm%.*}; major <= ${latest_mm%.*}; major++ )); do
    (( major >= 18 )) || continue
    for minor in 2 5 8 11; do
      if ver_gt "$major.$minor.0" "$cur_mm.999" && ver_gt "$latest_mm.0" "$major.$minor.0"; then
        grep -qx "$major.$minor" <<<"$STOPS" ||
          die "upgrade_path.yml does not list $major.$minor, which GitLab's rule (stops at X.2, X.5, X.8, X.11) says is a required stop
       between $current and $latest. The list looks incomplete; not planning a path from it. Try again later."
      fi
    done
  done
fi

# Next version to jump to from $1.
next_hop() {
  local from=$1 from_mm stop p
  from_mm=$(mm "$from")
  if (( PATCH_ONLY )); then latest_patch_of "$from_mm"; return; fi
  # First the newest patch of the current minor (GitLab's recommendation).
  p=$(latest_patch_of "$from_mm")
  if [[ -n "$p" ]] && ver_gt "$p" "$from"; then echo "$p"; return; fi
  # Then the next required stop between us and latest. A stop that has no
  # release on Docker Hub is never skipped: the tag list must be incomplete.
  while read -r stop; do
    if ver_gt "$stop.999" "$from_mm.999" && ! ver_gt "$stop.0" "$latest"; then
      p=$(latest_patch_of "$stop")
      [[ -n "$p" ]] || die "required stop $stop lies between $from and $latest, but Docker Hub lists no $stop.x release.
       Not skipping a required stop; try again later or check the tag list."
      echo "$p"; return
    fi
  done <<<"$STOPS"
  echo "$latest"
}

# --- Plan --------------------------------------------------------------------

plan=() v=$current
while :; do
  n=$(next_hop "$v") || exit 1
  [[ -n "$n" ]] && ver_gt "$n" "$v" || break
  plan+=("$n"); v=$n
  (( ONE_HOP )) && break
done

# A patch-only run never leaves the minor version, so by itself it would report
# "up to date" for ever once that minor is out of maintenance. GitLab maintains
# the current minor and the two before it.
if (( PATCH_ONLY )); then
  newer=$(sed 's/\.[0-9]*$//' <<<"$RELEASES" | sort -uV | awk -v c="$(mm "$current")" 'f {n++} $0 == c {f = 1} END {print n + 0}')
  if (( newer >= 3 )); then
    msg="GitLab $(mm "$current") no longer gets security fixes ($newer newer minor versions exist, newest release $latest). Patch upgrades cannot fix that; plan a full upgrade: sudo ./upgrade.sh --dry-run"
    warn "$msg"; (( ! SCHEDULED )) || alert "$msg"
  elif (( newer > 0 )); then
    echo "    note: $newer newer minor version(s) exist (newest release $latest); --patch-only stays on $(mm "$current")"
  fi
fi

if (( ${#plan[@]} == 0 )); then
  log "GitLab $current is up to date ($( (( PATCH_ONLY )) && echo "newest patch of $(mm "$current")" || echo "newest release"))"
  exit 0
fi

log "Upgrade path: $current -> $(echo "${plan[*]}" | sed 's/ / -> /g')"
(( DRY_RUN )) && exit 0

# A version that failed here before and was rolled back is not tried again
# unattended. A person can retry it by answering the question below.
for target in "${plan[@]}"; do
  is_held "$target" || continue
  held="GitLab $target is on hold: $(grep "^${target//./\\.} " "$HOLD_FILE" | cut -d' ' -f2-)"
  if (( SCHEDULED )); then
    alert "$held. It is not retried automatically; a newer patch release will be. To retry by hand: sudo ./upgrade.sh --patch-only"
    exit 0
  fi
  (( ! ASSUME_YES )) || die "$held.
       Not retrying with --yes. Run without --yes to confirm, or remove its line from $HOLD_FILE."
  warn "$held"
  confirm "Try $target again?" || exit 1
done

# The weekly timer only applies patches when AUTO_PATCH=yes; otherwise it tells you.
if (( SCHEDULED )) && [[ "${AUTO_PATCH:-}" != yes ]]; then
  alert "GitLab ${plan[0]} is available (running $current). AUTO_PATCH is not 'yes' in .env, so it was NOT applied. Apply it with: sudo ./upgrade.sh --patch-only"
  exit 0
fi
if (( ! ASSUME_YES )); then
  echo "    GitLab is unavailable during each hop: web and background jobs stop for the backup, then the new version starts."
  confirm "Proceed?" || exit 1
fi

# --- Execute ----------------------------------------------------------------

rc=0; wait_healthy 15 || rc=$?
(( rc == 0 )) || { explain_unhealthy "$rc" start; die "GitLab is not healthy before upgrading; fix that first"; }
confirm_pinned_version

# Exit hook "hop": armed from the moment the pre-upgrade bundle exists until the
# hop is verified. Whatever ends the run in between (an error, a signal, a
# failed check), the last thing printed says what is true at that point: where
# the bundle is, whether the marker was written, what became of the container,
# and the ways out. Before `docker compose up` was called the container is
# certainly the old one, and web and jobs (stopped for the bundle) are started
# in it again. Afterwards that is done only if the container that ran before is
# still the running one; nothing is run inside a container that is being
# replaced or is booting the new version.
hop_ended_early() {
  local c
  # Ended in the instant after the marker of a verified hop was removed: nothing to report.
  if (( up_called )) && [[ ! -e "$MARKER" ]]; then return 0; fi
  if (( ! up_called )); then
    start_web_and_jobs
    c="The GitLab $current container was not touched; web and background jobs were started in it again."
  elif [[ -n "$cid_before" && "$(gitlab_running_cid)" == "$cid_before" ]]; then
    start_web_and_jobs
    c="The GitLab $current container is still the running one; web and background jobs were started in it again."
  else
    c="The GitLab container was replaced or was being replaced; this script did not stop it and ran nothing in it.
         What runs now: sudo docker compose ps"
  fi
  if [[ ! -e "$MARKER" ]]; then
    warn "the hop $current -> $target did not start and nothing was changed.
         $c
         The pre-upgrade bundle had been written and is kept: $BUNDLE"
  else
    warn "the hop $current -> $target ended before GitLab $target was verified.
         $c
         Pre-upgrade bundle: $BUNDLE
         $MARKER stays, so:"
    explain_failed_upgrade | sed 1d >&2
  fi
}

for target in "${plan[@]}"; do
  log "Hop $current -> $target"
  image="gitlab/gitlab-ce:$target-ce.0"

  wait_migrations

  # Pull before anything else changes, so a registry outage or a full Docker
  # disk leaves no trace.
  pull_image "$image" || die "could not pull $image (nothing changed, still on $current)"

  # Web and background jobs are stopped for this bundle and stay stopped until
  # the new version starts: it holds everything written up to the switch, and
  # its row counts are exactly the state the new version starts from. If
  # anything fails before the switch, the exit hook starts them again.
  BUNDLE=""
  create_bundle pre-upgrade yes
  # The bundle exists: from here the hook of create_bundle ("no bundle was
  # made") is replaced by the one for a hop.
  up_called=0 cid_before=$(gitlab_running_cid)
  on_exit hop hop_ended_early
  off_exit services
  before=$(manifest_get "$BUNDLE" fingerprint); fields=$(manifest_get "$BUNDLE" fingerprint_fields)
  base_chk=$(manifest_get "$BUNDLE" check_failures);   [[ "$base_chk" =~ ^[0-9]+$ ]] || base_chk=0
  base_sec=$(manifest_get "$BUNDLE" secrets_failures); [[ "$base_sec" =~ ^[0-9]+$ ]] || base_sec=0

  # From here on, a failure leaves the marker and blocks further automation.
  printf 'from=%s\nto=%s\nbundle=%s\nstarted=%s\n' "$current" "$target" "$BUNDLE" "$(date -u +%FT%TZ)" > "$MARKER"
  set_env_version "$target"
  up_called=1
  docker compose up -d --no-deps gitlab
  # Recorded for the ways out (lib.sh, explain_failed_upgrade): from here on a
  # container of the new version has been started on the data.
  echo "new_container=started" >> "$MARKER"

  # The new version is not stopped; the marker and the alert bring in a person.
  # What the state means and the ways out of it are the text every other script
  # prints for this marker (explain_failed_upgrade), for the disk and the
  # container as they are at this moment.
  failed() {
    off_exit hop   # this message says it all
    die "$1
       GitLab $target was not stopped or rolled back by this script, and $MARKER stays, so:
$(explain_failed_upgrade | sed 1d)
       Pre-upgrade bundle: $BUNDLE"
  }

  rc=0; wait_healthy 60 || rc=$?
  (( rc == 0 )) || { explain_unhealthy "$rc"; failed "GitLab $target did not come up: it did not answer in time, or its container keeps exiting."; }

  rv=$(running_version || true); dv=$(data_version_quiet); cv=$(container_version)
  [[ "$rv" == "$target" && "$dv" == "$target" && ( "$cv" == "$target" || "$cv" == unknown ) ]] ||
    failed "after the hop GitLab reports version '${rv:-?}' (data: '${dv:-?}', image of the container: '${cv:-none}'), expected $target."

  # The VERSION file is written before the migrations run, so it proves little.
  # This task exits non-zero if any database migration has not been applied.
  gl gitlab-rake db:abort_if_pending_migrations >"$LOG_DIR/upgrade-pending-migrations.log" 2>&1 ||
    failed "database migrations are pending or their state cannot be read (see $LOG_DIR/upgrade-pending-migrations.log)."

  after=$(data_fingerprint "$fields") || failed "GitLab is up but the row counts could not be read (tables: $fields).
       If the new version renamed one of these tables, that explains it and the upgrade may be fine."
  compare_fingerprint "$fields" "$before" "$after" nodecrease ||
    failed "row counts are LOWER than in the pre-upgrade bundle (see above).
       This also happens when users, scheduled deletion jobs or a migration of the new version removed rows
       in the first minutes after it started; if that explains the numbers, the upgrade is fine."

  n=$(secrets_failures upgrade-doctor-secrets.log) || failed "gitlab:doctor:secrets could not be run (see $LOG_DIR/upgrade-doctor-secrets.log)."
  (( n <= base_sec )) || failed "gitlab:doctor:secrets: $n row(s) cannot be decrypted, $base_sec before the hop (see $LOG_DIR/upgrade-doctor-secrets.log)."
  n=$(gitlab_check_failures upgrade-gitlab-check.log) || failed "gitlab:check could not be run (see $LOG_DIR/upgrade-gitlab-check.log)."
  (( n <= base_chk )) || failed "gitlab:check reports $n problem(s), $base_chk before the hop (see $LOG_DIR/upgrade-gitlab-check.log)."

  rm -f "$MARKER"
  off_exit hop
  unhold_version "$target"
  # The image of the version just left is of no use any more (a rollback pulls
  # what it needs); left in place, one image per patch would fill Docker's disk.
  docker image rm "gitlab/gitlab-ce:$current-ce.0" >/dev/null 2>&1 || true
  log "Now on $target (backup kept: $BUNDLE)"
  current=$target
done

# Bundles made by this run are never pruned by it, so the one taken on the
# version you started from survives a long multi-hop upgrade.
prune_bundles pre-upgrade
docker image prune -f >/dev/null || true
log "Done. GitLab $current"
