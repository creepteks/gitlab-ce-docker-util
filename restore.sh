#!/usr/bin/env bash
# Restore a backup bundle created by backup.sh / upgrade.sh, on this or a new server.
#
#   sudo ./restore.sh <bundle-dir>     Restore. Refuses if this server already holds
#                                      GitLab data or config, unless --force.
#   --force                            Replace existing data. The current data and
#                                      config are MOVED aside (never deleted) to
#                                      $GITLAB_HOME/{data,config}.pre-restore-<time>.
#   --yes                              Don't ask for confirmation.
#   --key-file <file>                  Decrypt with this key instead of BACKUP_KEY_FILE.
#   --allow-unencrypted                Accept a bundle that is not encrypted. Its
#                                      checksums only show it was not damaged, not
#                                      who made it; use it only if you trust where
#                                      it was stored.
#   --keep-local-stack                 Go on although docker-compose.yml or Caddyfile
#                                      here differ from the ones in the bundle.
#
# Steps: authenticate and verify the bundle -> write $GITLAB_HOME/.restore-in-progress
# -> stop Caddy and GitLab -> move old data aside -> restore /etc/gitlab (secrets)
# -> start the exact GitLab version of the bundle on empty data (git over SSH on
# 127.0.0.1 only) -> gitlab-backup restore -> verify -> restart GitLab for
# service -> start Caddy -> remove the marker.
#
# A restore counts as successful only if ALL of this holds: gitlab-backup exits
# 0 and its output has no database or repository failure; no table has fewer
# rows than the bundle recorded (equal, for a quiesced bundle); every project
# repository that had content at backup time has content now (and is identical,
# for a quiesced bundle); gitlab:doctor:secrets and gitlab:check are no worse
# than at backup time; and, for a quiesced bundle, the artifacts, LFS and
# uploads checks report no more failing files than at backup time (for an online
# bundle their result is a warning: files deleted while that backup ran look the
# same as lost ones). A bundle that fails its authentication or checksums is
# refused before anything is touched. If a later check fails, GitLab and Caddy
# are stopped and the marker blocks backups, upgrades and install. After a
# kill -9 or power loss the marker is there too, but the container may still
# run (SSH on 127.0.0.1, restart "no").
# The marker records how far the restore got (old_data=, old_config=, stage=).
# The last message of a failed run prints the ways out that apply in that state;
# while the marker exists install.sh, backup.sh and upgrade.sh print them too.
# .upgrade-in-progress and .frozen-for-migration describe the instance that is
# replaced. Once gitlab-backup restore has loaded the bundle they are set aside
# next to its data (<file>.pre-restore-<time>; the marker's upgrade_marker= and
# frozen_marker= lines say where), and if a newer version was replaced, that
# version is put on hold. So the restored instance can be accepted by hand with
# the one command the message prints, and going back to the old data brings its
# state files back with it. A verified restore deletes them.
# restore.sh does not install the timers. If they are missing at the end (a new
# server), its last message says so and names: sudo ./install.sh
# Git over SSH returns to its public port when GitLab is restarted for service,
# after verification; Caddy (HTTPS) starts only once GitLab is healthy again.
#
# Exit status:
#   0    restored, verified, GitLab in service and Caddy started. (If HTTPS does
#        not answer on this server yet, that is a warning: on a new server it
#        cannot before DNS points here.)
#   10   restored, verified and GitLab in service, the marker is removed, but
#        Caddy could NOT be started, so nothing is served over HTTPS. Fix what
#        the message names, then run: sudo ./install.sh
#        (install.sh --restore goes on after this status: it tries Caddy once
#        more and installs the timers.)
#   any other: not restored, or not verified. See the last message.
set -euo pipefail

cd "$(dirname "$(readlink -f "$0")")"
. ./lib.sh
# Status 10 is reserved for the one place at the end of this script that sets
# no_caddy. If the script ends with 10 for any other reason (a command that
# happens to fail with that status under set -e), the status becomes 1, so a
# caller can never take a failed restore for a verified one.
RC_NO_CADDY=10 no_caddy=0
trap '_run_exit_hooks || (( $? != RC_NO_CADDY || no_caddy )) || exit 1' EXIT

