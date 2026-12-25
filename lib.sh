# Shared helpers for install.sh, upgrade.sh, backup.sh and restore.sh.
# Source only (expects `set -euo pipefail` and cwd = this directory).
# shellcheck shell=bash

log()  { printf '\n[%s] ==> %s\n' "$(date '+%F %T')" "$*"; }
skip() { printf '    [skip] %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# Exit hooks: several cleanups can be armed at once without overwriting each
# other (a plain `trap ... EXIT` would replace the previous one).
declare -A EXIT_HOOKS=()
_run_exit_hooks() { local rc=$? k; for k in "${!EXIT_HOOKS[@]}"; do eval "${EXIT_HOOKS[$k]}" || true; done; return $rc; }
trap _run_exit_hooks EXIT
# Make a kill take the normal exit path, so the hooks above run and say what
# state things were left in. (SIGKILL and power loss cannot be caught; the
# marker files below cover those.)
trap 'exit 129' HUP; trap 'exit 130' INT; trap 'exit 143' TERM
on_exit()  { EXIT_HOOKS[$1]=$2; }     # on_exit <name> <command>
off_exit() { unset "EXIT_HOOKS[$1]"; }

require_root() { [[ $EUID -eq 0 ]] || die "run as root (sudo $0)"; }

# q <string>: the string as one shell word, for commands that are printed for you
# to paste. A path of ordinary characters is printed as it is; anything else
# (spaces, quotes, &, ;, $, parentheses, ...) is put in single quotes.
q() {
  local s=$1 sq="'"
  if [[ "$s" =~ ^[A-Za-z0-9_./:@%+,=-]+$ ]]; then printf '%s' "$s"
  else printf "'%s'" "${s//$sq/$sq\\$sq$sq}"; fi
}

# Tell a person (journal, alert log, wall, and ALERT_URL if set). Never fatal.
alert() { bash ./notify.sh "$*" || true; }

confirm() {  # confirm "question"  -> 0 on y/Y
  local ans
  read -rp "$1 [y/N] " ans || ans=""
  [[ "$ans" =~ ^[Yy]$ ]]
}

# --- Who can change what root runs ------------------------------------------------
# The timers run these files as root. If another user can write to one of them,
# to this directory or to a directory above it, that user is root at 02:15.

_root_only() {  # owned by root, not writable by group or others
  local o m
  read -r o m < <(stat -L -c '%u %a' "$1" 2>/dev/null) && [[ "$o" == 0 ]] && (( (8#$m & 022) == 0 ))
}

check_install_dir() {
  local f d bad=""
  for f in lib.sh install.sh backup.sh restore.sh upgrade.sh notify.sh docker-compose.yml Caddyfile .env; do
    [[ ! -e "$f" ]] || _root_only "$f" || bad+="         $(pwd)/$f"$'\n'
  done
  d=$(pwd)
  while :; do
    _root_only "$d" || bad+="         $d/"$'\n'
    [[ "$d" != / ]] || break
    d=$(dirname "$d")
  done
  [[ -z "$bad" ]] || die "refusing to run: these are not owned by root, or are writable by group/others,
       and the timers run this directory's scripts as root:
$bad       Fix:  sudo chown -R root:root $(q "$(pwd)") && sudo chmod -R go-w $(q "$(pwd)")
       (a directory above it: sudo chown root:root <dir> && sudo chmod go-w <dir>, or move this directory to /opt)"
}

# --- .env ---------------------------------------------------------------------
# .env is read by docker compose too, and its syntax is not shell. It is parsed
# here, never executed: only plain KEY=value lines, optionally quoted, are taken.

ENV_VARS=(GITLAB_DOMAIN ACME_EMAIL GITLAB_VERSION GITLAB_HOME GITLAB_SSH_PORT TZ PUBLIC_IP BACKUP_DIR BACKUP_KEEP
          AUTO_PATCH BACKUP_ENCRYPT BACKUP_KEY_FILE ALERT_URL)

parse_env() {  # parse_env <file>: sets the ENV_VARS it finds; dies on a line it does not understand
  local file=$1 line key val n=0
  while IFS= read -r line || [[ -n "$line" ]]; do
    n=$((n + 1)); line=${line%$'\r'}
    [[ "$line" =~ ^[[:space:]]*(#.*)?$ ]] && continue
    [[ "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || die "$file line $n is not of the form KEY=value: $line"
    key=${BASH_REMATCH[1]}; val=${BASH_REMATCH[2]}
    [[ "$key" != COMPOSE_* ]] || die "$file line $n: $key would point docker compose at other files and is not allowed here"
    [[ " ${ENV_VARS[*]} " == *" $key "* ]] || continue      # other keys are docker compose's business
    if [[ "$val" =~ ^\"([^\"\$\`\\]*)\"[[:space:]]*(#.*)?$ || "$val" =~ ^\'([^\']*)\'[[:space:]]*(#.*)?$ ]]; then
      val=${BASH_REMATCH[1]}
    else
      val=${val%%[[:space:]]#*}                     # "value # comment"
      val=${val#"${val%%[![:space:]]*}"}; val=${val%"${val##*[![:space:]]}"}
      [[ "$val" != *[\"\'\$\`\\]* ]] ||
        die "$file line $n ($key): put the value in plain form or in one pair of quotes; \$, backticks and backslashes are not supported"
    fi
    printf -v "$key" '%s' "$val"
  done < "$file"
}

load_env() {
  [[ -f .env ]] || die ".env not found in $(pwd)"
  check_install_dir
  # docker compose prefers variables from the caller's environment over .env, so
  # a stray exported GITLAB_HOME/GITLAB_VERSION/COMPOSE_FILE would silently point
  # it at other data or files.
  local v
  for v in "${ENV_VARS[@]}" GITLAB_RESTART_POLICY GITLAB_SSH_PUBLISH $(compgen -v COMPOSE_ || true); do unset "$v"; done
  parse_env .env

  [[ -n "${GITLAB_HOME:-}" && "$GITLAB_HOME" == /* && "$GITLAB_HOME" != / ]] ||
    die "GITLAB_HOME must be an absolute path (not /) in .env"
  GITLAB_HOME=${GITLAB_HOME%/}
  [[ "${GITLAB_VERSION:-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+-ce\.0$ ]] ||
    die "GITLAB_VERSION='${GITLAB_VERSION:-}' in .env must look like 19.5.1-ce.0 (never 'latest')"
  [[ "${GITLAB_DOMAIN:-}" =~ ^[A-Za-z0-9.-]+$ ]] || die "GITLAB_DOMAIN in .env must be a host name"
  [[ "${ACME_EMAIL:-}" =~ ^[^[:space:]@]+@[^[:space:]@]+$ ]] || die "ACME_EMAIL in .env must be an email address"
  GITLAB_SSH_PORT=${GITLAB_SSH_PORT:-2222}
  [[ "$GITLAB_SSH_PORT" =~ ^[0-9]+$ ]] || die "GITLAB_SSH_PORT in .env must be a port number"
  PINNED_VERSION=${GITLAB_VERSION%-ce.0}
  BACKUP_DIR=${BACKUP_DIR:-$GITLAB_HOME/bundles}
  BACKUP_DIR=${BACKUP_DIR%/}
  [[ "$BACKUP_DIR" == /* ]] || die "BACKUP_DIR in .env must be an absolute path"
  BACKUP_KEEP=${BACKUP_KEEP:-5}
  [[ "$BACKUP_KEEP" =~ ^[1-9][0-9]*$ ]] || die "BACKUP_KEEP must be a number >= 1"
  [[ "${AUTO_PATCH:-}" =~ ^(yes|no|)$ ]] || die "AUTO_PATCH in .env must be yes or no"
  [[ "${BACKUP_ENCRYPT:-}" =~ ^(yes|no|)$ ]] || die "BACKUP_ENCRYPT in .env must be yes or no"
  BACKUP_KEY_FILE=${BACKUP_KEY_FILE:-/etc/gitlab-backup.key}
  [[ "$BACKUP_KEY_FILE" == /* ]] || die "BACKUP_KEY_FILE in .env must be an absolute path"
  [[ -z "${ALERT_URL:-}" || "$ALERT_URL" =~ ^https?://[^[:space:]]+$ ]] || die "ALERT_URL in .env must be an http(s) URL"

  # State files, all directly in GITLAB_HOME so they stay with the data:
  MARKER="$GITLAB_HOME/.upgrade-in-progress"          # a hop started and was not verified
  RESTORE_MARKER="$GITLAB_HOME/.restore-in-progress"  # a restore started and was not verified
  FROZEN_MARKER="$GITLAB_HOME/.frozen-for-migration"  # backup.sh --migrate took the final snapshot
  HOLD_FILE="$GITLAB_HOME/.upgrade-hold"              # versions that were rolled back
  LOG_DIR="$GITLAB_HOME/maintenance-logs"             # root-only; output of the checks the scripts run
  # Hand docker compose exactly the values that were parsed here.
  export GITLAB_DOMAIN ACME_EMAIL GITLAB_VERSION GITLAB_HOME GITLAB_SSH_PORT BACKUP_DIR
  [[ -z "${TZ:-}" ]] || export TZ
}

set_env_version() {  # set_env_version 19.5.1 — updates .env atomically and verifies it
  local tmp
  tmp=$(mktemp .env.XXXXXX)
  if grep -qE '^GITLAB_VERSION=' .env; then
    sed -E "s/^GITLAB_VERSION=.*/GITLAB_VERSION=$1-ce.0/" .env > "$tmp"
  else
    { cat .env; printf '\nGITLAB_VERSION=%s-ce.0\n' "$1"; } > "$tmp"
  fi
  chmod --reference=.env "$tmp" 2>/dev/null || chmod 600 "$tmp"
  mv -f "$tmp" .env
  grep -qxF "GITLAB_VERSION=$1-ce.0" .env || die "failed to write GITLAB_VERSION=$1-ce.0 to .env"
  GITLAB_VERSION="$1-ce.0"; PINNED_VERSION=$1
  export GITLAB_VERSION
}

# --- Locking --------------------------------------------------------------------
# One maintenance task at a time (install, upgrade, backup, restore, timers).
# The lock is the open file itself: restore.sh started by install.sh inherits
# descriptor 9 and with it the lock. No environment variable can stand in for it.

LOCK_FILE=/run/gitlab-maint.lock

take_lock() {  # take_lock [seconds to wait for a running task; default: do not wait]
  [[ /proc/self/fd/9 -ef "$LOCK_FILE" ]] || exec 9>"$LOCK_FILE"
  flock -w "${1:-0}" 9 || die "another GitLab maintenance task (install/upgrade/backup/restore) is running"
}

# --- Guards: refuse anything that could start GitLab on the wrong data ----------

# Version of the data on disk, written by GitLab itself. This, not .env, is the
# truth about which version the database schema belongs to.
# Prints nothing when there is no such file (no GitLab data). A file that is
# there but holds no version (empty, damaged) is an error with a message: the
# scripts must not guess which version the data belongs to.
data_version() {
  local f="$GITLAB_HOME/data/gitlab-rails/VERSION" v
  [[ -f "$f" ]] || return 0
  v=$({ grep -Eo '^[0-9]+\.[0-9]+\.[0-9]+' "$f" || true; } | head -n1)
  [[ -n "$v" ]] || {
    printf 'ERROR: %s\n' "$f exists but holds no GitLab version (the file is empty or damaged).
       These scripts cannot tell which GitLab version the data in $GITLAB_HOME/data belongs to, so they
       do not start, back up or upgrade it. GitLab writes this file again at every start of its container:
         - if the GitLab container exists (sudo docker compose ps -a):  sudo docker compose restart gitlab
           then wait until it is healthy and run this command again;
         - otherwise restore a bundle:  sudo ./restore.sh <bundle> --force" >&2
    return 1
  }
  echo "$v"
}
# The same for places that only describe or compare: empty when it cannot be read.
data_version_quiet() { data_version 2>/dev/null || true; }

# The command that restores <bundle> over the data of this server, with the
# flags that bundle needs.
restore_cmd() {
  echo "sudo ./restore.sh $(q "$1") --force$( [[ -f "$1/SHA256SUMS.gpg" || ! -d "$1" ]] || echo " --allow-unencrypted" )"
}

# 0 if a restore moved data aside after the hop recorded in $MARKER started:
# the data in place now was put there by restore.sh, not left by the hop.
_restored_since_hop() {
  local started d
  started=$(manifest_field "$MARKER" started); started=${started//[-:]/}   # 2026-12-24T03:00:00Z -> 20261224T030000Z
  [[ -n "$started" ]] || return 1
  for d in "$GITLAB_HOME"/data.pre-restore-*; do
    [[ -d "$d" ]] || continue
    [[ "${d##*.pre-restore-}" < "$started" ]] || return 0
  done
  return 1
}

# What an unresolved hop means and the ways out of it, for the state things are
# in right now. Printed by every script the marker stops, and by upgrade.sh
# when a hop ends after the marker was written and before it was verified
# (a failed check included), so every message for one state says the same.
# Which ways out are listed depends on the version of the data on disk and on
# the GitLab container that exists at this moment:
#   data: the old version; a container of another version runs or is being restarted
#                                    nothing can be decided: that container may write its version and
#                                    migrate at any moment. Wait for it, stop it and look again, or roll back
#   data: the old version; no such container, never restored
#                                    the new version did not get to work on the data: go on with the old one
#   data: the old version, after a restore   the marker is left over from before that restore
#   data: the target version, or anything else (unreadable included)
#                                    the new version got to work on it: accept it, or roll back
explain_failed_upgrade() {
  local from to bundle dv envfix="" gone="" cv st active=0 runs hold="" holdnote=""
  from=$(manifest_field "$MARKER" from); to=$(manifest_field "$MARKER" to); bundle=$(manifest_field "$MARKER" bundle)
  dv=$(data_version_quiet)
  cv=$(container_version); st=$(gitlab_state); ! gitlab_active || active=1
  [[ -d "$bundle" ]] || gone="
           (that bundle is NOT there any more; another bundle of GitLab $from can be restored the same way)"
  cat <<EOF
an earlier upgrade did not complete:
$(sed 's/^/       /' "$MARKER")
       No upgrade or install will run until this is resolved (the daily backup continues,
       labelled 'unverified').
EOF
  if [[ -n "$dv" && "$dv" == "$from" ]] && (( active )) && [[ "$cv" != "$from" ]]; then
    runs="a GitLab $cv container"; [[ "$cv" != unknown ]] || runs="a GitLab container whose version could not be read"
    cat <<EOF
       The data in $GITLAB_HOME/data still carries the version of GitLab $from, but $runs
       is ${st:-there} now. It has not written its version into the data, so it has not begun to migrate
       the database; it may do both at any moment (it is still starting, or it fails before that point and
       Docker starts it again and again). Nothing can be decided from the disk while it runs. Either:
         - wait until it is up or has clearly failed ('sudo docker compose ps', 'sudo docker compose logs --tail 50 gitlab'),
           then run this again; it prints the ways out that apply then:
             sudo ./install.sh
         - or stop it now; install.sh then looks at the disk again and prints the ways out for what is there:
             sudo docker compose stop gitlab && sudo ./install.sh
           (stopping can take 5 minutes, and a start-up that is under way may still complete in that time)
         - or roll back to the pre-upgrade bundle (restore.sh stops the container itself; loses everything
           written since the hop started): $(restore_cmd "$bundle")$gone
EOF
  elif [[ -n "$dv" && "$dv" == "$from" ]]; then
    [[ "${PINNED_VERSION:-}" == "$from" ]] ||
      envfix="sudo sed -i 's/^GITLAB_VERSION=.*/GITLAB_VERSION=$from-ce.0/' .env && "
    if (( active )); then runs="the GitLab container that runs is the one of GitLab $from"
    elif [[ -n "$cv" ]]; then runs="the GitLab container is stopped"
    else runs="there is no GitLab container"; fi
    if _restored_since_hop; then
      cat <<EOF
       The data in $GITLAB_HOME/data is GitLab $from again, and a restore has moved other data aside
       since this hop started (ls -d $(q "$GITLAB_HOME")/data.pre-restore-*): the hop was rolled back by a
       restore, and this marker is left over from before it. Either:
         - keep the restored GitLab $from, and put GitLab $to on hold so that the weekly job does not
           install it again; run both lines:
             echo "$to $(date -u +%FT%TZ) rolled back to $from, marker removed by hand" | sudo tee -a $(q "$HOLD_FILE") >/dev/null
             ${envfix}sudo rm $(q "$MARKER") && sudo ./install.sh
         - or restore the pre-upgrade bundle (again): $(restore_cmd "$bundle")$gone
EOF
    else
      # The hop got as far as starting GitLab $to (the marker says so, or, for a
      # run that was killed before it could write that line, a container of that
      # version exists and was started), and it did not come up. Going on with
      # the old version then puts the target on hold, or the weekly job would
      # repeat the same outage.
      if { [[ "$(manifest_field "$MARKER" new_container)" == started ]] || [[ "$cv" == "$to" && "$st" != created ]]; } && ! is_held "$to"; then
        hold="             echo \"$to $(date -u +%FT%TZ) did not come up on the data of $from, marker removed by hand\" | sudo tee -a $(q "$HOLD_FILE") >/dev/null"$'\n'
        holdnote=" The first line puts GitLab $to on hold: it was started here and did not come up, and
           the weekly job would otherwise try it again by itself ('sudo ./upgrade.sh --patch-only' asks before it does)."
      fi
      cat <<EOF
       In $GITLAB_HOME/data the data is still GitLab $from, the version before the hop, and
       $runs: GitLab $to did not get to work on the data (GitLab writes
       its version there before it migrates the database). Either:
         - go on with GitLab $from.$holdnote Run:
${hold}             ${envfix}sudo rm $(q "$MARKER") && sudo ./install.sh
         - or, if you doubt the data, restore the pre-upgrade bundle (loses everything written since
           the hop started): $(restore_cmd "$bundle")$gone
EOF
    fi
  else
    if (( active )); then runs="The GitLab container is $st (GitLab $cv)."
    elif [[ -n "$cv" ]]; then runs="The GitLab container is stopped."
    else runs="There is no GitLab container."; fi
    if [[ "$dv" == "$to" ]]; then
      echo "       The data in $GITLAB_HOME/data carries the version of GitLab $to: GitLab $to has written its version"
      echo "       there, and has migrated the database or was about to. Do NOT set the old version back in .env: an"
    else
      echo "       The data in $GITLAB_HOME/data does not carry the version of GitLab $from (its VERSION file reads: ${dv:-nothing readable}),"
      echo "       so it has to be taken as changed by GitLab $to. Do NOT set the old version back in .env: an"
    fi
    cat <<EOF
       older GitLab on a migrated database corrupts it. $runs
       The new version was not stopped or rolled back by these scripts. Either:
         - GitLab works on the new version, or you fixed it and restarted it ('sudo docker compose restart
           gitlab'): check https://$GITLAB_DOMAIN and 'sudo docker compose exec gitlab gitlab-rake gitlab:check'.
           Then remove the marker; install.sh checks versions and state files once more, starts whatever
           is not running and waits until GitLab answers:
             sudo rm $(q "$MARKER") && sudo ./install.sh
         - or roll back to the pre-upgrade bundle (loses everything written since the
           hop started): $(restore_cmd "$bundle")$gone
EOF
  fi
}

check_no_failed_upgrade() {
  [[ -f "$MARKER" ]] || return 0
  die "$(explain_failed_upgrade)"
}

# Written by backup.sh --migrate after the final snapshot. The old server must
# not serve, back up or upgrade any more, or it would diverge from the bundle.
check_not_frozen() {
  [[ -f "$FROZEN_MARKER" ]] || return 0
  local running=""
  [[ -z "$(gitlab_running_cid)" ]] || running="
       NOTE: the GitLab container is RUNNING although the instance is frozen (a 'backup.sh --migrate' run
       was killed before it stopped it, or it was started by hand). What is written to it now is not in
       the migration bundle. If the move goes ahead, stop it now:
         sudo docker compose stop gitlab"
  die "this instance was frozen for a move to another server:
$(sed 's/^/       /' "$FROZEN_MARKER")$running
       To put it back into service here (abandoning the move):
         sudo rm $(q "$FROZEN_MARKER") && sudo ./install.sh"
}

# The timer runs skip a frozen instance without an error. If its container is
# running all the same, somebody has to hear of it: it serves and takes writes
# that are in no bundle.
alert_if_frozen_but_running() {
  [[ -n "$(gitlab_running_cid)" ]] || return 0
  alert "this instance is frozen for a move to another server ($FROZEN_MARKER), but its GitLab container is RUNNING. What is written to it now is not in the migration bundle. Stop it (sudo docker compose stop gitlab), or end the freeze (sudo rm $(q "$FROZEN_MARKER") && sudo ./install.sh)"
}

# Written by restore.sh before it stops or moves anything and removed only after
# the restored instance passed verification and is in service. While it exists
# nothing may build on the data (no backup, no upgrade, no install). restore.sh
# keeps it up to date, replacing the file in one step each time:
#   bundle=, bundle_version=, started=, previous_version=
#   hold=        the newer version this restore replaces and puts on hold once the bundle is
#                loaded, or none (written when the old container has stopped)
#   retry=       the command that runs this restore again
#   old_data=, old_config=   what became of the data and config that were here:
#                  none             there was none
#                  in place         not moved (the restore stopped before that)
#                  moving to <dir>  the move was starting; look whether <dir> exists
#                  moved to <dir>   moved aside, never deleted by these scripts
#   stage=       preparing   nothing is restored yet, or only partly
#                verifying   gitlab-backup restore finished; a check failed or did not run
#                verified    all checks passed; GitLab was not yet healthy in service
check_no_unfinished_restore() {
  [[ -f "$RESTORE_MARKER" ]] || return 0
  die "a restore did not finish or did not pass verification:
$(sed 's/^/       /' "$RESTORE_MARKER")
       No backup, upgrade or install will run until this is resolved.
$(explain_unfinished_restore)"
}

# What became of the old data or config, from the marker and from what is on
# the disk now: none | inplace | moved <dir> | gone <dir> | unknown
_restore_old() {  # _restore_old <data|config>
  local v p
  v=$(manifest_field "$RESTORE_MARKER" "old_$1")
  case "$v" in
    none) echo none ;;
    "in place") echo inplace ;;
    "moving to "*|"moved to "*)
      p=${v#mov* to }
      if [[ -e "$p" ]]; then echo "moved $p"
      elif [[ "$v" == moving* && -e "$GITLAB_HOME/$1" ]]; then echo inplace
      else echo "gone $p"; fi ;;
    *) # a marker written by an earlier version of these scripts has only
       # aside=<dir>/{data,config}.pre-restore-<time>, written before anything was moved
      v=$(manifest_field "$RESTORE_MARKER" aside)
      case "$v" in
        none) echo none ;;
        *.pre-restore-*) p="$GITLAB_HOME/$1.pre-restore-${v##*.pre-restore-}"
          if [[ -e "$p" ]]; then echo "moved $p"; elif [[ -e "$GITLAB_HOME/$1" ]]; then echo inplace; else echo unknown; fi ;;
        *) echo unknown ;;
      esac ;;
  esac
}

# .upgrade-in-progress and .frozen-for-migration describe the data they were
# written for. Once a restore has loaded a bundle, that data is in
# data.pre-restore-<time>, so restore.sh sets these two files aside as well
# (lines upgrade_marker= / frozen_marker= of the restore marker: "moving to
# <file>", then "moved to <file>"). Prints the file a state file was set aside
# to, if that file exists; going back to the old data puts it back.
_restore_aside() {  # _restore_aside <upgrade_marker|frozen_marker>
  local v; v=$(manifest_field "$RESTORE_MARKER" "$1")
  case "$v" in
    "moving to "*|"moved to "*) v=${v#mov* to }; [[ ! -e "$v" ]] || echo "$v" ;;
  esac
}

# The ways out of an unfinished restore, with the commands for the state things
# are in right now. Printed by restore.sh when it fails and by every script the
# marker stops, so it is also right after a kill -9 or a reboot.
explain_unfinished_restore() {
  local stage prev retry d st cur away n moved=0 inplace=0 odd="" back="" ua fa also="" was="" ends=""
  stage=$(manifest_field "$RESTORE_MARKER" stage); prev=$(manifest_field "$RESTORE_MARKER" previous_version)
  retry=$(manifest_field "$RESTORE_MARKER" retry)
  [[ -n "$retry" ]] || retry=$(restore_cmd "$(manifest_field "$RESTORE_MARKER" bundle)")
  for d in data config; do
    st=$(_restore_old "$d"); cur="$GITLAB_HOME/$d"
    case "$st" in
      inplace) inplace=$((inplace + 1)) ;;
      moved\ *)
        moved=$((moved + 1))
        if [[ -e "$cur" ]]; then
          away="$cur.failed-restore"; n=2
          while [[ -e "$away" ]]; do away="$cur.failed-restore-$n"; n=$((n + 1)); done
          back+="             sudo mv $(q "$cur") $(q "$away")"$'\n'
        fi
        back+="             sudo mv $(q "${st#moved }") $(q "$cur")"$'\n' ;;
      gone\ *) odd+="         The marker says the old $d was moved to ${st#gone }, but that does not exist (any more)."$'\n' ;;
      unknown) odd+="         The marker does not say what became of the old $d; look at: ls -d $(q "$GITLAB_HOME/$d")*"$'\n' ;;
    esac
  done
  # The state files of the instance that was here before the restore: set aside
  # with its data (they come back with it), or still in place.
  ua=$(_restore_aside upgrade_marker); fa=$(_restore_aside frozen_marker)
  [[ -z "$ua" ]] || back+="             sudo mv $(q "$ua") $(q "$MARKER")"$'\n'
  [[ -z "$fa" ]] || back+="             sudo mv $(q "$fa") $(q "$FROZEN_MARKER")"$'\n'
  # Accepting the restored instance: a state file that is still in place then
  # (the restore was started by an earlier version of these scripts) describes
  # the data that was replaced, and is removed with the restore marker.
  local hold="" hold_note="" to bv
  if [[ -f "$MARKER" ]]; then
    also+=" $(q "$MARKER")"
    to=$(manifest_field "$MARKER" to); bv=$(manifest_field "$RESTORE_MARKER" bundle_version)
    if [[ "$to" =~ ^[0-9.]+$ && "$bv" =~ ^[0-9.]+$ && "$to" != "$bv" && "$(printf '%s\n%s\n' "$to" "$bv" | sort -V | tail -n1)" == "$to" ]] && ! is_held "$to"; then
      hold="             echo \"$to $(date -u +%FT%TZ) rolled back to $bv, accepted by hand\" | sudo tee -a $(q "$HOLD_FILE") >/dev/null"$'\n'
      hold_note="           (the first line puts GitLab $to on hold, so that the weekly job does not install it again)"$'\n'
    fi
  fi
  [[ ! -f "$FROZEN_MARKER" ]] || also+=" $(q "$FROZEN_MARKER")"
  if [[ -n "$ua" || -f "$MARKER" ]]; then
    was+="           (That instance had an unresolved upgrade, and still has: install.sh will stop at"$'\n'
    was+="           $MARKER and print the ways out of that.)"$'\n'
  fi
  if [[ -n "$fa" || -f "$FROZEN_MARKER" ]]; then
    was+="           (That instance was frozen for a move to another server, and still is: install.sh will"$'\n'
    was+="           stop at $FROZEN_MARKER and print how to end the freeze.)"$'\n'
    ends="           NOTE: this server was frozen for a move to another server before the restore. Putting the"$'\n'
    ends+="           restored instance into service here ends that freeze: make sure no other server serves"$'\n'
    ends+="           https://${GITLAB_DOMAIN:-this domain} with a copy of this data, or the two will diverge."$'\n'
  fi

  if (( moved == 0 && inplace > 0 )) && [[ -z "$odd" && "$stage" != verif* ]]; then
    cat <<EOF
       The restore stopped before it moved the old data: what was here before is still in
       $GITLAB_HOME/{data,config}, unchanged; only the containers may have been stopped. Either:
         - put this instance back as it was before the restore:
             sudo rm $(q "$RESTORE_MARKER") && sudo ./install.sh
${was}         - or fix the cause and run the restore again:
             $retry
EOF
    return 0
  fi

  case "$stage" in
    verified) cat <<EOF
       The restored instance PASSED verification; it was not yet healthy in service, or the run was
       interrupted in its last steps. Either:
         - put it into service (recreates the GitLab container, waits for it, starts Caddy):
${hold}             sudo rm $(q "$RESTORE_MARKER")$also && sudo ./install.sh
${hold_note}${ends}         - or run the restore again:
             $retry
EOF
      ;;
    verifying) cat <<EOF
       gitlab-backup restore finished, but verification failed or did not finish. Either:
         - fix the cause and run the restore again:
             $retry
         - or, once you have looked at every finding (logs: $LOG_DIR) and decided the
           instance is good anyway, accept it by hand:
${hold}             sudo rm $(q "$RESTORE_MARKER")$also && sudo ./install.sh
EOF
      printf '%s' "$hold_note" "$ends" ;;
    preparing) cat <<EOF
       Nothing, or only a part, of the bundle is restored: $GITLAB_HOME/data holds at most an empty or
       half-restored GitLab. Do NOT remove the marker to put that into service. Either:
         - fix the cause and run the restore again:
             $retry
EOF
      ;;
    *) cat <<EOF
       Either:
         - fix the cause and run the restore again:
             $retry
         - or, only if the restore itself finished and you have checked the instance yourself
           (logs: $LOG_DIR), accept it as it is:
${hold}             sudo rm $(q "$RESTORE_MARKER")$also && sudo ./install.sh
EOF
      printf '%s' "$hold_note" "$ends" ;;
  esac
  [[ -z "$odd" ]] || printf '%s' "$odd"
  if (( moved > 0 )); then
    [[ ! "$prev" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || "$prev" == "${PINNED_VERSION:-}" ]] ||
      back+="             sudo sed -i 's/^GITLAB_VERSION=.*/GITLAB_VERSION=$prev-ce.0/' .env"$'\n'
    cat <<EOF
         - or go back to what was here before the restore (GitLab ${prev:-?}); run these in this order:
             cd $(q "$(pwd)")
             sudo docker compose stop gitlab caddy
${back}             sudo rm $(q "$RESTORE_MARKER") && sudo ./install.sh
EOF
    printf '%s' "$was"
  elif (( inplace == 0 )) && [[ -z "$odd" ]]; then
    echo "       There was no GitLab data on this server before the restore, so there is nothing to go back to."
  fi
}

# Versions that failed here and were rolled back. restore.sh adds them; an
# unattended upgrade never tries them again (a newer patch is not affected).
hold_version() {  # hold_version <version> <reason>
  is_held "$1" || printf '%s %s %s\n' "$1" "$(date -u +%FT%TZ)" "$2" >> "$HOLD_FILE"
}
is_held()  { [[ -f "$HOLD_FILE" ]] && grep -q "^${1//./\\.} " "$HOLD_FILE"; }
unhold_version() { [[ ! -f "$HOLD_FILE" ]] || sed -i "/^${1//./\\.} /d" "$HOLD_FILE"; }

# Container id of the gitlab service (empty if none). Never fails: under
# pipefail a failing `docker compose ps` would otherwise abort silently.
gitlab_cid() { { docker compose ps -a -q gitlab 2>/dev/null || true; } | head -n1; }
# Id of the gitlab container if it is running (empty otherwise).
gitlab_running_cid() { { docker compose ps -q --status running gitlab 2>/dev/null || true; } | head -n1; }
gl() { docker compose exec -T gitlab "$@"; }

# State of the GitLab container as Docker reports it (running, restarting,
# exited, created, paused, dead); empty if there is none or it cannot be read.
gitlab_state() {
  local cid; cid=$(gitlab_cid); [[ -n "$cid" ]] || return 0
  docker inspect -f '{{.State.Status}}' "$cid" 2>/dev/null || true
}
# 0 if the container's processes run now, or Docker will start them again by
# itself (a container that keeps exiting under restart: unless-stopped is
# "restarting" most of the time and "running" for moments). A state that
# cannot be read counts as active: nothing shows that the container is stopped.
gitlab_active() {
  [[ -n "$(gitlab_cid)" ]] || return 1
  case "$(gitlab_state)" in exited|created|dead) return 1 ;; *) return 0 ;; esac
}

# GitLab version of the image the existing GitLab container was created from:
#   X.Y.Z    - from the image reference Docker recorded for the container (what
#              docker-compose.yml and .env said when it was created). A registry
#              prefix or a digest behind the tag do not matter;
#            - or, if that reference carries no version tag (an image id, a
#              reference by digest only): the pinned version, if the container's
#              image id is the id of gitlab/gitlab-ce:$GITLAB_VERSION on this machine;
#            - or what the running container itself says (the VERSION file of its image)
#   unknown  there is a container, and none of these gave a version
#   (empty)  there is no container
# Callers refuse only on a version that was read and differs; "unknown" never
# stops a healthy installation by itself (see confirm_pinned_version).
container_version() {
  local cid ref id pin v
  cid=$(gitlab_cid); [[ -n "$cid" ]] || return 0
  ref=$(docker inspect -f '{{.Config.Image}}' "$cid" 2>/dev/null) || ref=""
  ref=${ref%%@*}
  if [[ "$ref" =~ :([0-9]+\.[0-9]+\.[0-9]+)-ce\.0$ ]]; then echo "${BASH_REMATCH[1]}"; return 0; fi
  id=$(docker inspect -f '{{.Image}}' "$cid" 2>/dev/null) || id=""
  pin=$(docker image inspect -f '{{.Id}}' "gitlab/gitlab-ce:$GITLAB_VERSION" 2>/dev/null) || pin=""
  if [[ -n "$id" && "$id" == "$pin" ]]; then echo "$PINNED_VERSION"; return 0; fi
  v=$(running_version 2>/dev/null || true)
  echo "${v:-unknown}"
}

# restore.sh creates the container with restart policy "no" and git over SSH on
# 127.0.0.1 until the restore is verified. 0 if the existing container is such
# a one: it must be recreated before it counts as being in service.
# It is one only if it shows BOTH signs (restore.sh always sets both) and is
# not what `docker compose up` would create from the files as they are now. The
# second test keeps a compose file that was edited by hand to the same two
# settings from being taken for a leftover: Compose labels every container
# with a hash of its service's configuration and prints the hash of the current
# configuration. If either hash cannot be read, the two signs alone decide.
container_is_unverified() {
  local cid out have want
  cid=$(gitlab_cid); [[ -n "$cid" ]] || return 1
  out=$(docker inspect -f '{{.HostConfig.RestartPolicy.Name}} {{range $p, $b := .HostConfig.PortBindings}}{{range $b}}{{.HostIp}}{{end}}{{end}}' "$cid" 2>/dev/null) || return 1
  [[ "$out" == "no "* && "$out" == *" 127.0.0.1"* ]] || return 1
  have=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.config-hash"}}' "$cid" 2>/dev/null) || have=""
  want=$({ docker compose config --hash gitlab 2>/dev/null || true; } | awk '$1 == "gitlab" {print $2; exit}')
  [[ -z "$have" || -z "$want" || "$have" != "$want" ]]
}

# For backup.sh and upgrade.sh: such a container without the restore marker means
# the marker was removed by hand and install.sh was not run afterwards. It would
# not come back after a reboot, and it is not what should be backed up or
# upgraded. install.sh does not call this: it is what recreates the container.
check_container_in_service() {
  container_is_unverified || return 0
  die "the GitLab container was created by a restore that did not finish (restart policy 'no', git over
       SSH on 127.0.0.1 only), and $RESTORE_MARKER is gone. It is not in service: it does
       not come back after a reboot. Nothing is backed up or upgraded in this state.
       If you accepted the restored instance, put it into service:  sudo ./install.sh"
}

# If the existing container uses another data dir than .env says, GITLAB_HOME was
# changed; starting would bring up an empty GitLab and orphan the real data.
check_mounts() {
  local cid src
  cid=$(gitlab_cid)
  [[ -n "$cid" ]] || return 0
  src=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/var/opt/gitlab"}}{{.Source}}{{end}}{{end}}' "$cid")
  [[ -z "$src" || "$src" == "$GITLAB_HOME/data" ]] ||
    die "the existing GitLab container stores its data in $src, but .env has GITLAB_HOME=$GITLAB_HOME.
       Starting now would bring up an EMPTY GitLab. Fix GITLAB_HOME in .env (or move the data) first."
}

# The image must match the data: a newer image runs an unplanned upgrade without
# a backup; an older image against a newer schema corrupts the database.
check_version_matches_data() {
  local dv cv; dv=$(data_version)
  [[ -z "$dv" || "$dv" == "$PINNED_VERSION" ]] && return 0
  # Only backup.sh gets here with the marker in place (the others stop at it first).
  [[ ! -f "$MARKER" ]] || die "an upgrade is unresolved ($MARKER), and .env pins GitLab $PINNED_VERSION while the data in
       $GITLAB_HOME/data carries the version $dv. Nothing is backed up in this state.
       What the unresolved upgrade means, and the ways out of it, are printed by: sudo ./install.sh"
  cv=$(container_version)
  if gitlab_active && [[ -n "$cv" && "$cv" != unknown && "$cv" != "$dv" ]]; then
    die "data in $GITLAB_HOME is GitLab $dv, .env pins $PINNED_VERSION, and the GitLab container that is $(gitlab_state) now
       is of GitLab $cv. A container of another version than the data has not written its version there yet:
       it is still starting, or it fails before that point and Docker starts it again and again. It may write
       its version and migrate the database at any moment, so nothing can be decided from the disk while it runs.
       Stop it; install.sh then looks at the disk again and says what applies:
         sudo docker compose stop gitlab && sudo ./install.sh
       (stopping can take 5 minutes, and a start-up that is under way may still complete in that time)"
  fi
  if [[ "$(printf '%s\n%s\n' "$dv" "$PINNED_VERSION" | sort -V | tail -n1)" == "$PINNED_VERSION" ]]; then
    die "data in $GITLAB_HOME is GitLab $dv but .env pins the newer $PINNED_VERSION.
       Upgrades must go through ./upgrade.sh (backups + required stops).
       Put the version of the data back into .env; install.sh then checks the instance and starts what is not running:
         sudo sed -i 's/^GITLAB_VERSION=.*/GITLAB_VERSION=$dv-ce.0/' .env && sudo ./install.sh
       After that, upgrade with ./upgrade.sh if that is what you wanted."
  else
    die "data in $GITLAB_HOME is GitLab $dv but .env pins the OLDER $PINNED_VERSION.
       Downgrades are not supported and corrupt the database.
       Put the version of the data back into .env; install.sh then checks the instance and starts what is not running:
         sudo sed -i 's/^GITLAB_VERSION=.*/GITLAB_VERSION=$dv-ce.0/' .env && sudo ./install.sh
       (To really go back to an older version, restore a bundle of that version with ./restore.sh.)"
  fi
}

# A GitLab container that runs, or that Docker keeps restarting, must be of the
# pinned version. The data's VERSION file cannot show a container of another
# version that has not got as far as writing it: one that is still starting, or
# one that fails before that point and is started again and again. Such a
# container may write its version and migrate the database at any moment, so
# nothing is started, backed up, upgraded or reported as up beside it, and
# nothing is decided from the disk before it has stopped.
# A stopped container of another version is no danger: install.sh replaces it
# (docker compose up) and checks the result; backup.sh and upgrade.sh stop at
# "not running".
check_container_version() {
  local cv dv; cv=$(container_version)
  [[ -n "$cv" && "$cv" != unknown && "$cv" != "$PINNED_VERSION" ]] || return 0
  gitlab_active || return 0
  dv=$(data_version_quiet)
  die "the GitLab container that is $(gitlab_state) now is of GitLab $cv, but .env pins $PINNED_VERSION$( [[ -z "$dv" ]] || echo ", and the data in
       $GITLAB_HOME/data carries the version $dv" ).
       A container of another version than the data has not written its version there yet: it is still starting,
       or it fails before that point and Docker starts it again and again. It may write its version and migrate
       the database at any moment. Nothing is started, backed up or upgraded while it runs, and this instance is
       not reported as up. Stop it; install.sh then looks at the disk again and says what applies:
         sudo docker compose stop gitlab && sudo ./install.sh
       (stopping can take 5 minutes, and a start-up that is under way may still complete in that time)"
}

# After GitLab answered: what answers must be the pinned version on data that
# carries that version (a container that got that far has written it). Called
# before a script reports GitLab as up, backs it up or upgrades it, so an
# earlier look is never trusted. If the container's version cannot be read,
# the data's version decides, with a warning.
confirm_pinned_version() {
  local cv dv; cv=$(container_version); dv=$(data_version_quiet)
  if [[ "$cv" == unknown && "$dv" == "$PINNED_VERSION" ]]; then
    warn "could not read which GitLab version the container is of (docker inspect); going on because the data in
         $GITLAB_HOME/data carries the pinned version $PINNED_VERSION"
    return 0
  fi
  [[ "$cv" == "$PINNED_VERSION" && "$dv" == "$PINNED_VERSION" ]] ||
    die "GitLab answers, but not as the pinned version: .env pins $PINNED_VERSION, the version of the GitLab container
       is ${cv:-not there (no container)}, and the data in $GITLAB_HOME/data carries ${dv:-no version}. Nothing was reported as up,
       backed up or upgraded. Run this for what applies to that state: sudo ./install.sh"
}

preflight() {  # all guards, for any script about to start or touch GitLab
  check_no_unfinished_restore
  check_not_frozen
  [[ "${1:-}" == allow-failed-upgrade ]] || check_no_failed_upgrade
  check_mounts
  check_version_matches_data
  check_container_version
}

# --- Health -------------------------------------------------------------------

# Docker's health status alone does not show that GitLab is up. The image's
# health check passes while its settings file does not exist, and GitLab writes
# that file at the end of the first reconfigure of a container (omnibus 19.5:
# config/software/gitlab-healthcheck.rb, recipes/default.rb). A container that
# was just created is therefore "healthy" for Docker one minute after its
# start, while it still reconfigures or migrates the database. Here GitLab
# answers only if that file exists and the image's own check, run now, succeeds.
gitlab_answers() {
  gl sh -c '[ -f /opt/gitlab/etc/gitlab-healthcheck-rc ] && /opt/gitlab/bin/gitlab-healthcheck --fail --silent --output /dev/null --max-time 10' >/dev/null 2>&1
}

# wait_healthy [minutes] -> 0 Docker says healthy and GitLab answers, 1 timed out,
#                           2 no container, exited, or restarted twice while waiting
wait_healthy() {
  local minutes=${1:-30} cid info state health restarts r0 i
  cid=$(gitlab_cid); [[ -n "$cid" ]] || return 2
  r0=$(docker inspect -f '{{.RestartCount}}' "$cid" 2>/dev/null) || return 2
  for (( i = 0; i < minutes * 6; i++ )); do
    info=$(docker inspect -f '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}} {{.RestartCount}}' "$cid" 2>/dev/null) || return 2
    read -r state health restarts <<<"$info"
    # first the state: a stopped container can still show the health it had when it stopped
    [[ "$state" == exited || "$state" == dead ]] && return 2
    [[ "$state" == running && "$health" == healthy ]] && gitlab_answers && return 0
    (( restarts - r0 >= 2 )) && return 2
    sleep 10
  done
  return 1
}

# explain_unhealthy <rc from wait_healthy> [start]: "start" is given by the
# scripts that do not start GitLab themselves (backup.sh, upgrade.sh); the
# message then names the command that does.
explain_unhealthy() {
  local start=""
  [[ "${2:-}" != start ]] || start="
If it was stopped on purpose or after a failure that is now fixed, start it (with all checks): sudo ./install.sh"
  if [[ -z "$(gitlab_cid)" ]]; then
    echo "There is no GitLab container.$start" >&2; return 0
  elif [[ "$1" == 2 && -z "$(gitlab_running_cid)" ]]; then
    echo "The GitLab container is not running (it was stopped, or it exited).$start" >&2
    echo "Last log lines:" >&2
  elif [[ "$1" == 2 ]]; then echo "The GitLab container exits and is started again by Docker, over and over (restart loop). Last log lines:" >&2
  else
    echo "GitLab did not answer in time (container state: $(gitlab_state)). Last log lines:" >&2
    # Docker's "healthy" does not count before GitLab's first configuration run in a container is through
    gl test -f /opt/gitlab/etc/gitlab-healthcheck-rc >/dev/null 2>&1 ||
      echo "(its start-up had not completed: GitLab had not yet written /opt/gitlab/etc/gitlab-healthcheck-rc in the container)" >&2
  fi
  docker compose logs --no-log-prefix --tail 40 gitlab >&2 || true
}

# For every script that needs GitLab data and finds none.
explain_no_data() {
  cat <<EOF
there is no GitLab data in $GITLAB_HOME/data$1
       - New installation:          sudo ./install.sh --fresh
       - This server has data:      GITLAB_HOME in .env is wrong, or its disk is not mounted. Fix that first.
       - Data comes from a backup:  sudo ./install.sh --restore <bundle>
EOF
}

running_version() {
  gl cat /opt/gitlab/embedded/service/gitlab-rails/VERSION 2>/dev/null | grep -Eo '^[0-9]+\.[0-9]+\.[0-9]+' | head -n1
}

# --- Background migrations ----------------------------------------------------

# Prints "<unfinished> <failed>" for batched background migrations.
# status: 0 paused, 1 active, 3 finished, 4 failed, 5 finalizing, 6 finalized
migration_counts() {
  gl gitlab-psql -At -F ' ' -c \
    "SELECT count(*) FILTER (WHERE status IN (0,1,5)), count(*) FILTER (WHERE status = 4) FROM batched_background_migrations;" |
    tail -n1
}

# A version hop is only safe once the previous version's migrations finished.
# Any doubt (query error, failed migration) stops the upgrade.
wait_migrations() {
  local out pending failed errors=0 i
  for (( i = 0; i < 360; i++ )); do
    if out=$(migration_counts 2>/dev/null) && read -r pending failed <<<"$out" &&
       [[ "$pending" =~ ^[0-9]+$ && "$failed" =~ ^[0-9]+$ ]]; then
      errors=0
      (( failed == 0 )) || die "$failed batched background migration(s) FAILED; upgrading now can break the database.
       Fix them first (Admin > Monitoring > Background migrations > Failed, or
       sudo docker compose exec gitlab gitlab-rake gitlab:background_migrations:list
       from GitLab 18.9 on; before that the task is called gitlab:background_migrations:status).
       See https://docs.gitlab.com/update/background_migrations/"
      (( pending == 0 )) && return 0
      echo "    background migrations still running: $pending (checking again in 60s)"
    else
      (( ++errors < 10 )) || die "cannot read background migration status (gitlab-psql failed 10 times); not upgrading blind"
      echo "    could not read migration status yet, retrying in 60s"
    fi
    sleep 60
  done
  die "background migrations still unfinished after 6h; re-run later"
}

# --- Data fingerprint ---------------------------------------------------------
# Row counts recorded at backup time and compared after restore / upgrade, so a
# silently partial restore is caught instead of discovered weeks later.

FINGERPRINT_FIELDS="projects users namespaces issues merge_requests notes keys members lfs_objects uploads snippets"

data_fingerprint() {  # data_fingerprint [fields] -> one count per field, in order
  local fields=${1:-$FINGERPRINT_FIELDS} f sql="" out n=0
  for f in $fields; do
    [[ "$f" =~ ^[a-z_]+$ ]] || return 1
    sql+="${sql:+, }(SELECT count(*) FROM $f)"; n=$((n + 1))
  done
  out=$(gl gitlab-psql -At -F ' ' -c "SELECT $sql;" | tail -n1) || return 1
  [[ "$out" =~ ^[0-9]+(\ [0-9]+)*$ && $(wc -w <<<"$out") -eq $n ]] || return 1
  echo "$out"
}

fingerprint_min() {  # fingerprint_min <a> <b> -> the lower count of each field
  local -a a b; local i out=""
  read -ra a <<<"$1"; read -ra b <<<"$2"
  for i in "${!a[@]}"; do out+="${out:+ }$(( a[i] < b[i] ? a[i] : b[i] ))"; done
  echo "$out"
}

# compare_fingerprint <fields> <before> <after> <exact|nodecrease>; prints differences, 1 if any
compare_fingerprint() {
  local -a names a b
  read -ra names <<<"$1"; read -ra a <<<"$2"; read -ra b <<<"$3"
  local i rc=0 x y
  for i in "${!names[@]}"; do
    x=${a[i]:-}; y=${b[i]:-}
    [[ "$x" =~ ^[0-9]+$ && "$y" =~ ^[0-9]+$ ]] || { printf '    %-15s unreadable (before=%s after=%s)\n' "${names[i]}" "$x" "$y"; rc=1; continue; }
    if [[ $4 == exact && $x != "$y" ]] || (( y < x )); then
      printf '    %-15s before=%s after=%s\n' "${names[i]}" "$x" "$y"; rc=1
    fi
  done
  return $rc
}

# --- GitLab's own checks --------------------------------------------------------
# None of these rake tasks exits non-zero when it finds a problem (GitLab 19.5:
# lib/system_check/simple_executor.rb, lib/gitlab/doctor/secrets.rb,
# lib/gitlab/verify/rake_task.rb), so their output is parsed. The functions print
# the number of problems found and fail only if the task itself could not run.
# Logs are kept in $LOG_DIR.

# GitLab colours parts of this output when it thinks it has a terminal; the
# patterns below are matched on the text without the colour codes.
plain() { sed 's/\x1b\[[0-9;]*m//g'; }

# gitlab:check prints "Try fixing it:" under every failed check, "Exception:"
# when a check crashed, and FAIL for the Gitaly and GitLab Shell checks. A plain
# "... no" is not a failure marker: for some checks "no" is the good answer.
gitlab_check_failures() {  # gitlab_check_failures <log name>
  local log="$LOG_DIR/$1"
  gl gitlab-rake gitlab:check SANITIZE=true 2>&1 | plain > "$log" || return 1
  grep -q 'Checking GitLab' "$log" || return 1
  grep -cE 'Try fixing it:|^Exception: |\.\.\. FAIL|self-check failed' "$log" || true
}

# gitlab:doctor:secrets prints "- <Model> failures: <n>" per model.
secrets_failures() {  # secrets_failures <log name>
  local log="$LOG_DIR/$1"
  gl gitlab-rake gitlab:doctor:secrets 2>&1 | plain > "$log" || return 1
  grep -q 'failures: ' "$log" || return 1
  { grep -Eo 'failures: [0-9]+' "$log" || true; } | awk '{s += $2} END {print s + 0}'
}

# gitlab:{artifacts,lfs,uploads}:check print "- <range>: Failures: <n>" per batch
# (nothing at all when there are no such files). A failure is a file that is
# missing or damaged, but also one that never had a checksum recorded, which is
# common on instances that have been upgraded for years.
file_check_failures() {  # file_check_failures <artifacts|lfs|uploads> <log name>
  local log="$LOG_DIR/$2"
  gl gitlab-rake "gitlab:$1:check" 2>&1 | plain > "$log" || return 1
  grep -q '^Checking integrity of' "$log" || return 1
  { grep -Eo 'Failures: [0-9]+' "$log" || true; } | awk '{s += $2} END {print s + 0}'
}

# One line per project, sorted by id, as gitlab:git:checksum_projects prints it
# (GitLab 19.5, lib/tasks/gitlab/git.rake):
#   <id>,<checksum of all refs>   the repository has content
#   <id>,0000...0000              the repository exists but is empty
#   <id>,                         the project has no repository
#   <id>,Ignored error: ...       the checksum could not be computed
# Projects only: wikis, snippets and designs have no such task.
repo_checksums() {  # repo_checksums <file>
  local out
  out=$(gl gitlab-rake gitlab:git:checksum_projects 2>/dev/null) || return 1
  { plain <<<"$out" | grep -E '^[0-9]+,' || true; } | sort -t, -k1,1n > "$1"
}

# compare_repo_checksums <expected file> <actual file> <exact|online>
# Every project whose repository had content at backup time must have content
# now: a missing line, a blank value, an empty repository or an error is a
# failure, whatever the kind of bundle. For a quiesced bundle the checksum must
# also be the same. For an online bundle a repository may have been pushed to
# between its dump and the checksum, so a different checksum is only reported.
compare_repo_checksums() {
  awk -v mode="$3" '
    function value(line) { return substr(line, index(line, ",") + 1) }
    function content(c)  { return c ~ /^[0-9a-f]+$/ && c !~ /^0+$/ }
    { id = substr($0, 1, index($0, ",") - 1) }
    FILENAME == ARGV[1] { now[id] = value($0); listed[id] = 1; next }
    { was = value($0) }
    !content(was)       { next }
    !(id in listed)     { printf "    project %s: is not listed after the restore\n", id; bad++; next }
    now[id] == ""       { printf "    project %s: has NO repository after the restore\n", id; bad++; next }
    now[id] ~ /^0+$/    { printf "    project %s: repository is EMPTY after the restore\n", id; bad++; next }
    !content(now[id])   { printf "    project %s: repository cannot be read after the restore (%s)\n", id, now[id]; bad++; next }
    now[id] != was      { if (mode == "exact") { printf "    project %s: repository differs from the backup\n", id; bad++ } else changed++ }
    END { if (changed) printf "    %d repositories differ from the checksum taken at backup time (normal for an online backup if they were pushed to during it)\n", changed
          exit bad ? 1 : 0 }' "$2" "$1"
}

# Number of projects in a checksum file whose repository has content.
repos_with_content() { awk -F, '$2 ~ /^[0-9a-f]+$/ && $2 !~ /^0+$/ {n++} END {print n + 0}' "$1"; }

# Failure markers of `gitlab-backup restore`. The task exits 0 with any of them
# (GitLab 19.5: lib/backup/targets/database.rb runs psql without ON_ERROR_STOP,
# repositories.rb only logs a failed gitaly-backup), so the output is scanned.
# The word "error" alone is not a marker: a healthy restore prints ignored psql
# errors ("does not exist", "must be owner of") and gitaly warnings with an
# "error" field.
scan_restore_log() {  # scan_restore_log <log> -> prints findings, 1 if any
  local log=$1 rc=0 n
  n=$(sed -n '/------ BEGIN ERRORS/,/------ END ERRORS/p' "$log" | grep -cE '(ERROR|FATAL|PANIC):' || true)
  (( n == 0 )) || { echo "    database: $n SQL error line(s) between BEGIN ERRORS and END ERRORS"; rc=1; }
  ! grep -qF '[FAILED]' "$log" || { echo "    a restore step reported [FAILED]"; rc=1; }
  ! grep -q 'gitaly-backup exit status' "$log" || { echo "    repositories: $(grep -o 'gitaly-backup exit status.*' "$log" | head -n1)"; rc=1; }
  n=$(grep -c '"level":"error"' "$log" || true)
  (( n == 0 )) || { echo "    repositories: $n error line(s) from gitaly-backup"; rc=1; }
  ! grep -qE 'rake aborted!|Not enough database permissions' "$log" || { echo "    the restore task aborted or lacked database permissions"; rc=1; }
  grep -qF 'Restore task is done.' "$log" || { echo "    the closing line 'Restore task is done.' is missing"; rc=1; }
  return $rc
}

# --- Disk space ---------------------------------------------------------------

avail_kb() { df -Pk "$1" | awk 'NR==2 {print $4}'; }
fs_of()    { df -P "$1" | awk 'NR==2 {print $1}'; }
size_kb()  { du -sxk "$@" 2>/dev/null | awk '{s+=$1} END {print s+0}'; }
human()    { awk -v k="$1" 'BEGIN { printf "%.1f GiB", k/1048576 }'; }
# The nearest directory that exists, for asking df about a path not created yet.
existing_dir() { local d=$1; while [[ ! -d "$d" ]]; do d=$(dirname "$d"); done; echo "$d"; }

need_space() {  # need_space <path> <kb> <what> [what to do]
  local have; have=$(avail_kb "$1")
  (( have >= $2 )) || die "not enough free disk on $(df -P "$1" | awk 'NR==2 {print $6}') for $3:
       need ~$(human "$2"), have $(human "$have"). ${4:-Free space (or set BACKUP_DIR to a bigger disk) and retry.
       Things these scripts never delete by themselves: manual and migration bundles in $BACKUP_DIR,
       and old data kept by restores ($GITLAB_HOME/*.pre-restore-*).}"
}

# make_room <path> <kb> <label of the bundle about to be made>: when <path> is
# short of space and the bundles are on the same filesystem, delete the oldest
# automatic bundles until it fits. The newest bundle of each kind is always
# kept, and so are manual and migration bundles. Without this a full disk stops
# all backups for good: old bundles are otherwise only pruned after a new one
# succeeded. A backup made while an upgrade is unresolved (the daily one is
# labelled "unverified" then; a manual one keeps its label) only ever deletes
# unverified bundles, never one of the verified instance.
make_room() {
  local old label labels="scheduled unverified pre-upgrade"
  [[ "$3" != unverified && ! -f "$MARKER" ]] || labels=unverified
  [[ "$(fs_of "$1")" == "$(fs_of "$BACKUP_DIR")" ]] || return 0
  while (( $(avail_kb "$1") < $2 )); do
    old=$(for label in $labels; do list_bundles "$label" | tail -n +2; done | _unprotected | sort | sed -n 1p)
    [[ -n "$old" ]] || return 0
    warn "disk space is short: deleting the oldest automatic bundle $old"
    rm -rf -- "$old"
  done
}

# pull_image <image> [KiB it needs]: nothing to do if the image is on this
# machine already. Otherwise Docker's own disk must have room for it before the
# download starts: 4 GiB by default (a GitLab image unpacks to about 3.5 GiB).
# Every image these scripts use is fetched through here; nothing is left to an
# implicit pull by `docker run` or `docker compose up`.
CADDY_IMAGE_KB=524288   # 512 MiB; the Caddy image is well under 100 MB
pull_image() {
  local root
  ! docker image inspect "$1" >/dev/null 2>&1 || return 0
  if root=$(docker info -f '{{.DockerRootDir}}' 2>/dev/null) && [[ -d "$root" ]]; then
    need_space "$root" "${2:-$((4 * 1048576))}" "pulling $1" "Remove images you do not need (sudo docker image ls, sudo docker image rm) or grow that disk, then retry."
  else
    warn "Docker did not say where it keeps its images; pulling $1 without checking free space first"
  fi
  docker pull -q "$1" >/dev/null
}

# --- Backup bundles -----------------------------------------------------------
# A bundle is a self-contained, checksummed directory with everything needed to
# rebuild this instance on the same or another server:
#   <id>_gitlab_backup.tar   gitlab-backup archive: DB, repositories, uploads, LFS,
#                            CI artifacts, packages, registry, pages, terraform state
#   config.tar.gz            /etc/gitlab: gitlab-secrets.json (NOT in the archive —
#                            without it CI variables, 2FA, tokens are unrecoverable),
#                            gitlab.rb, SSH host keys
#   stack/                   .env, docker-compose.yml, Caddyfile
#   repo-checksums.txt       "<project id>,<checksum>" per project repository
#   backup_information.yml   copy of the archive's own metadata
#   MANIFEST, SHA256SUMS
# With BACKUP_ENCRYPT=yes the first three are <id>_gitlab_backup.tar.gpg,
# config.tar.gz.gpg and stack.tar.gz.gpg, and SHA256SUMS.gpg is added.
# A directory ending in .partial is unfinished and never valid.

start_web_and_jobs() { gl gitlab-ctl start puma >/dev/null 2>&1 || true; gl gitlab-ctl start sidekiq >/dev/null 2>&1 || true; }

# Exit hook "services" of create_bundle: web and jobs were stopped for a
# snapshot and the run ends before the caller has done what it stopped them
# for. Says whether the bundle exists: it does once its directory has its
# final name.
_quiesce_undo() {
  if [[ -n "${_BUNDLE_DEST:-}" && -d "$_BUNDLE_DEST" ]]; then
    warn "stopped early; starting web + jobs again. The bundle had been written and is kept: $_BUNDLE_DEST"
  else
    warn "no bundle was made; starting web + jobs again"
  fi
  start_web_and_jobs
}

# Row counts of the tables in $GL_COUNT_TABLES, taken from a plain-format pg_dump
# on stdin (GitLab 19.5 runs `pg_dump --clean --if-exists`, so the rows of every
# table are a block "COPY <schema>.<table> (<columns>) FROM stdin;", one row per
# line, closed by a line "\."). A partitioned table has no block of its own:
# its rows are in its partitions, which the dump attaches with "ALTER TABLE
# ONLY <parent> ATTACH PARTITION <partition> ...". Prints "<table> <rows>" for
# every table it found, and nothing for one it did not find.
export GL_ROWCOUNT_AWK='
BEGIN { n = split(want, w, " ") }
incopy { if ($0 == "\\.") incopy = 0; else rows[t]++; next }
/^COPY [^ ]+ .*FROM stdin;$/ { t = $2; gsub(/"/, "", t); rows[t] += 0; incopy = 1; next }
/^ALTER TABLE ONLY [^ ]+ ATTACH PARTITION [^ ]+/ { p = $4; c = $7; gsub(/"/, "", p); gsub(/"/, "", c); parent[c] = p }
END {
  if (incopy) exit 1
  for (t in rows) { r = t; for (d = 0; (r in parent) && d < 50; d++) r = parent[r]; total[r] += rows[t]; found[r] = 1 }
  for (i = 1; i <= n; i++) if (("public." w[i]) in found) print w[i], total["public." w[i]]
}'

# Run by tar for the members of the archive that can be checked (tar
# --to-command), with the member on stdin. Notes for verify_archive go to the
# directory $GL_SCRATCH.
#   db/database.sql.gz  decompressed once: that tests the gzip stream and counts
#                       the rows of the fingerprint tables on the way.
#   *.gz                gzip -t.
#   manifests/*.toml    one per repository gitaly-backup handled (Gitaly 19.5,
#                       internal/backup/backup.go, Create). It names a bundle
#                       path even for a repository that is empty or does not
#                       exist, and writes no bundle for those. Only a manifest
#                       that says "empty = false" must have its bundle.
#   *.bundle            one per repository with content. A git bundle is a text
#                       header, an empty line, then a pack whose last 20 bytes
#                       (32 for SHA-256 repositories) are the hash of the rest
#                       of the pack. Recomputing it catches a truncated or
#                       damaged bundle; `git bundle verify` does not read the
#                       pack at all.
GL_MEMBER_CHECK=$(cat <<'CHECK'
LC_ALL=C
case "$TAR_FILENAME" in
  db/database.sql.gz|./db/database.sql.gz)
    set -o pipefail
    gzip -dc | awk -v want="$GL_COUNT_TABLES" "$GL_ROWCOUNT_AWK" > "$GL_SCRATCH/rowcounts.tmp" || exit 1
    mv "$GL_SCRATCH/rowcounts.tmp" "$GL_SCRATCH/rowcounts"; exit 0 ;;
  *.gz) exec gzip -t ;;
  *repositories/manifests/*.toml)
    state=unknown; paths=""
    while IFS= read -r line || [ -n "$line" ]; do
      l=${line//[[:space:]]/}
      case "$l" in
        empty=true*|non_existent=true*) state=none ;;
        empty=false*) [ "$state" = none ] || state=full ;;
        bundle_path=*) p=${l#bundle_path=}; p=${p#[\"\']}; p=${p%[\"\']}; paths="$paths$p
" ;;
      esac
    done
    [ "$state" != none ] || exit 0
    if [ -z "$paths" ]; then echo "odd $TAR_FILENAME"; else printf '%s' "$paths" | sed "s/^/$state /"; fi >> "$GL_SCRATCH/wanted"
    exit 0 ;;
  *.bundle) ;;
  *) exec cat >/dev/null ;;
esac
n=0; hash=sha1sum; hlen=20
IFS= read -r line || { echo "empty git bundle: $TAR_FILENAME" >&2; exit 1; }
n=$((n + ${#line} + 1))
case "$line" in "# v2 git bundle"|"# v3 git bundle") ;; *) echo "not a git bundle: $TAR_FILENAME" >&2; exit 1 ;; esac
while IFS= read -r line; do
  n=$((n + ${#line} + 1))
  [ -n "$line" ] || break
  [ "$line" != "@object-format=sha256" ] || { hash=sha256sum; hlen=32; }
done
body=$((TAR_SIZE - n - hlen))
[ "$body" -ge 12 ] || { echo "truncated git bundle: $TAR_FILENAME" >&2; exit 1; }
want=$(head -c "$body" | $hash | cut -d" " -f1)
got=$(od -An -v -tx1 | tr -d " \n")
[ "$want" = "$got" ] || { echo "damaged git bundle (pack checksum mismatch): $TAR_FILENAME" >&2; exit 1; }
CHECK
)
export GL_MEMBER_CHECK

# verify_archive <tar> <version> <projects> <dir for backup_information.yml> <scratch dir>
# Dies on any defect. Sets REPO_MANIFESTS and REPO_BUNDLES, and leaves the row
# counts found in the database dump in <scratch dir>/rowcounts.
verify_archive() {
  local archive=$1 ver=$2 projects=$3 scratch=$5 ext missing unsure; local -a members=()
  [[ -s "$archive" ]] || die "backup archive missing: $archive"
  tar -tf "$archive" | sed 's#^\./##' > "$scratch/listing" || die "backup archive is unreadable/corrupt: $archive"
  grep -qx 'db/database\.sql\.gz' "$scratch/listing" || die "backup archive contains no database dump: $archive"
  tar -xOf "$archive" --wildcards '*backup_information.yml' > "$4/backup_information.yml" 2>/dev/null ||
    die "backup_information.yml missing from archive"
  grep -Eq "^:gitlab_version: *['\"]?${ver//./\\.}(-ee)?['\"]?[[:space:]]*\$" "$4/backup_information.yml" ||
    die "archive records a different GitLab version than the data ($ver)"
  # One pass over the whole archive: the database dump, every other compressed
  # member, every repository manifest and every repository bundle is read and
  # checked now, not on restore day. (Files that cannot be checked, such as
  # *.refs, are skipped by tar without starting a process for each.)
  for ext in gz toml bundle; do
    ! grep -q "\.$ext\$" "$scratch/listing" || members+=("*.$ext")
  done
  GL_SCRATCH=$scratch GL_COUNT_TABLES=$FINGERPRINT_FIELDS \
    tar -xf "$archive" --wildcards --to-command='bash -c "$GL_MEMBER_CHECK"' "${members[@]}" ||
    die "a member of the archive is damaged (see the message above): $archive"
  [[ -f "$scratch/rowcounts" ]] || die "the database dump in $archive could not be read to the end"

  # Repositories. gitaly-backup writes one manifest per repository it was asked
  # for (project and wiki for every project, so at least one per project) and
  # one bundle per repository that has content.
  REPO_MANIFESTS=$(grep -cE '^repositories/manifests/.+\.toml$' "$scratch/listing" || true)
  REPO_BUNDLES=$(grep -cE '^repositories/.+\.bundle$' "$scratch/listing" || true)
  (( REPO_MANIFESTS >= projects )) ||
    die "the archive has $REPO_MANIFESTS repository manifests for $projects projects: repositories are missing.
       If projects were being created or deleted during the backup, run it again."
  [[ -f "$scratch/wanted" ]] || return 0
  missing=$(awk 'FILENAME == ARGV[1] { have[$0] = 1; next }
                 $1 == "odd" { print; next }
                 { p = substr($0, index($0, " ") + 1) }
                 !(("repositories/" p) in have)' "$scratch/listing" "$scratch/wanted")
  ! grep -q '^full ' <<<"$missing" ||
    die "repository bundles are missing from the archive: their manifests say the repository has content, e.g.:
$(grep '^full ' <<<"$missing" | head -n3 | sed 's/^full /         repositories\//')"
  unsure=$(grep -cE '^(unknown|odd) ' <<<"$missing" || true)
  (( unsure == 0 )) || warn "$unsure repository manifest(s) in the archive are in a form these scripts do not know
         (no 'empty =' line, or no bundle path), so it could not be checked whether their bundles are complete, e.g.:
$(grep -E '^(unknown|odd) ' <<<"$missing" | head -n3 | sed 's/^[a-z]* /           /')"
}

# Leftovers of runs that were killed: unfinished bundles, and archives that
# gitlab-backup wrote but that never made it into a bundle (GitLab never deletes
# those itself). Only names these scripts create are touched.
sweep_backup_leftovers() {
  local f
  for f in "$BACKUP_DIR"/gitlab-*.partial; do
    [[ -d "$f" ]] || continue
    echo "    removing unfinished bundle of an earlier run: $f"; rm -rf -- "$f"
  done
  for f in "$GITLAB_HOME/data/backups"/{scheduled,unverified,manual,migration,pre-upgrade}_*_gitlab_backup.tar; do
    [[ -f "$f" ]] || continue
    echo "    removing leftover archive of an earlier run: $f"; rm -f -- "$f"
  done
}

_bundle_cleanup() { rm -rf -- "$_BUNDLE_PART" "$_BUNDLE_ARCHIVE"; }

# Tables of $FINGERPRINT_FIELDS that can be counted right now. Normally all of
# them; a later GitLab version may rename one, and that must not stop backups.
countable_fields() {
  local f out=""
  for f in $FINGERPRINT_FIELDS; do
    if data_fingerprint "$f" >/dev/null 2>&1; then out+="${out:+ }$f"
    else warn "table '$f' cannot be counted on this GitLab version; it is left out of this bundle's row counts"; fi
  done
  echo "$out"
}

# create_bundle <label> [quiesce yes|no] -> sets BUNDLE
# With quiesce=yes web and background jobs are stopped before the dump and are
# still stopped on return. The exit hook "services", which starts them again, is
# also still armed then: the caller disarms it (off_exit services) once it has
# done what it stopped them for.
create_bundle() {
  local label=$1 quiesce=${2:-no} ver stamp id dest part scratch archive data_kb need_kb fields fp fp2 chk sec repos sum projects encrypt=no
  local t n i d; local -a names live final=() source=(); local -A files=()
  ver=$(data_version); [[ -n "$ver" ]] || die "no GitLab data found in $GITLAB_HOME/data"
  case "${BACKUP_ENCRYPT:-}" in
    yes) require_backup_key; encrypt=yes ;;
    no)  echo "    BACKUP_ENCRYPT=no: this bundle is written unencrypted (your choice in .env)" ;;
    *)   warn "BACKUP_ENCRYPT is not set in .env: this bundle is written UNENCRYPTED, as before.
         It holds the database and gitlab-secrets.json in the clear. Choose: add BACKUP_ENCRYPT=yes
         (or =no) to .env and run sudo ./install.sh once." ;;
  esac
  while :; do   # the name carries the second it was made in; never reuse one
    stamp=$(date -u +%Y%m%dT%H%M%SZ)
    dest="$BACKUP_DIR/gitlab-${stamp}-${ver}-${label}"
    [[ -e "$dest" ]] || break
    sleep 1
  done
  id="${label}_${stamp}_${ver}"
  part="$dest.partial"; scratch="$part/.work"
  archive="$GITLAB_HOME/data/backups/${id}_gitlab_backup.tar"

  mkdir -p "$BACKUP_DIR" "$LOG_DIR"; chmod 700 "$BACKUP_DIR" "$LOG_DIR"
  sweep_backup_leftovers
  # gitlab-backup writes the archive into data/backups (plus STRATEGY=copy temp
  # copies); budget 1.5x the data size + 2 GiB there. The bundle needs the
  # archive size again: on BACKUP_DIR's filesystem if that is another one, or on
  # the same one while an encrypted copy is written next to the plain archive.
  data_kb=$(size_kb --exclude="$GITLAB_HOME/data/backups" "$GITLAB_HOME/data")
  need_kb=$(( data_kb * 3 / 2 + 2097152 ))
  if [[ "$(fs_of "$BACKUP_DIR")" != "$(fs_of "$GITLAB_HOME/data")" ]]; then
    make_room "$BACKUP_DIR" $(( data_kb + 1048576 )) "$label"
    need_space "$BACKUP_DIR" $(( data_kb + 1048576 )) "storing the backup bundle"
  elif [[ "$encrypt" == yes ]]; then
    need_kb=$(( data_kb * 2 + 2097152 ))
  fi
  make_room "$GITLAB_HOME/data" "$need_kb" "$label"
  need_space "$GITLAB_HOME/data" "$need_kb" "creating the backup archive"

  # What GitLab's own checks say now, with everything running. A restore or an
  # upgrade hop may not make these numbers worse.
  log "Recording the state of the instance (gitlab:check, gitlab:doctor:secrets)"
  chk=$(gitlab_check_failures backup-gitlab-check.log) || { warn "gitlab:check could not be run; recorded as unknown"; chk=unknown; }
  sec=$(secrets_failures backup-doctor-secrets.log) || { warn "gitlab:doctor:secrets could not be run; recorded as unknown"; sec=unknown; }
  [[ "$chk" == 0 ]] || warn "gitlab:check reports $chk problem(s) on this instance (see $LOG_DIR/backup-gitlab-check.log)"
  [[ "$sec" == 0 ]] || warn "gitlab:doctor:secrets reports $sec row(s) that cannot be decrypted (see $LOG_DIR/backup-doctor-secrets.log)"
  files=([artifacts]=not-recorded [lfs]=not-recorded [uploads]=not-recorded)

  if [[ "$quiesce" == yes ]]; then
    log "Stopping web (puma) and background jobs (sidekiq): nothing can change during or after the dump"
    _BUNDLE_DEST=$dest
    on_exit services _quiesce_undo
    gl gitlab-ctl stop puma
    gl gitlab-ctl stop sidekiq
    # The file checks read every artifact, LFS object and upload. They are only
    # recorded for a quiesced bundle, where a restore compares against them, and
    # only now that nothing changes any more: a file deleted or an upload whose
    # checksum job had not run yet would otherwise count against the restore.
    for t in artifacts lfs uploads; do
      log "Recording the state of the instance (gitlab:$t:check; reads every file)"
      files[$t]=$(file_check_failures "$t" "backup-$t-check.log") || { warn "gitlab:$t:check could not be run; recorded as unknown"; files[$t]=unknown; }
      [[ "${files[$t]}" == 0 ]] || warn "gitlab:$t:check reports ${files[$t]} file(s) missing, damaged or without a checksum (see $LOG_DIR/backup-$t-check.log)"
    done
  fi

  # Armed before the dump: a failed or interrupted run leaves neither a half-made
  # bundle nor a multi-GB archive behind. (After a SIGKILL the sweep above does it.)
  _BUNDLE_PART=$part _BUNDLE_ARCHIVE=$archive
  on_exit bundle _bundle_cleanup
  mkdir "$part" "$scratch"; chmod 700 "$part"

  # Row counts of the running database, before and after the dump. What is
  # recorded for a restore to compare against is decided further down.
  fields=$FINGERPRINT_FIELDS
  if ! fp=$(data_fingerprint "$fields"); then
    fields=$(countable_fields)
    [[ -n "$fields" ]] && fp=$(data_fingerprint "$fields") || die "could not read the row counts from the database"
  fi
  # Repositories on an online backup: only a project whose repository had
  # content both before and after the dump is required to have content after a
  # restore (a first push or a deletion during the dump is not an error of the
  # bundle).
  [[ "$quiesce" == yes ]] || repo_checksums "$scratch/repos-before" || rm -f "$scratch/repos-before"
  log "Creating gitlab-backup archive ($id)"
  gl gitlab-backup create STRATEGY=copy BACKUP="$id" || die "gitlab-backup create failed; no bundle was written"
  fp2=$(data_fingerprint "$fields") || die "could not read the row counts from the database"
  fp=$(fingerprint_min "$fp" "$fp2")
  read -ra names <<<"$fields"; read -ra live <<<"$fp"
  projects=0
  for i in "${!names[@]}"; do [[ "${names[i]}" != projects ]] || projects=${live[i]}; done
  if [[ "$quiesce" == yes || -f "$scratch/repos-before" ]] && repo_checksums "$part/repo-checksums.txt"; then
    if [[ "$quiesce" != yes ]]; then
      awk -F, 'function content(c) { return c ~ /^[0-9a-f]+$/ && c !~ /^0+$/ }
               FILENAME == ARGV[1] { if (content($2)) had[$1] = 1; next }
               ($1 in had) || !content($2)' "$scratch/repos-before" "$part/repo-checksums.txt" > "$scratch/repos"
      mv "$scratch/repos" "$part/repo-checksums.txt"
    fi
    repos=$(repos_with_content "$part/repo-checksums.txt")
  else
    warn "gitlab:git:checksum_projects could not be run; this bundle has no repository checksums to compare after a restore"
    rm -f "$part/repo-checksums.txt"; repos=unavailable
  fi

  log "Verifying archive (database dump, compressed members, repository manifests, every repository bundle)"
  verify_archive "$archive" "$ver" "$projects" "$part" "$scratch"
  sum=$(sha256sum "$archive" | cut -d' ' -f1)

  # The row counts a restore must reach. On an online backup the dump is a
  # snapshot from the moment gitlab-backup started, while rows keep being
  # added and deleted, so neither count of the running database is exactly
  # what the dump holds. The rows in the dump itself were counted during
  # verification and are used where the table was found there. Otherwise, and
  # for a quiesced bundle (where all three numbers must agree anyway), it is
  # the lower of the two counts of the running database.
  for i in "${!names[@]}"; do
    d=$(awk -v t="${names[i]}" '$1 == t {print $2}' "$scratch/rowcounts")
    if [[ "$d" =~ ^[0-9]+$ && ( "$quiesce" != yes || "$d" == "${live[i]}" ) ]]; then
      final+=("$d"); source+=(dump)
    else
      if [[ -z "$d" ]]; then
        echo "    note: table ${names[i]} was not found as a COPY block in the dump; recording the count of the running database (${live[i]})"
      else
        warn "table ${names[i]}: the dump holds $d rows, the stopped database ${live[i]}; recording ${live[i]}"
      fi
      final+=("${live[i]}"); source+=(live)
    fi
  done
  rm -rf -- "$scratch"

  [[ -s "$GITLAB_HOME/config/gitlab-secrets.json" ]] ||
    die "gitlab-secrets.json not found in $GITLAB_HOME/config — a restore would be unusable"
  if [[ "$encrypt" == yes ]]; then
    # Encrypted straight from the data disk into the bundle; plain copies of the
    # archive, the secrets and .env never touch BACKUP_DIR. Each file is then
    # decrypted again from where it now lies: that proves the copy is intact and
    # that the key on this server really opens it.
    log "Encrypting the bundle with the key in $BACKUP_KEY_FILE"
    gpg_sym encrypt "$archive" "$part/${id}_gitlab_backup.tar.gpg" || die "could not encrypt the archive"
    [[ "$(gpg_sym decrypt "$part/${id}_gitlab_backup.tar.gpg" - | sha256sum | cut -d' ' -f1)" == "$sum" ]] ||
      die "the encrypted archive in $BACKUP_DIR does not decrypt to what was written (bad disk or network mount?)"
    rm -f -- "$archive"
    tar -C "$GITLAB_HOME" -cz config | gpg_sym encrypt - "$part/config.tar.gz.gpg" || die "could not store $GITLAB_HOME/config"
    grep -qx 'config/gitlab-secrets.json' <<<"$(gpg_sym decrypt "$part/config.tar.gz.gpg" - | tar -tz)" ||
      die "the stored copy of $GITLAB_HOME/config does not contain gitlab-secrets.json"
    tar -cz .env docker-compose.yml Caddyfile | gpg_sym encrypt - "$part/stack.tar.gz.gpg" || die "could not store the stack files"
  else
    # The move is a copy when BACKUP_DIR is on another disk or a network mount,
    # so the archive is hashed before it and compared after it.
    mv "$archive" "$part/"
    [[ "$(sha256sum "$part/${id}_gitlab_backup.tar" | cut -d' ' -f1)" == "$sum" ]] ||
      die "the archive changed while it was moved to $BACKUP_DIR (bad disk or network mount?)"
    tar -C "$GITLAB_HOME" -czf "$part/config.tar.gz" config
    grep -qx 'config/gitlab-secrets.json' <<<"$(tar -tzf "$part/config.tar.gz")" ||
      die "the stored copy of $GITLAB_HOME/config does not contain gitlab-secrets.json"
    mkdir "$part/stack"; cp -p .env docker-compose.yml Caddyfile "$part/stack/"
  fi

  cat > "$part/MANIFEST" <<EOF
gitlab_version=$ver
backup_id=$id
label=$label
created_utc=$stamp
source_host=$(hostname -f 2>/dev/null || hostname)
domain=${GITLAB_DOMAIN:-}
quiesced=$quiesce
fingerprint=${final[*]}
fingerprint_fields=$fields
fingerprint_source=${source[*]}
repo_manifests=$REPO_MANIFESTS
repo_bundles=$REPO_BUNDLES
repo_checksums=$repos
check_failures=$chk
secrets_failures=$sec
artifacts_failures=${files[artifacts]}
lfs_failures=${files[lfs]}
uploads_failures=${files[uploads]}
archive_sha256=$sum
encrypted=$encrypt
unresolved_upgrade=$( [[ ! -f "$MARKER" ]] || echo "$(manifest_field "$MARKER" from) -> $(manifest_field "$MARKER" to)" )
EOF
  ( cd "$part" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS )
  [[ "$encrypt" == no ]] || gpg_sym encrypt "$part/SHA256SUMS" "$part/SHA256SUMS.gpg" || die "could not seal the checksum list"
  chmod -R go-rwx "$part"
  mv "$part" "$dest"
  sync -f "$dest" 2>/dev/null || sync
  off_exit bundle
  BUNDLE=$dest; KEEP_BUNDLES+=("$dest")
  log "Backup bundle complete: $dest ($(du -sh "$dest" | cut -f1))"
}

# verify_bundle <dir> -> sets BUNDLE_ENCRYPTED (yes|no); dies unless every file
# matches its checksum. For an encrypted bundle the checksum list must also
# equal its encrypted copy SHA256SUMS.gpg. Only someone with the backup key can
# make that copy, so this shows the bundle is the one this key sealed, not just
# that it was copied without damage.
verify_bundle() {
  local b=$1 f id
  [[ -d "$b" && "$b" != *.partial ]] || die "$b is not a complete bundle directory"
  [[ -f "$b/MANIFEST" && -f "$b/SHA256SUMS" ]] || die "$b is missing MANIFEST or SHA256SUMS"
  id=$(manifest_get "$b" backup_id)
  [[ "$id" =~ ^[a-z-]+_[0-9TZ]+_[0-9.]+$ ]] || die "MANIFEST in $b has no valid backup_id"
  if [[ -f "$b/SHA256SUMS.gpg" ]]; then
    BUNDLE_ENCRYPTED=yes
    require_backup_key
    [[ "$(gpg_sym decrypt "$b/SHA256SUMS.gpg" -)" == "$(cat "$b/SHA256SUMS")" ]] ||
      die "cannot authenticate $b with the key in $BACKUP_KEY_FILE.
       Either this is not the key the bundle was encrypted with, or the bundle was altered."
  else
    BUNDLE_ENCRYPTED=no
    [[ "$(manifest_get "$b" encrypted)" != yes ]] || die "MANIFEST in $b says it is encrypted, but SHA256SUMS.gpg is missing: the bundle was altered"
  fi
  log "Verifying bundle checksums (reads the whole bundle)"
  ( cd "$b" && sha256sum --quiet --strict -c SHA256SUMS ) || die "checksum mismatch in $b — bundle is corrupt or incompletely copied"
  for f in MANIFEST "${id}_gitlab_backup.tar" config.tar.gz; do
    [[ "$f" == MANIFEST || $BUNDLE_ENCRYPTED == no ]] || f+=.gpg
    [[ -f "$b/$f" ]] && awk -v f="./$f" '$2 == f {ok = 1} END {exit !ok}' "$b/SHA256SUMS" ||
      die "$f is missing from $b or not covered by its SHA256SUMS"
  done
}

manifest_field() { { grep -E "^$2=" "$1" || true; } | head -n1 | cut -d= -f2-; }   # <key=value file> <key>
manifest_get() { manifest_field "$1/MANIFEST" "$2"; }

# --- Retention ------------------------------------------------------------------

list_bundles() {  # list_bundles <label> -> complete bundles of that label, newest first
  local d
  while read -r d; do [[ -f "$d/MANIFEST" ]] && echo "$d"; done \
    < <(find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d -name "gitlab-*-$1" 2>/dev/null | sort -r)
  return 0
}

# Bundles the current run made or relies on; never deleted by this run.
KEEP_BUNDLES=()
_unprotected() {
  local d k
  while read -r d; do
    for k in "${KEEP_BUNDLES[@]}" "${BUNDLE:-}"; do [[ "$d" != "$k" ]] || continue 2; done
    echo "$d"
  done
}

# prune_bundles <label>...: keep the newest $BACKUP_KEEP bundles of each label.
# Only scheduled, unverified and pre-upgrade bundles are ever passed here;
# manual and migration bundles are never deleted automatically.
prune_bundles() {
  local label old
  for label in "$@"; do
    while read -r old; do
      echo "    pruning old bundle $old"
      rm -rf -- "$old"
    done < <(list_bundles "$label" | tail -n +$((BACKUP_KEEP + 1)) | _unprotected)
  done
}

# --- Bundle encryption ----------------------------------------------------------
# BACKUP_ENCRYPT=yes: every file of a bundle that holds data or secrets is
# encrypted with gpg (symmetric AES-256), with the contents of BACKUP_KEY_FILE as
# passphrase. gpg is in Ubuntu main on 22.04 and 24.04. gpg's integrity check
# makes decryption fail if the ciphertext was changed by someone without the key.

require_backup_key() {
  local m
  command -v gpg >/dev/null || die "gpg is needed for encrypted bundles: sudo apt-get install gnupg"
  [[ -s "$BACKUP_KEY_FILE" ]] || die "the backup key $BACKUP_KEY_FILE is missing or empty.
       Encrypted bundles cannot be written or read without it. Copy your saved key there
       (mode 600, owner root), or give restore.sh/install.sh --key-file <file>."
  m=$(stat -L -c '%a' "$BACKUP_KEY_FILE")
  _root_only "$BACKUP_KEY_FILE" && (( (8#$m & 077) == 0 )) ||
    die "the backup key $BACKUP_KEY_FILE must belong to root and be readable by nobody else: sudo chown root:root $(q "$BACKUP_KEY_FILE") && sudo chmod 600 $(q "$BACKUP_KEY_FILE")"
}

gpg_sym() {  # gpg_sym <encrypt|decrypt> <in|-> <out|->
  local home rc=0; local -a op=(--decrypt)
  [[ "$1" == decrypt ]] || op=(--symmetric --cipher-algo AES256 --compress-algo none)
  # An empty GNUPGHOME: nothing of root's own gpg setup is read or changed. The
  # lock (descriptor 9) is not passed on, so a lingering gpg-agent cannot hold it.
  home=$(mktemp -d)
  gpg --homedir "$home" --batch --yes --quiet --no-tty --pinentry-mode loopback \
      --passphrase-file "$BACKUP_KEY_FILE" "${op[@]}" -o "$3" "$2" 9>&- || rc=$?
  gpgconf --homedir "$home" --kill all >/dev/null 2>&1 9>&- || true
  rm -rf -- "$home"
  return $rc
}

# --- Caddy ----------------------------------------------------------------------

caddy_image() { awk '/^  caddy:/ {f=1} f && $1 == "image:" {print $2; exit}' docker-compose.yml; }

# Earlier versions of this stack kept Caddy's certificates in named volumes.
# Copy them into the bind mounts before Caddy is recreated on the new mounts,
# so certificates and the ACME account survive (no re-issue, no rate limits).
compose_project() {
  local p; p=$(docker compose config --format json 2>/dev/null | jq -r '.name // empty' 2>/dev/null || true)
  echo "${p:-gitlab}"
}

migrate_caddy_volumes() {
  local vol sub project; project=$(compose_project)
  for sub in data config; do
    vol="${project}_caddy_${sub}"
    docker volume inspect "$vol" >/dev/null 2>&1 || continue
    if [[ -n "$(ls -A "$GITLAB_HOME/caddy/$sub" 2>/dev/null)" ]]; then
      continue   # already migrated
    fi
    log "Migrating Caddy $sub from volume $vol to $GITLAB_HOME/caddy/$sub"
    mkdir -p "$GITLAB_HOME/caddy/$sub"
    # The pinned Caddy image is used for the copy (it has cp); no other image is pulled.
    docker run --rm --entrypoint cp -v "$vol":/from:ro -v "$GITLAB_HOME/caddy/$sub":/to "$(caddy_image)" -a /from/. /to/ ||
      die "could not copy volume $vol; Caddy left as is"
    echo "    old volume $vol kept; remove it later with: sudo docker volume rm $vol"
  done
}

# 0 if this server answers HTTPS for the domain with a valid certificate.
# Asked locally (--resolve), so it does not depend on where DNS points.
probe_https() {
  local i code
  for (( i = 0; i < 12; i++ )); do
    code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 15 --resolve "$GITLAB_DOMAIN:443:127.0.0.1" \
      "https://$GITLAB_DOMAIN/users/sign_in" 2>/dev/null) && [[ "$code" =~ ^[23] ]] && return 0
    sleep 10
  done
  return 1
}

# Start or recreate Caddy. The pinned image is fetched first if it is not on
# the machine (free space checked, see pull_image), so neither the commands
# below nor the volume migration pull anything by themselves. Too little space
# or a Caddyfile that does not validate with the pinned image stops here,
# before the running Caddy is touched.
#
# Without an argument, a running Caddy is replaced only if Compose finds its
# service changed (image, environment, ports, mounts); otherwise `docker compose
# up` leaves it alone. The content of the Caddyfile is not part of that: it is
# a bind-mounted file, and a running container keeps the file it was started
# with (once an editor has replaced the file, even a reload inside the
# container would read the old one). With "apply" the container is therefore
# always recreated, which is what puts a changed Caddyfile into effect; HTTPS
# is down for the few seconds that takes.
# Status, for callers, which run it in a subshell because it can end through die:
#   0  Caddy runs and HTTPS answers
#   3  Caddy was started but HTTPS does not answer
#   1  stopped before Caddy was touched: the image could not be pulled (return),
#      or too little disk space, an invalid Caddyfile or a failed volume copy
#      (die). A Caddy that was running is still running, unchanged.
#   4  `docker compose up` for Caddy failed: it may or may not be running
recreate_caddy() {  # recreate_caddy [apply]
  local force=()
  [[ "${1:-}" != apply ]] || force=(--force-recreate)
  mkdir -p "$GITLAB_HOME/caddy/data" "$GITLAB_HOME/caddy/config"
  pull_image "$(caddy_image)" "$CADDY_IMAGE_KB" ||
    { warn "could not pull $(caddy_image); Caddy was left as it is"; return 1; }
  migrate_caddy_volumes
  docker run --rm -e GITLAB_DOMAIN="$GITLAB_DOMAIN" -e ACME_EMAIL="$ACME_EMAIL" \
    -v "$(pwd)/Caddyfile":/etc/caddy/Caddyfile:ro "$(caddy_image)" caddy validate --config /etc/caddy/Caddyfile >/dev/null ||
    die "the Caddyfile does not validate with $(caddy_image); Caddy was left as it is"
  docker compose up -d --no-deps "${force[@]}" caddy || return 4
  log "Checking that https://$GITLAB_DOMAIN answers on this server"
  probe_https || return 3
}
