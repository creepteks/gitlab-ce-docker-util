#!/usr/bin/env bash
# Create a verified, self-contained backup bundle of this GitLab instance.
#
#   sudo ./backup.sh                  Online backup (GitLab keeps serving). Label: manual (never deleted
#                                     by these scripts)
#   sudo ./backup.sh --scheduled      Same, label "scheduled" (pruned to BACKUP_KEEP; used by the daily timer).
#                                     While an upgrade is unresolved the label is "unverified" instead,
#                                     with its own BACKUP_KEEP, so these never push out "scheduled" ones.
#   sudo ./backup.sh --migrate        Final snapshot for moving to a new server: stops web + background
#                                     jobs so nothing changes during the dump, then STOPS the GitLab
#                                     container and freezes this instance (users get 502; it stays down
#                                     across reboots; backups and upgrades here are switched off).
#                                     To abandon the move:
#                                       sudo rm <GITLAB_HOME>/.frozen-for-migration && sudo ./install.sh
#   --keep-running                    With --migrate: start web + jobs again after the dump, no freeze.
#                                     Changes made afterwards are not in the bundle.
#
# Bundles go to $BACKUP_DIR (default $GITLAB_HOME/bundles). Each contains the
# gitlab-backup archive, /etc/gitlab (incl. gitlab-secrets.json), the stack files,
# a MANIFEST and SHA256SUMS; with BACKUP_ENCRYPT=yes they are gpg-encrypted with
# the key in BACKUP_KEY_FILE. Copy them OFF this server; see README.
#
# A bundle is only written if: GitLab is healthy, gitlab-backup exits 0, the
# archive holds the database dump of this version, every compressed member and
# every repository bundle in it passes its integrity check, there is at least one
# repository manifest per project and a bundle for every repository its manifest
# says has content, gitlab-secrets.json is in it, and the copy in BACKUP_DIR
# hashes (or decrypts) to what was written. The row counts a restore is compared
# with are counted from the database dump itself. --migrate also records what the
# artifacts/LFS/uploads checks say (they read every such file) once web is stopped.
set -euo pipefail

cd "$(dirname "$(readlink -f "$0")")"
. ./lib.sh

LABEL=manual MIGRATE=0 KEEP_RUNNING=0 SCHEDULED=0
for a in "$@"; do
  case "$a" in
    --scheduled)    SCHEDULED=1 ;;
    --migrate)      MIGRATE=1 ;;
    --keep-running) KEEP_RUNNING=1 ;;
    -h|--help)      awk 'NR > 1 && /^#/ {print; next} NR > 1 {exit}' "$0"; exit 0 ;;
    *) echo "unknown option: $a" >&2; exit 2 ;;
  esac
done
(( ! (MIGRATE && SCHEDULED) )) || die "--migrate and --scheduled cannot be combined"
(( MIGRATE || ! KEEP_RUNNING )) || die "--keep-running only makes sense with --migrate"
(( ! SCHEDULED )) || LABEL=scheduled
(( ! MIGRATE )) || LABEL=migration

require_root
load_env
# The timer waits for a running upgrade or manual task instead of skipping the night.
take_lock $(( SCHEDULED ? 7200 : 0 ))

if (( SCHEDULED )) && [[ -f "$FROZEN_MARKER" ]]; then
  log "This instance was frozen for a move to another server ($FROZEN_MARKER); no backup is made here any more"
  alert_if_frozen_but_running
  exit 0
fi
# A hop that was not verified must not stop the backups: the instance may hold
# new data. The daily bundles get their own label and their own retention then,
# so they never push out bundles of the verified instance. A bundle you make by
# hand keeps the label "manual" and is, like every manual bundle, never deleted
# by these scripts. Either way the MANIFEST records the unresolved upgrade
# (unresolved_upgrade=), restore.sh shows it, and a backup made in this state
# never deletes anything but "unverified" bundles to make room (lib.sh, make_room).
if [[ -f "$MARKER" ]]; then
  if (( MIGRATE )); then
    # In the order of preflight: an unfinished restore over this instance comes
    # first (its marker is the state file in force, and its ways out apply).
    check_no_unfinished_restore
    check_not_frozen
    warn "no migration snapshot is taken while an upgrade is unresolved"
    check_no_failed_upgrade      # prints the marker and the ways out, and stops
  fi
  if (( SCHEDULED )); then
    warn "an upgrade did not complete ($MARKER); this bundle is labelled 'unverified'"
    LABEL=unverified
  else
    warn "an upgrade did not complete ($MARKER); this bundle is of an instance that was not verified
         after the upgrade. Its MANIFEST says so (unresolved_upgrade=). It keeps the label 'manual'."
  fi
  echo "         What the unresolved upgrade means, and the ways out of it, are printed by: sudo ./install.sh" >&2
fi
preflight allow-failed-upgrade
check_container_in_service
[[ -n "$(data_version)" ]] || die "$(explain_no_data ": nothing to back up.")"

# A run that was killed outright (SIGKILL, power loss) leaves an unfinished
# bundle and archive behind, and web and jobs stopped if it had stopped them for
# a snapshot. Starting them is a no-op otherwise.
sweep_backup_leftovers
start_web_and_jobs
rc=0; wait_healthy 15 || rc=$?
(( rc == 0 )) || { explain_unhealthy "$rc" start; die "GitLab is not healthy; not backing up a broken instance"; }
confirm_pinned_version

BUNDLE=""
create_bundle "$LABEL" "$( (( MIGRATE )) && echo yes || echo no )"

if (( MIGRATE && KEEP_RUNNING )); then
  off_exit services
  start_web_and_jobs
  warn "GitLab is serving again: changes made from now on are NOT in this bundle."
elif (( MIGRATE )); then
  # Stopping only puma and sidekiq would not last: the container starts every
  # service again whenever it or the host restarts. A stopped container stays
  # stopped (restart: unless-stopped), and the marker keeps the scripts and
  # timers from starting or changing this instance.
  log "Stopping the GitLab container and freezing this instance"
  printf 'frozen=%s\nbundle=%s\n' "$(date -u +%FT%TZ)" "$BUNDLE" > "$FROZEN_MARKER"
  off_exit services
  docker compose stop gitlab
  if [[ "${BACKUP_ENCRYPT:-}" == yes ]]; then
    key_note="     Take the backup key ($BACKUP_KEY_FILE) there too, over a separate channel."
    restore_opt="--key-file <key file>"
  else
    key_note="     This bundle is NOT encrypted: it holds every secret of this instance in the clear."
    restore_opt="--allow-unencrypted"
  fi
  cat <<EOF

GitLab is STOPPED on this server and stays stopped, also after a reboot.
Nothing can change after this snapshot. Next steps for the move:
  1. Copy the bundle to the new server (resumable):
       sudo rsync -aH --info=progress2 $(q "$BUNDLE") root@NEW_SERVER:/root/
$key_note
  2. On the new server, in a root-owned copy of this directory:
       sudo ./install.sh --restore $(q "/root/$(basename "$BUNDLE")") $restore_opt
  3. Point DNS for ${GITLAB_DOMAIN} at the new server, then run there, in that directory: sudo docker compose restart caddy
To abandon the move and serve from here again:
  sudo rm $(q "$FROZEN_MARKER") && sudo ./install.sh
EOF
fi

case "$LABEL" in scheduled|unverified) prune_bundles "$LABEL" ;; esac
log "Bundle: $BUNDLE"
echo "    Copy it off this server, e.g.: sudo rsync -aH $(q "$BUNDLE") backup-host:/backups/gitlab/"