BUNDLE_ARG="" FORCE=0 ASSUME_YES=0 ALLOW_PLAIN=0 KEEP_LOCAL=0 KEY_FILE="" RETRY_OPTS="" BY_INSTALL=0
while (( $# )); do
  case "$1" in
    --force)  FORCE=1 ;;
    --yes|-y) ASSUME_YES=1 ;;
    --allow-unencrypted) ALLOW_PLAIN=1; RETRY_OPTS+=" $1" ;;
    --keep-local-stack)  KEEP_LOCAL=1; RETRY_OPTS+=" $1" ;;
    --called-by-install) BY_INSTALL=1 ;;    # internal: install.sh --restore installs the timers itself afterwards
    --key-file) [[ -n "${2:-}" ]] || die "--key-file needs a file"; KEY_FILE=$(readlink -f "$2"); shift
                RETRY_OPTS+=" --key-file $(q "$KEY_FILE")" ;;
    -h|--help) awk 'NR > 1 && /^#/ {print; next} NR > 1 {exit}' "$0"; exit 0 ;;
    -*) echo "unknown option: $1" >&2; exit 2 ;;
    *) [[ -z "$BUNDLE_ARG" ]] || die "only one bundle can be given"; BUNDLE_ARG=$1 ;;
  esac
  shift
done
[[ -n "$BUNDLE_ARG" ]] || die "usage: sudo ./restore.sh <bundle-dir> [--force] [--yes] [--key-file <file>] [--allow-unencrypted] [--keep-local-stack]"

require_root
load_env
[[ -z "$KEY_FILE" ]] || BACKUP_KEY_FILE=$KEY_FILE
take_lock
check_mounts

B=$(readlink -f "$BUNDLE_ARG")
verify_bundle "$B"
if [[ "$BUNDLE_ENCRYPTED" == no ]] && (( ! ALLOW_PLAIN )); then
  die "$B is not encrypted, so nothing shows who made it or that it was not changed on purpose
       (SHA256SUMS lies next to the data and only detects accidental damage). Restoring runs its
       contents as your GitLab. If it never left storage you trust, re-run with --allow-unencrypted."
fi
ver=$(manifest_get "$B" gitlab_version)
id=$(manifest_get "$B" backup_id)
expected_fp=$(manifest_get "$B" fingerprint)
fp_fields=$(manifest_get "$B" fingerprint_fields)
# A quiesced bundle (--migrate, pre-upgrade) must match exactly. For an online
# one the bundle records the rows counted in its database dump (or, for a table
# not found there and for bundles of earlier versions of these scripts, the
# lower of the counts before and after the dump); no table may hold fewer.
fp_mode=nodecrease; [[ "$(manifest_get "$B" quiesced)" == yes ]] && fp_mode=exact
[[ "$ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$fp_fields" =~ ^[a-z_\ ]+$ ]] || die "MANIFEST in $B is incomplete or malformed"
ext=""; [[ "$BUNDLE_ENCRYPTED" == no ]] || ext=.gpg
archive="$B/${id}_gitlab_backup.tar$ext"
case "$B/" in "$GITLAB_HOME/data/"*|"$GITLAB_HOME/config/"*) die "move the bundle out of $GITLAB_HOME/data or config first (that directory is replaced during restore)";; esac

bundle_domain=$(manifest_get "$B" domain)
[[ -z "$bundle_domain" || "$bundle_domain" == "$GITLAB_DOMAIN" ]] ||
  warn "bundle was taken from $bundle_domain, this .env serves $GITLAB_DOMAIN (fine for a rename; clone URLs will change)"

# --- Stack files ------------------------------------------------------------------
# GitLab settings live in docker-compose.yml (GITLAB_OMNIBUS_CONFIG). If the
# source server had settings this one lacks (object storage, registry, ...),
# GitLab skips that data on restore. The bundle's files are never installed or
# executed; a difference stops the restore until you have looked at it.

stack_tmp=$(mktemp -d)
on_exit stack "rm -rf -- '$stack_tmp'"
if [[ "$BUNDLE_ENCRYPTED" == yes ]]; then
  [[ -f "$B/stack.tar.gz.gpg" ]] || die "stack.tar.gz.gpg is missing from $B"
  gpg_sym decrypt "$B/stack.tar.gz.gpg" - | tar -C "$stack_tmp" -xz --no-same-owner || die "cannot read the stack files of $B"
else
  cp "$B"/stack/docker-compose.yml "$B"/stack/Caddyfile "$stack_tmp/" 2>/dev/null || true
fi
stack_diff=""
for f in docker-compose.yml Caddyfile; do
  if [[ ! -f "$stack_tmp/$f" ]]; then
    stack_diff+="--- the bundle has no $f"$'\n'
  elif ! d=$(diff -u --label "bundle: $f" --label "this server: $f" "$stack_tmp/$f" "$f"); then
    stack_diff+="$d"$'\n'
  fi
done
if [[ -n "$stack_diff" ]]; then
  echo; echo "The stack files of the bundle differ from the ones in $(pwd):"; echo
  printf '%s\n' "$stack_diff" | sed 's/^/    /'
  (( KEEP_LOCAL )) || die "docker-compose.yml / Caddyfile differ from the bundle's (see above).
       Copy the settings you need (usually lines in GITLAB_OMNIBUS_CONFIG) into the files here,
       then re-run with --keep-local-stack. Differences that only come from a newer version of
       these scripts (pinned Caddy image, logging, volume syntax) need no action."
  echo "    --keep-local-stack: continuing with the files of this server"
fi

# --- What is on this server now? ------------------------------------------------

existing=0
[[ -n "$(ls -A "$GITLAB_HOME/data" 2>/dev/null)" || -n "$(ls -A "$GITLAB_HOME/config" 2>/dev/null)" ]] && existing=1
if (( existing && ! FORCE )) && [[ -f "$RESTORE_MARKER" ]]; then
  die "$GITLAB_HOME holds what a restore that did not finish left behind:
$(sed 's/^/       /' "$RESTORE_MARKER")
       This run changed nothing: it does not replace existing data without --force.
$(explain_unfinished_restore)"
fi
if (( existing && ! FORCE )); then
  die "$GITLAB_HOME already contains GitLab data/config (GitLab $(v=$(data_version_quiet); echo "${v:-version unreadable}")).
       Re-run with --force to replace it; the current data is moved aside, not deleted.
       This run changed nothing. To see the state of the instance that is here (it is started if
       nothing is unresolved and it is not running), run: sudo ./install.sh"
fi

archive_kb=$(size_kb "$archive")
# gitlab-backup needs ~3x the archive while unpacking, plus the copy we place in backups/.
need_space "$(existing_dir "$GITLAB_HOME")" $(( archive_kb * 4 + 2097152 )) "restoring this bundle"

created=$(manifest_get "$B" created_utc)
cat <<EOF

About to restore:
  bundle:   $B  ($( [[ "$BUNDLE_ENCRYPTED" == yes ]] && echo "encrypted, authenticated with $BACKUP_KEY_FILE" || echo "NOT encrypted, origin not verified" ))
  version:  GitLab $ver   (created $created on $(manifest_get "$B" source_host))$( u=$(manifest_get "$B" unresolved_upgrade); [[ -z "$u" ]] || printf '\n            made while the upgrade %s was unresolved: an instance that was NOT verified after that upgrade' "$u" )
  into:     $GITLAB_HOME
  GitLab and Caddy are stopped now. Caddy stays down until the restore is verified;
  GitLab runs only for the restore itself, not reachable from outside.
EOF
if (( existing )); then
  cat <<EOF
  The existing data/config are MOVED to $GITLAB_HOME/{data,config}.pre-restore-<time>.
  Everything written to this instance after $created (issues, pushes, uploads,
  users, ...) is NOT in the bundle and will NOT be in the restored instance.
EOF
fi
if [[ -f "$MARKER" ]]; then
  cat <<EOF
  An upgrade is unresolved here ($(manifest_field "$MARKER" from) -> $(manifest_field "$MARKER" to)). This restore replaces that instance; once the
  bundle is loaded, .upgrade-in-progress is set aside with the old data.
EOF
fi
# The newest GitLab version that this restore replaces, if it is newer than the
# bundle: it goes on hold once the bundle is loaded. Looked for in
#  - the data;
#  - a GitLab container that runs or is being restarted (it may write its
#    version into the data while it is being stopped);
#  - the marker of an unresolved hop, if that hop had started the new version:
#    the marker says so (new_container=started), or a container of that version
#    exists and was started, or the version of the data cannot be read at all.
# A hop that never started the new version is not a rollback: nothing is held.
# All of this is known before the question below, and it is looked at again
# after the container has stopped.
replaced_newer() {  # replaced_newer <version of the data: X.Y.Z, empty or "unreadable"> -> prints the version to hold, or nothing
  local c=("$1") v to newest=""
  if [[ -f "$MARKER" ]]; then
    to=$(manifest_field "$MARKER" to)
    if [[ "$(manifest_field "$MARKER" new_container)" == started || "$1" == unreadable ]] ||
       { [[ "$(container_version)" == "$to" ]] && [[ "$(gitlab_state)" != created ]]; }; then c+=("$to"); fi
  fi
  if [[ -n "${cv_active:-}" ]]; then c+=("$cv_active"); fi
  for v in "${c[@]}"; do
    [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || continue
    [[ -n "$newest" && "$(printf '%s\n%s\n' "$v" "$newest" | sort -V | tail -n1)" == "$newest" ]] || newest=$v
  done
  [[ -n "$newest" && "$newest" != "$ver" && "$(printf '%s\n%s\n' "$newest" "$ver" | sort -V | tail -n1)" == "$newest" ]] || return 0
  echo "$newest"
}
cv_active=""; ! gitlab_active || cv_active=$(container_version)
dv_now=$(data_version_quiet)
[[ -n "$dv_now" || ! -e "$GITLAB_HOME/data/gitlab-rails/VERSION" ]] || dv_now=unreadable
hold_now=""   # not on another attempt whose marker says the old data was already moved: that attempt decided it
if (( existing )) && { [[ ! -f "$RESTORE_MARKER" ]] || [[ "$(_restore_old data)" == inplace ]]; }; then hold_now=$(replaced_newer "$dv_now"); fi
if [[ -n "$hold_now" ]]; then
  if [[ "$hold_now" == "$dv_now" ]]; then echo "  The data here is the newer GitLab $dv_now: once the bundle is loaded, $dv_now is put on hold"
  else echo "  GitLab $hold_now was being installed or started here: once the bundle is loaded, $hold_now is put on hold"; fi
  echo "  (the weekly job will not install it again; see $HOLD_FILE)."
fi
frozen_file=$FROZEN_MARKER   # in place, or set aside by an earlier attempt of this restore
[[ -f "$frozen_file" || ! -f "$RESTORE_MARKER" ]] || frozen_file=$(_restore_aside frozen_marker)
if [[ -n "$frozen_file" && -f "$frozen_file" ]]; then
  cat <<EOF
  THIS SERVER IS FROZEN for a move to another server ($(manifest_field "$frozen_file" frozen)). A restore that
  completes, or that you accept by hand, ENDS THE FREEZE: this server serves again. If the
  moved copy is in service elsewhere under the same name, the two will diverge.
EOF
fi
if (( ! ASSUME_YES )); then confirm "Proceed?" || exit 1; fi

# --- Prepare an empty instance of the bundle's exact version --------------------

image="gitlab/gitlab-ce:$ver-ce.0"
log "Getting $image (restore needs exactly the version the backup was made with)"
pull_image "$image" || die "could not pull $image"
# Caddy's image too, now, while a missing image or a full Docker disk still
# changes nothing: it is needed at the very end, after verification.
pull_image "$(caddy_image)" "$CADDY_IMAGE_KB" || die "could not pull $(caddy_image)"

# From here on the instance is not trustworthy until verification has passed.
# The marker is written first and survives a kill or reboot; it blocks backups,
# upgrades and install.sh. Any exit before the end also stops GitLab and Caddy.
# The marker always says what is true at that moment (lib.sh,
# check_no_unfinished_restore, lists its lines): each change replaces the file
# in one step, and a move is announced before it starts and confirmed after it.
while :; do   # the aside name carries the second; never reuse one
  stamp=$(date -u +%Y%m%dT%H%M%SZ)
  [[ -e "$GITLAB_HOME/data.pre-restore-$stamp" || -e "$GITLAB_HOME/config.pre-restore-$stamp" ]] || break
  sleep 1
done
prev=$(data_version_quiet)       # empty also for a VERSION file that cannot be read: such data can still be replaced
(( ! existing )) || [[ -n "$prev" || ! -e "$GITLAB_HOME/data/gitlab-rails/VERSION" ]] || prev=unreadable
mkdir -p "$GITLAB_HOME"
# Another attempt after an unfinished restore: what that attempt left in data/
# and config/ is not an instance to go back to. The marker keeps pointing at
# what was here before the first attempt; this attempt still moves the leftovers
# aside (they are never deleted), but does not record them as "the old data".
declare -A old=() aside=([upgrade_marker]="" [frozen_marker]="" [hold]="")
if [[ -f "$RESTORE_MARKER" ]]; then
  for k in upgrade_marker frozen_marker hold; do aside[$k]=$(manifest_field "$RESTORE_MARKER" "$k"); done
fi
for d in data config; do
  old[$d]=$( (( existing )) && [[ -e "$GITLAB_HOME/$d" ]] && echo "in place" || echo none )
  [[ -f "$RESTORE_MARKER" ]] || continue
  st=$(_restore_old "$d")
  case "$st" in
    inplace) continue ;;
    none)    old[$d]=none ;;
    moved\ *|gone\ *) old[$d]="moved to ${st#* }" ;;
    *)       old[$d]=unknown ;;
  esac
  [[ $d != data ]] || prev=$(manifest_field "$RESTORE_MARKER" previous_version)
done
marker_set() {  # marker_set <key> <value>
  { grep -v "^$1=" "$RESTORE_MARKER" || true; printf '%s=%s\n' "$1" "$2"; } > "$RESTORE_MARKER.new"
  sync "$RESTORE_MARKER.new" 2>/dev/null || true
  mv -f "$RESTORE_MARKER.new" "$RESTORE_MARKER"
}
cat > "$RESTORE_MARKER.new" <<EOF
bundle=$B
bundle_version=$ver
started=$(date -u +%FT%TZ)
previous_version=${prev:-none}
retry=sudo ./restore.sh $(q "$B") --force$RETRY_OPTS
old_data=${old[data]}
old_config=${old[config]}
stage=preparing
EOF
for k in upgrade_marker frozen_marker hold; do   # what an earlier attempt of this restore decided or moved
  [[ -z "${aside[$k]}" ]] || printf '%s=%s\n' "$k" "${aside[$k]}" >> "$RESTORE_MARKER.new"
done
sync "$RESTORE_MARKER.new" 2>/dev/null || true
mv -f "$RESTORE_MARKER.new" "$RESTORE_MARKER"
restore_failed() {
  docker compose stop gitlab caddy >/dev/null 2>&1 || true
  cat >&2 <<EOF

RESTORE NOT COMPLETED. GitLab and Caddy were stopped; nothing is being served.
(If they could not be stopped, check with: sudo docker compose ps)
$RESTORE_MARKER blocks backups, upgrades and install.sh until this is resolved.
$(explain_unfinished_restore)
EOF
}
on_exit restore restore_failed

log "Stopping Caddy and GitLab (nothing is served until the restore is verified)"
[[ -z "$(docker compose ps -a -q 2>/dev/null)" ]] || docker compose stop caddy gitlab
# The container has stopped: only now is the version of the data final (a GitLab
# that was starting may have written its own while it was being stopped). The
# marker's previous_version and the hold below are taken from this look, not
# from the one before the question.
if (( existing )) && [[ "${old[data]}" == "in place" ]]; then
  prev=$(data_version_quiet)
  [[ -n "$prev" || ! -e "$GITLAB_HOME/data/gitlab-rails/VERSION" ]] || prev=unreadable
  marker_set previous_version "${prev:-none}"
  marker_set hold "$(v=$(replaced_newer "$prev"); echo "${v:-none}")"
fi

if (( existing )); then
  for d in data config; do
    if [[ -e "$GITLAB_HOME/$d" ]]; then
      if [[ "${old[$d]}" == "in place" ]]; then
        marker_set "old_$d" "moving to $GITLAB_HOME/$d.pre-restore-$stamp"
        mv "$GITLAB_HOME/$d" "$GITLAB_HOME/$d.pre-restore-$stamp"
        marker_set "old_$d" "moved to $GITLAB_HOME/$d.pre-restore-$stamp"
        echo "    kept old $d at $GITLAB_HOME/$d.pre-restore-$stamp"
      else
        mv "$GITLAB_HOME/$d" "$GITLAB_HOME/$d.pre-restore-$stamp"
        echo "    moved the $d an earlier, unfinished restore left to $GITLAB_HOME/$d.pre-restore-$stamp"
      fi
    fi
  done
fi
mkdir -p "$GITLAB_HOME"/{data,logs,caddy/data,caddy/config}

log "Restoring /etc/gitlab (gitlab-secrets.json, SSH host keys, gitlab.rb)"
if [[ "$BUNDLE_ENCRYPTED" == yes ]]; then
  gpg_sym decrypt "$B/config.tar.gz.gpg" - | tar -C "$GITLAB_HOME" -xz
else
  tar -C "$GITLAB_HOME" -xzf "$B/config.tar.gz"
fi
[[ -f "$GITLAB_HOME/config/gitlab-secrets.json" ]] || die "config.tar.gz did not contain gitlab-secrets.json"

set_env_version "$ver"

# Until verification has passed the container runs "unverified": it does not
# come back by itself after a reboot, and git over SSH is published on
# 127.0.0.1 only. With Caddy stopped, nothing of it is reachable from outside.
unverified=(env GITLAB_RESTART_POLICY=no "GITLAB_SSH_PUBLISH=127.0.0.1:$GITLAB_SSH_PORT")

log "Starting an empty GitLab $ver (first boot takes a few minutes)"
"${unverified[@]}" docker compose up -d --no-deps --force-recreate gitlab
rc=0; wait_healthy 30 || rc=$?
(( rc == 0 )) || { explain_unhealthy "$rc"; die "fresh GitLab $ver did not start; nothing restored yet"; }
confirm_pinned_version
[[ "$(data_version)" == "$ver" ]] || die "started GitLab reports data version $(data_version), expected $ver"

# --- Restore --------------------------------------------------------------------

log "Copying archive into the container's backup directory"
mkdir -p "$GITLAB_HOME/data/backups" "$LOG_DIR"; chmod 700 "$LOG_DIR"
if [[ "$BUNDLE_ENCRYPTED" == yes ]]; then
  gpg_sym decrypt "$archive" "$GITLAB_HOME/data/backups/${id}_gitlab_backup.tar" || die "could not decrypt the archive"
  [[ "$(sha256sum "$GITLAB_HOME/data/backups/${id}_gitlab_backup.tar" | cut -d' ' -f1)" == "$(manifest_get "$B" archive_sha256)" ]] ||
    die "the decrypted archive does not match the checksum in the MANIFEST (disk problem?)"
else
  cp "$archive" "$GITLAB_HOME/data/backups/"
  ( cd "$GITLAB_HOME/data/backups" && grep " \./${id}_gitlab_backup.tar$" "$B/SHA256SUMS" | sed 's# \./# #' | sha256sum --quiet -c - ) ||
    die "archive copy does not match its checksum (disk problem?)"
fi
gl chown git:git "/var/opt/gitlab/backups/${id}_gitlab_backup.tar"

log "Stopping web and background jobs"
gl gitlab-ctl stop puma
gl gitlab-ctl stop sidekiq

restore_log="$LOG_DIR/restore-$stamp.log"
log "Running gitlab-backup restore (this can take a long time; full output in $restore_log)"
rc=0
docker compose exec -T -e GITLAB_ASSUME_YES=1 gitlab gitlab-backup restore BACKUP="$id" force=yes 2>&1 | tee "$restore_log" || rc=$?
(( rc == 0 )) || die "gitlab-backup restore FAILED (exit $rc). The instance is in an unknown state.
       Old data (if any) was moved aside, not deleted; where it is, is at the end of this output."
gl rm -f "/var/opt/gitlab/backups/${id}_gitlab_backup.tar" || true

# The bundle's data is loaded: what is in data/ now is no longer the instance
# that .upgrade-in-progress or .frozen-for-migration were written for. Before
# the stage changes (from here on the result can be accepted by hand):
#  - If a newer version was replaced (the rollback of a hop, verified or not),
#    that version goes on hold, so the weekly timer does not install it again
#    next Sunday, whether this restore passes its checks or you accept it.
#  - The two state files are set aside with the data they describe. Each move
#    is announced in the marker before it starts and confirmed after it.
# Which version: decided when the old container had stopped, and kept in the
# marker across attempts (hold=). A marker written before that line existed has
# only previous_version; then that version, or the to= of an unresolved hop, decides.
failed_to=$(manifest_field "$RESTORE_MARKER" hold)
if [[ -z "$failed_to" ]]; then
  failed_to=$prev
  [[ "$failed_to" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || ! -f "$MARKER" ]] || failed_to=$(manifest_field "$MARKER" to)
fi
if [[ "$failed_to" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$failed_to" != "$ver" &&
      "$(printf '%s\n%s\n' "$failed_to" "$ver" | sort -V | tail -n1)" == "$failed_to" ]]; then
  is_held "$failed_to" || echo "    GitLab $failed_to is now on hold: unattended upgrades will not try it again ($HOLD_FILE)."
  hold_version "$failed_to" "rolled back to $ver with restore.sh"
fi
set_aside() {  # set_aside <state file> <marker key>
  [[ -f "$1" ]] || return 0
  marker_set "$2" "moving to $1.pre-restore-$stamp"
  mv -f "$1" "$1.pre-restore-$stamp"
  marker_set "$2" "moved to $1.pre-restore-$stamp"
  echo "    $(basename "$1") described the instance that was replaced; kept as $1.pre-restore-$stamp"
}
set_aside "$MARKER" upgrade_marker
set_aside "$FROZEN_MARKER" frozen_marker
marker_set stage verifying

# --- Verify ---------------------------------------------------------------------
# Every check below can fail the restore. They all run, so one run shows
# everything that is wrong.

ok=1
fail() { warn "$*"; ok=0; }

log "Verifying the restore, part 1: restore output, row counts, repositories (web and jobs still stopped)"
if scan_restore_log "$restore_log"; then
  echo "    restore log:  no database or repository errors"
else
  fail "gitlab-backup restore exited 0 but its output shows failures (listed above; full output: $restore_log)"
fi

actual_fp=$(data_fingerprint "$fp_fields") || { fail "could not read row counts"; actual_fp=""; }
if [[ -n "$actual_fp" ]]; then
  if compare_fingerprint "$fp_fields" "$expected_fp" "$actual_fp" "$fp_mode"; then
    echo "    row counts:   match the bundle ($fp_mode; $fp_fields: $actual_fp)"
  else
    fail "row counts differ from the ones recorded in the bundle (see above)"
  fi
fi

if [[ -f "$B/repo-checksums.txt" ]]; then
  if ! repo_checksums "$LOG_DIR/restore-repo-checksums.txt"; then
    fail "could not compute repository checksums (gitlab:git:checksum_projects)"
  elif compare_repo_checksums "$B/repo-checksums.txt" "$LOG_DIR/restore-repo-checksums.txt" "$( [[ $fp_mode == exact ]] && echo exact || echo online )"; then
    echo "    repositories: all $(repos_with_content "$B/repo-checksums.txt") project repositories that had content at backup time have content now"
  else
    fail "project repositories are missing or differ after the restore (see above)"
  fi
else
  echo "    repositories: this bundle has no repository checksums (made by an older version of these scripts);"
  echo "                  only the restore log was checked for repository errors"
fi

# The documented step after a restore; without it the UI can show wrong counts.
gl gitlab-psql -c 'SET statement_timeout = 0; ANALYZE;' >/dev/null 2>&1 || warn "ANALYZE after the restore failed (not fatal)"

log "Restarting GitLab on the restored data (still not reachable from outside)"
"${unverified[@]}" docker compose up -d --no-deps --force-recreate gitlab
rc=0; wait_healthy 30 || rc=$?
(( rc == 0 )) || { explain_unhealthy "$rc"; die "GitLab did not come back after the restore"; }
confirm_pinned_version

log "Verifying the restore, part 2: GitLab's own checks"
base_sec=$(manifest_get "$B" secrets_failures); [[ "$base_sec" =~ ^[0-9]+$ ]] || base_sec=0
base_chk=$(manifest_get "$B" check_failures);   [[ "$base_chk" =~ ^[0-9]+$ ]] || base_chk=0
if ! n=$(secrets_failures restore-doctor-secrets.log); then
  fail "gitlab:doctor:secrets could not be run (see $LOG_DIR/restore-doctor-secrets.log)"
elif (( n > base_sec )); then
  fail "gitlab:doctor:secrets: $n row(s) cannot be decrypted (the source had $base_sec at backup time); see $LOG_DIR/restore-doctor-secrets.log"
else
  echo "    secrets:      encrypted columns decrypt with the restored gitlab-secrets.json ($n failures, $base_sec at backup time)"
fi
if ! n=$(gitlab_check_failures restore-gitlab-check.log); then
  fail "gitlab:check could not be run (see $LOG_DIR/restore-gitlab-check.log)"
elif (( n > base_chk )); then
  fail "gitlab:check reports $n problem(s) (the source had $base_chk at backup time); see $LOG_DIR/restore-gitlab-check.log"
else
  echo "    gitlab:check: $n problem(s) ($base_chk at backup time)"
fi
# Files. A quiesced bundle recorded what these checks said at backup time, and
# the restore may not be worse. For an online bundle a failure is reported but
# does not fail the restore: files that were deleted while the backup ran (an
# expired CI artifact, for example) are still rows in its database dump, and
# that cannot be told apart from a file the restore lost.
for t in artifacts lfs uploads; do
  base=$(manifest_get "$B" "${t}_failures"); [[ "$base" =~ ^[0-9]+$ ]] || base=0
  if ! n=$(file_check_failures "$t" "restore-$t-check.log"); then
    fail "gitlab:$t:check could not be run (see $LOG_DIR/restore-$t-check.log)"
  elif (( n > base )) && [[ "$fp_mode" == exact ]]; then
    fail "gitlab:$t:check: $n file(s) missing, damaged or without a checksum (the source had $base at backup time); see $LOG_DIR/restore-$t-check.log, or run it with VERBOSE=1 for the list"
  elif (( n > 0 )) && [[ "$fp_mode" != exact ]]; then
    warn "gitlab:$t:check: $n file(s) missing, damaged or without a checksum (see $LOG_DIR/restore-$t-check.log; VERBOSE=1 lists them).
         This does not fail the restore of an online bundle: the same is reported for files that were deleted while
         the backup ran, and for files that had no checksum on the source. Compare with the source if you can."
  else
    echo "    $t: $n file(s) fail the check$( [[ "$fp_mode" != exact ]] || echo " ($base at backup time)" )"
  fi
done

(( ok )) || die "the restore finished but verification FAILED (see the warnings above).
       If you have looked at each finding and decided the instance is good anyway
       (for example the source instance already had the same damaged files), you can
       accept it by hand; the command is repeated at the end of this output."
marker_set stage verified

# Verified: recreate the container with its normal restart policy and SSH port.
# From here on git over SSH is on its public port again. The marker stays until
# GitLab is healthy again; only then is Caddy (HTTPS) started.
log "Verification passed. Putting GitLab into service"
docker compose up -d --no-deps --force-recreate gitlab
rc=0; wait_healthy 30 || rc=$?
(( rc == 0 )) || { explain_unhealthy "$rc"; die "the restore was verified, but GitLab did not become healthy when started for service.
       Look at the log lines above; what to do once the cause is fixed is at the end of this output."; }
confirm_pinned_version
# Caddy first, the marker last: if this run is killed in between, the marker is
# still there and the next backup run reports it. "apply": Caddy is created
# anew, so it runs with the Caddyfile that is in this directory now.
caddy_rc=0; ( recreate_caddy apply ) || caddy_rc=$?
off_exit restore
# The restore marker goes, and with it the state files of the instance that was
# replaced (set aside above; nothing offers a way back to that instance now).
was_frozen=0; [[ -z "$(_restore_aside frozen_marker)" && ! -f "$FROZEN_MARKER" ]] || was_frozen=1
rm -f "$RESTORE_MARKER" "$RESTORE_MARKER.new" "$MARKER" "$FROZEN_MARKER" \
  "$MARKER".pre-restore-* "$FROZEN_MARKER".pre-restore-*
# What is said and returned now depends on Caddy only; the restore itself is done.
case $caddy_rc in
  0) log "Restore of GitLab $ver complete and verified: https://$GITLAB_DOMAIN" ;;
  3) warn "Caddy is running but https://$GITLAB_DOMAIN does not answer on this server yet.
         On a new server this is expected until DNS points here; then run: sudo docker compose restart caddy
         Otherwise look at: sudo docker compose logs caddy"
     log "Restore of GitLab $ver complete and verified: https://$GITLAB_DOMAIN" ;;
  *) log "GitLab $ver is restored, verified and running. Caddy could NOT be started (see the end of this output)" ;;
esac
(( existing )) && echo "    What restores moved aside is kept in $GITLAB_HOME/*.pre-restore-* (this run: *.pre-restore-$stamp) — delete it once you are satisfied."
echo "    Note: CI runners, webhooks and integrations pointing at the old host need DNS to move (or re-registration if the URL changed)."
(( ! was_frozen )) || warn "this server was frozen for a move to another server; that freeze has ended with this restore.
         Make sure no other server serves https://$GITLAB_DOMAIN with a copy of this data."
# restore.sh installs no timers. On a server where install.sh has not put them
# (a new server whose install.sh --restore stopped at a failed restore, and this
# run is the retry), say so: otherwise the restored instance has no daily backup.
timer_note=""
if [[ ! -s /etc/systemd/system/gitlab-backup.timer || ! -s /etc/systemd/system/gitlab-patch-upgrade.timer ||
      -n "$(ls /etc/systemd/system/.gitlab-*.first-enable 2>/dev/null)" ]]; then
  timer_note="the backup and patch timers are NOT installed on this server: there is NO AUTOMATIC BACKUP of the
         restored instance, and no alert if something fails. Install them now: sudo ./install.sh"
elif ! systemctl is-enabled --quiet gitlab-backup.timer 2>/dev/null; then
  timer_note="gitlab-backup.timer is disabled: there is NO AUTOMATIC BACKUP. Turn it on with: sudo systemctl enable --now gitlab-backup.timer"
fi
[[ -z "$timer_note" ]] || (( BY_INSTALL )) || warn "$timer_note"
if (( caddy_rc != 0 && caddy_rc != 3 )); then
  printf 'ERROR: %s\n' "the restore of GitLab $ver is complete and verified and GitLab is running, but Caddy could not be
       started (see the message above), so nothing is served over HTTPS. Fix that, then run: sudo ./install.sh
       (Exit status $RC_NO_CADDY. If install.sh --restore started this restore, it goes on from here by itself.)" >&2
  no_caddy=1
  exit "$RC_NO_CADDY"
fi
