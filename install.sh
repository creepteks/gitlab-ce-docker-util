#!/usr/bin/env bash
# Setup of GitLab CE + Caddy on Ubuntu 22.04 / 24.04.
# Run from this directory (owned by root) as root:
#   sudo ./install.sh --fresh             NEW installation: creates GITLAB_HOME and an empty GitLab
#   sudo ./install.sh                     re-run on an existing installation (safe; also after
#                                         updating these scripts). A running GitLab container is
#                                         left as it is, and a changed Caddyfile is not applied.
#   sudo ./install.sh --redeploy          apply changes in docker-compose.yml, in the Caddyfile and to
#                                         GITLAB_DOMAIN, GITLAB_SSH_PORT or TZ in .env (same version,
#                                         data kept): the GitLab container is recreated if its
#                                         configuration changed (minutes of downtime); Caddy is
#                                         created anew every time (seconds without HTTPS)
#   sudo ./install.sh --restore <bundle>  new server: install, then restore a backup bundle.
#       with: --key-file <file>           the backup key, for an encrypted bundle (installed as BACKUP_KEY_FILE)
#             --allow-unencrypted         accept a bundle that is not encrypted
#             --keep-local-stack          keep this directory's docker-compose.yml / Caddyfile
#             --force                     replace GitLab data that already exists here (moved aside)
#             --yes                       do not ask for confirmation
#
# If Caddy cannot be started or replaced, or HTTPS does not answer on this
# server, the timers are installed all the same and the run ends with a warning
# and a non-zero exit (exit 0 for --restore when only HTTPS does not answer: on
# a new server DNS still points elsewhere). With --restore that includes the
# case that restore.sh verified the restore but could not start Caddy. A restore
# that failed or was not verified stops install.sh at once, without timers.
#
# Safe to re-run: packages, Docker Engine and Compose that are already installed
# are left alone, and without --redeploy a running GitLab container is not
# recreated or restarted. Web and background jobs are started if a killed backup
# left them stopped in a running container, with or without --redeploy. Without
# --redeploy Caddy is recreated only if its image or its settings in
# docker-compose.yml / .env changed. Except with
# --restore, which replaces the data, it never starts GitLab on data from
# another version, on a GITLAB_HOME without GitLab data (unless --fresh), on
# another data directory than the existing container uses, after an upgrade or
# restore that was not verified, or on an instance frozen by backup.sh --migrate.
# It does nothing beside a GitLab container that is not of the pinned version
# and is running or being restarted: it refuses, and never stops a container
# itself. (If the container is of another version than the data, the message
# prints the command that stops it; if only .env was changed, the command that
# puts the data's version back.) It says "GitLab is up" only after it has
# checked that what answers is the pinned version on data of that version.
# Timers are enabled when first installed (also by the next run, if a run was
# killed before it enabled them); one you disabled later stays disabled.
set -euo pipefail

cd "$(dirname "$(readlink -f "$0")")"
. ./lib.sh
# The directory name is written into systemd units; keep it to characters that
# need no escaping there (spaces are fine).
[[ "$(pwd)" =~ ^[A-Za-z0-9\ ._/@+,-]+$ ]] || die "the install directory $(pwd) contains characters that are not supported in its path; rename it"

REDEPLOY=0 FRESH=0 RESTORE_BUNDLE="" RESTORE_OPTS=() KEY_FILE="" ALLOW_PLAIN=0
RC_NO_CADDY=10   # restore.sh: restored, verified, GitLab in service, Caddy not started (see its header)
while (( $# )); do
  case "$1" in
    --redeploy) REDEPLOY=1 ;;
    --fresh)    FRESH=1 ;;
    --restore)  [[ -n "${2:-}" ]] || die "--restore needs a bundle directory"; RESTORE_BUNDLE=$(readlink -f "$2"); shift ;;
    --key-file) [[ -n "${2:-}" ]] || die "--key-file needs a file"; KEY_FILE=$(readlink -f "$2"); shift
                [[ -s "$KEY_FILE" ]] || die "key file not found or empty: $KEY_FILE"
                RESTORE_OPTS+=(--key-file "$KEY_FILE") ;;
    --allow-unencrypted) ALLOW_PLAIN=1; RESTORE_OPTS+=("$1") ;;
    --force|--yes|-y|--keep-local-stack) RESTORE_OPTS+=("$1") ;;
    -h|--help)  awk 'NR > 1 && /^#/ {print; next} NR > 1 {exit}' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done
[[ -n "$RESTORE_BUNDLE" || ${#RESTORE_OPTS[@]} -eq 0 ]] ||
  die "--key-file, --allow-unencrypted, --keep-local-stack, --force and --yes only make sense together with --restore <bundle>"
[[ -z "$RESTORE_BUNDLE" || -d "$RESTORE_BUNDLE" ]] || die "bundle not found: $RESTORE_BUNDLE"

require_root
. /etc/os-release
[[ "${ID:-}" == "ubuntu" ]] || die "this script targets Ubuntu (found: ${ID:-unknown})"
[[ "${VERSION_ID:-}" =~ ^(22|24)\.04$ ]] || warn "written for Ubuntu 22.04 and 24.04; this is ${VERSION_ID:-unknown}"

if [[ ! -f .env ]]; then
  if [[ -n "$RESTORE_BUNDLE" ]]; then
    # New server: take .env from the bundle, but only after the bundle has been
    # verified, and never execute it. You review it before anything is installed.
    check_install_dir
    BACKUP_KEY_FILE=${KEY_FILE:-/etc/gitlab-backup.key}
    verify_bundle "$RESTORE_BUNDLE"
    if [[ "$BUNDLE_ENCRYPTED" == yes ]]; then
      gpg_sym decrypt "$RESTORE_BUNDLE/stack.tar.gz.gpg" - | tar -xz --no-same-owner -O .env > .env.from-bundle ||
        { rm -f .env.from-bundle; die "cannot read .env from the bundle"; }
    else
      (( ALLOW_PLAIN )) || die "$RESTORE_BUNDLE is not encrypted, so nothing shows who made it.
       If it never left storage you trust, re-run with --allow-unencrypted."
      cp "$RESTORE_BUNDLE/stack/.env" .env.from-bundle
    fi
    chmod 600 .env.from-bundle; mv .env.from-bundle .env
    echo "Copied .env from the bundle. Review it (GITLAB_DOMAIN, PUBLIC_IP, GITLAB_HOME, BACKUP_DIR, BACKUP_KEY_FILE),"
    echo "then re-run the same command."
    exit 1
  fi
  cp .env.example .env; chmod 600 .env
  die "created .env from template — edit it, then re-run"
fi
load_env
[[ "$GITLAB_DOMAIN" != "sub.domain.com" ]] || die "set GITLAB_DOMAIN in .env"
[[ "$ACME_EMAIL" != "admin@domain.com" ]] || die "set ACME_EMAIL in .env"
[[ -n "${AUTO_PATCH:-}" ]] || die "AUTO_PATCH is not set in .env. Add one of these lines, then re-run:
         AUTO_PATCH=yes   the weekly timer installs new patch releases of the current minor version by itself
         AUTO_PATCH=no    the weekly timer only checks and alerts; you run sudo ./upgrade.sh --patch-only yourself"
[[ -n "${BACKUP_ENCRYPT:-}" ]] || die "BACKUP_ENCRYPT is not set in .env. Add one of these lines, then re-run:
         BACKUP_ENCRYPT=yes   bundles are encrypted with a key file (created now if there is none).
                              Without a copy of that key a bundle can NOT be restored.
         BACKUP_ENCRYPT=no    bundles stay unencrypted: database and gitlab-secrets.json in the clear;
                              anyone who can read a bundle has every secret of this instance"
take_lock

# --- Prerequisites (install only what is missing) ---------------------------

pkg_installed() { dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q "install ok installed"; }

apt_updated=0
apt_install() {
  (( apt_updated )) || { apt-get update -qq; apt_updated=1; }
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@" >/dev/null
}

log "Checking prerequisites"
missing=()
for p in ca-certificates curl jq dnsutils iproute2 $( [[ "$BACKUP_ENCRYPT" == yes ]] && echo gnupg ); do
  if pkg_installed "$p"; then skip "$p already installed"; else missing+=("$p"); fi
done
if (( ${#missing[@]} )); then
  echo "    installing: ${missing[*]}"
  apt_install "${missing[@]}"
fi

# --- Backup key -----------------------------------------------------------------

if [[ "$BACKUP_ENCRYPT" == yes ]]; then
  if [[ -n "$KEY_FILE" && ! -e "$BACKUP_KEY_FILE" ]]; then
    install -m 600 -o root -g root "$KEY_FILE" "$BACKUP_KEY_FILE"
    echo "    installed the backup key from $KEY_FILE as $BACKUP_KEY_FILE"
  elif [[ ! -e "$BACKUP_KEY_FILE" && -n "$RESTORE_BUNDLE" && -f "$RESTORE_BUNDLE/SHA256SUMS.gpg" ]]; then
    die "$RESTORE_BUNDLE is encrypted and there is no backup key at $BACKUP_KEY_FILE.
       Bring the key file you saved from the old server and add: --key-file <file>"
  elif [[ ! -e "$BACKUP_KEY_FILE" ]]; then
    ( umask 077; { head -c 32 /dev/urandom | base64 -w0; echo; } > "$BACKUP_KEY_FILE" )
    cat <<EOF

==========================================================================
A NEW BACKUP KEY was created:  $BACKUP_KEY_FILE
From now on every bundle is encrypted with it and CANNOT be restored without
it. It exists only on this server. Copy it NOW to a safe place that is neither
this server nor where the bundles go (password manager, printed copy):

    sudo cat $(q "$BACKUP_KEY_FILE")
==========================================================================
EOF
    confirm "Have you stored a copy of this key somewhere else?" ||
      die "Store the key, then re-run. (It stays in place; bundles made in the meantime are encrypted with it.)"
  fi
  require_backup_key
fi

add_docker_repo() {
  if [[ -f /etc/apt/sources.list.d/docker.list || -f /etc/apt/sources.list.d/docker.sources ]]; then
    return
  fi
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${VERSION_CODENAME} stable" \
    > /etc/apt/sources.list.d/docker.list
  apt_updated=0
}

# --- Docker Engine ------------------------------------------------------------
# Any existing install (docker-ce, Ubuntu's docker.io, snap) is kept as is; we
# never replace or upgrade it.

log "Checking Docker Engine"
if command -v docker >/dev/null; then
  skip "$(docker --version)"
else
  echo "    installing Docker Engine from download.docker.com"
  add_docker_repo
  apt_install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
fi

if docker info >/dev/null 2>&1; then
  skip "Docker daemon already running"
  # Make sure it comes back after reboot (no-op when already enabled / not systemd-managed).
  systemctl is-enabled --quiet docker 2>/dev/null || systemctl enable docker >/dev/null 2>&1 || true
elif systemctl cat docker.service >/dev/null 2>&1; then
  echo "    starting docker.service"
  systemctl enable --now docker
elif command -v snap >/dev/null && snap list docker >/dev/null 2>&1; then
  echo "    starting snap docker"
  snap start --enable docker
fi
docker info >/dev/null 2>&1 || die "Docker is installed but the daemon is not reachable (check: systemctl status docker)"

# --- Docker Compose v2 --------------------------------------------------------
# `docker compose` (plugin) is required; the legacy standalone docker-compose v1 is not.

log "Checking Docker Compose"
if docker compose version >/dev/null 2>&1; then
  skip "Docker Compose $(docker compose version --short)"
else
  echo "    installing Docker Compose v2 plugin"
  if pkg_installed docker-ce; then
    add_docker_repo
    apt_install docker-compose-plugin
  elif pkg_installed docker.io; then
    apt_install docker-compose-v2      # Ubuntu's plugin package matching docker.io
  else
    die "Docker was not installed via apt; install the Compose v2 plugin manually: https://docs.docker.com/compose/install/linux/"
  fi
  docker compose version >/dev/null 2>&1 || die "docker compose still unavailable after install"
fi

# --- DNS sanity check -----------------------------------------------------------
# The domain's A record(s) must point at this server, or Let's Encrypt fails.
# "This server" means any of:
#   - PUBLIC_IP from .env (if set, it replaces auto-detection; space/comma list allowed)
#   - an IPv4 address on a local interface (covers multiple IPs, floating IPs bound to the NIC)
#   - the outbound IP seen by ipify, fetched without any HTTP proxy
# Behind 1:1 NAT (AWS elastic IP, GCP external IP) none of the auto-detected
# addresses may equal the public one; set PUBLIC_IP in that case.

ipv4_only() { grep -Eo '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || true; }

check_dns() {
  log "Checking DNS for $GITLAB_DOMAIN"

  local dns_ips expected source
  # +short may print CNAME targets first; keep only the addresses.
  dns_ips=$( { dig +short A "$GITLAB_DOMAIN" || true; } | ipv4_only | sort -u)

  if [[ -n "${PUBLIC_IP:-}" ]]; then
    expected=$(tr ', ' '\n\n' <<<"$PUBLIC_IP" | ipv4_only | sort -u)
    [[ -n "$expected" ]] || die "PUBLIC_IP='$PUBLIC_IP' in .env is not a valid IPv4 address"
    source="PUBLIC_IP (.env)"
  else
    local local_ips outbound_ip
    local_ips=$(ip -4 -o addr show scope global 2>/dev/null | awk '{split($4,a,"/"); print a[1]}' | sort -u)
    outbound_ip=$( { curl -fsS4 --noproxy '*' --max-time 10 https://api.ipify.org 2>/dev/null || true; } | ipv4_only)
    expected=$(printf '%s\n%s\n' "$local_ips" "$outbound_ip" | sed '/^$/d' | sort -u)
    source="auto-detected"
  fi

  if [[ -z "$dns_ips" ]]; then
    die "$GITLAB_DOMAIN has no A record — create one pointing at this server's public IP first
       ($source addresses: $(echo $expected))"
  fi

  # Let's Encrypt prefers IPv6 when the name has an AAAA record. One that points
  # somewhere else makes certificate issue fail although the A record is right.
  local aaaa local6
  aaaa=$( { dig +short AAAA "$GITLAB_DOMAIN" || true; } | { grep : || true; } | sort -u)
  local6=$(ip -6 -o addr show scope global 2>/dev/null | awk '{split($4,a,"/"); print a[1]}' | sort -u)
  if [[ -n "$aaaa" && -z "$(comm -12 <(echo "$aaaa") <(echo "$local6"))" ]]; then
    warn "$GITLAB_DOMAIN has AAAA record(s) $(echo $aaaa) that are not on an interface of this server.
         If they do not reach this server, remove them, or Let's Encrypt validation over IPv6 fails."
  fi

  local match
  match=$(comm -12 <(echo "$dns_ips") <(echo "$expected"))
  if [[ -n "$match" ]]; then
    skip "$GITLAB_DOMAIN -> $(echo $match) matches this server ($source)"
    return
  fi

  echo "WARNING: $GITLAB_DOMAIN does not resolve to any address of this server."
  echo "    DNS A record(s):        $(echo $dns_ips)"
  if [[ -n "${PUBLIC_IP:-}" ]]; then
    echo "    PUBLIC_IP (.env):       $(echo $expected)"
  else
    echo "    Local interface IPv4:   $(echo ${local_ips:-none})"
    echo "    Outbound IP (ipify):    ${outbound_ip:-unavailable}"
    echo "    If the server is behind NAT/an elastic IP, set PUBLIC_IP=<dns ip> in .env."
  fi
  echo "    Cloudflare-proxied records (orange cloud) must be set to DNS only for Let's Encrypt HTTP-01."
  read -rp "Continue anyway? [y/N] " ans || ans=""
  [[ "$ans" =~ ^[Yy]$ ]] || exit 1
}

# --- Existing deployments -----------------------------------------------------

project=$(compose_project)

stack_running=0 first_start=0
if [[ -n "$(docker compose ps -q --status running gitlab 2>/dev/null)" ]]; then
  stack_running=1
fi

# A GitLab container that is NOT part of this compose project would clash on
# ports and data. Don't touch it — stop and let the operator decide.
foreign=$(docker ps --format '{{.Names}}|{{.Image}}|{{.Label "com.docker.compose.project"}}' 2>/dev/null |
  awk -F'|' -v p="$project" '$2 ~ /^(docker\.io\/)?gitlab\/gitlab-(ce|ee)(:|@|$)/ && $3 != p {print $1}' || true)
if [[ -n "$foreign" ]]; then
  die "another GitLab container is already running outside this stack: $foreign
       Leaving it untouched. Stop/remove it first, or manage that deployment instead."
fi

prepare_host() {
  check_dns
  # Fail early if something other than this stack already holds the needed ports.
  if [[ -z "$(docker compose ps -q 2>/dev/null)" ]]; then
    busy=$(ss -Hltnp "( sport = :80 or sport = :443 or sport = :${GITLAB_SSH_PORT} )" 2>/dev/null || true)
    [[ -z "$busy" ]] || die "ports 80/443/${GITLAB_SSH_PORT} are already in use:
$busy
       Stop that service (or put it behind Caddy) first."
  fi
  # No ufw rules are added: ports published by Docker bypass ufw completely, so
  # a rule there neither opens nor closes them.
  if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
    echo "    note: ufw is active but does not filter Docker's published ports. 80, 443 and ${GITLAB_SSH_PORT}"
    echo "          are reachable from wherever your provider's firewall / security group allows."
  fi
  mkdir -p "$GITLAB_HOME"/{config,logs,data,caddy/data,caddy/config}
  chmod 755 "$GITLAB_HOME"
}

if [[ -n "$RESTORE_BUNDLE" ]]; then
  # --- New server from a backup bundle ------------------------------------------
  prepare_host
  log "Restoring bundle $RESTORE_BUNDLE"
  # --force is passed on only if you gave it: existing data is never replaced
  # on this script's own initiative.
  # restore.sh ends in one of three ways:
  #   0   restored, verified, GitLab in service, Caddy started: go on.
  #   10  the same, but Caddy could not be started. The instance is in service
  #       and its marker is gone, so it needs its backup timer and its alerts:
  #       go on as well. The Caddy step below is tried once more, and its
  #       result decides how this run ends.
  #   anything else (an error, a failed check, a declined question, a signal):
  #       nothing was restored, or it was not verified. Stop here, at once:
  #       no timers are installed or changed, and the marker restore.sh left
  #       is not touched.
  restore_rc=0
  bash ./restore.sh "$RESTORE_BUNDLE" --called-by-install "${RESTORE_OPTS[@]}" || restore_rc=$?
  if (( restore_rc == RC_NO_CADDY )) && [[ ! -e "$RESTORE_MARKER" ]]; then
    log "restore.sh: GitLab is restored, verified and in service, but Caddy was not started. Going on: Caddy is tried once more, then the timers are installed"
  elif (( restore_rc != 0 )); then
    echo "ERROR: the restore did not complete (restore.sh ended with status $restore_rc; its last message is above)." >&2
    echo "       install.sh stops here. It has not installed or changed the timers." >&2
    (( restore_rc != RC_NO_CADDY )) || restore_rc=1
    exit "$restore_rc"
  fi
  load_env      # restore.sh pinned GITLAB_VERSION to the bundle's version
elif (( stack_running && ! REDEPLOY )) && ! container_is_unverified; then
  preflight
  log "GitLab stack '$project' is already running; leaving the GitLab container untouched"
  docker compose ps --format 'table {{.Service}}\t{{.Image}}\t{{.Status}}'
  echo "    Use ./upgrade.sh to change versions. Changes in docker-compose.yml, in the Caddyfile, or to"
  echo "    GITLAB_DOMAIN, GITLAB_SSH_PORT or TZ in .env are applied by: sudo ./install.sh --redeploy"
  # A backup or upgrade run that was killed outright while it had web and jobs
  # stopped for a snapshot leaves them stopped. Starting them is a no-op otherwise.
  start_web_and_jobs
else
  # --- Fresh install, or start/recreate an existing one on the SAME version -----
  preflight
  dv=$(data_version)
  [[ -n "$dv" ]] || first_start=1
  if [[ -n "$dv" ]]; then
    log "Existing GitLab $dv data found in $GITLAB_HOME/data; it will be reused as-is"
  elif [[ -n "$(ls -A "$GITLAB_HOME/data" 2>/dev/null)" ]]; then
    # GitLab writes VERSION some way into the first start of a new installation;
    # before that the directory already has content.
    wait_note=""
    (( ! stack_running )) || wait_note="
       A GitLab container is running on it now. If that is the first start of a NEW installation, it has not
       got as far as writing that file yet; nothing is recreated under it. Wait for it with: sudo ./install.sh"
    die "$GITLAB_HOME/data is not empty but has no GitLab VERSION file. Refusing to start on unknown data.$wait_note
       If the first start of a NEW installation was interrupted or failed and there is nothing to keep, move the
       half-created data away and start again (the container is stopped first; nothing is deleted):
         sudo docker compose stop gitlab && sudo mv $(q "$GITLAB_HOME/data") $(q "$GITLAB_HOME/data.interrupted-$(date -u +%Y%m%dT%H%M%SZ)") && sudo ./install.sh --fresh"
  elif (( ! FRESH )); then
    die "$(explain_no_data ", and starting now would create a NEW, EMPTY GitLab.")"
  fi
  prepare_host

  # A container left by a restore that was killed or failed still has restart
  # policy "no" and git over SSH on 127.0.0.1. Getting here means its marker is
  # gone (you accepted the instance), so it is recreated for normal service.
  # (A container that has these settings because docker-compose.yml was edited
  # to them is not such a leftover; see container_is_unverified in lib.sh.)
  recreate=()
  if container_is_unverified; then
    log "The GitLab container was created by an unfinished restore (not restarted after a reboot, SSH on 127.0.0.1 only); recreating it for service"
    recreate=(--force-recreate)
  fi
  log "Starting GitLab $GITLAB_VERSION"
  # The GitLab image is fetched here, explicitly (Caddy's in recreate_caddy
  # below). The compose file itself never pulls the GitLab image
  # (pull_policy: never), so a version typed into .env by hand cannot be
  # downloaded and started by a plain `docker compose up`.
  pull_image "gitlab/gitlab-ce:$GITLAB_VERSION" || die "could not pull gitlab/gitlab-ce:$GITLAB_VERSION"
  cid_before=$(gitlab_running_cid)
  docker compose up -d --no-deps "${recreate[@]}" gitlab
  # --redeploy on a container that was running and that Compose found unchanged:
  # `up` did nothing to it, so web and jobs that a killed backup or upgrade run
  # left stopped are started here, as in the branch above. A container that was
  # just created or started is still booting and starts all its services itself;
  # nothing is run inside it until it reports healthy.
  if [[ -n "$cid_before" && "$(gitlab_running_cid)" == "$cid_before" ]]; then start_web_and_jobs; fi
fi

log "Waiting for GitLab to become healthy (first boot takes 3-10 minutes)"
rc=0; wait_healthy 30 || rc=$?
(( rc == 0 )) || { explain_unhealthy "$rc"; die "GitLab is not healthy — check: sudo docker compose logs gitlab"; }
# Not trusted from the checks above: what answers now must be the pinned version
# on data of that version, or nothing below is said or set up for it.
confirm_pinned_version
# In a subshell: whatever goes wrong with Caddy (image cannot be pulled, Docker's
# disk full, Caddyfile invalid, Caddy cannot be started, HTTPS not answering),
# the timers below are still written, so the backup and its failure alerts
# never depend on it. That holds in every mode that gets here, also for
# --restore after restore.sh could not start Caddy (status 10 above). The
# script then ends with a warning, and with a non-zero exit except in one case:
# --restore with Caddy running and only HTTPS not answering (see the end).
# caddy_rc (see recreate_caddy): 0 fine, 3 Caddy runs but HTTPS does not answer,
# 1 stopped before Caddy was touched, anything else: starting it failed.
# With --redeploy Caddy is always created anew ("apply"): that is what puts a
# changed Caddyfile into effect, and it costs a few seconds without HTTPS.
# Without it a running Caddy is only replaced if its image or its settings in
# docker-compose.yml / .env changed.
caddy_rc=0; ( recreate_caddy $( (( ! REDEPLOY )) || echo apply ) ) || caddy_rc=$?

# --- Timers (rewritten each run, so path changes apply) -------------------------
# Both jobs name gitlab-maint-alert@<unit> in OnFailure=, so a failed, killed or
# timed-out run is reported through notify.sh instead of only landing in the journal.

install_dir=$(pwd)
# The unit of the Docker daemon, if systemd has one (docker.service for docker-ce
# and docker.io, snap.docker.dockerd.service for the snap). Wants=, not
# Requires=: a missing unit must not stop the job from starting, and a Docker
# restart must not kill a running backup.
docker_unit=""
for u in docker.service snap.docker.dockerd.service; do
  if systemctl cat "$u" >/dev/null 2>&1; then docker_unit=$u; break; fi
done

write_timer() {  # write_timer <name> <description> <OnCalendar> <Persistent> <timeout> <script + args>
  cat > "/etc/systemd/system/$1.service" <<UNIT
[Unit]
Description=$2
${docker_unit:+After=$docker_unit
Wants=$docker_unit
}OnFailure=gitlab-maint-alert@%n.service

[Service]
Type=oneshot
WorkingDirectory=$install_dir
ExecStart=/bin/bash "$install_dir/${6%% *}" ${6#* }
TimeoutStartSec=$5
UNIT
  cat > "/etc/systemd/system/$1.timer" <<UNIT
[Unit]
Description=$2

[Timer]
OnCalendar=$3
RandomizedDelaySec=30m
Persistent=$4

[Install]
WantedBy=timers.target
UNIT
}

# A timer is enabled when it is first installed. After that its state is yours:
# one you disabled stays disabled, however often install.sh runs.
# "First installed" has to survive a run that is killed, or fails, between
# writing the unit and enabling it; otherwise the next run would find the unit,
# take the timer for one you disabled, and the daily backup would never run.
# So a file .<timer>.first-enable is created next to the unit before the unit
# is written, and removed once the timer has been enabled. A timer counts as
# new while its unit is missing (or empty) or that file exists. (systemd ignores
# hidden files in its unit directory.) Both changes are synced, so a power loss
# neither loses the note before the unit exists nor brings it back later.
unit_dir=/etc/systemd/system
is_new_timer() {  # is_new_timer <timer>: 0 if this run has to enable it
  [[ ! -s "$unit_dir/$1" || -e "$unit_dir/.$1.first-enable" ]] || return 1
  : > "$unit_dir/.$1.first-enable"
  sync "$unit_dir/.$1.first-enable" "$unit_dir" 2>/dev/null || true   # on disk before the unit is
}
set_timer() {  # set_timer <timer> <1 if it is new>
  if (( $2 )); then
    systemctl enable --now "$1"
    rm -f "$unit_dir/.$1.first-enable"
    sync "$unit_dir" 2>/dev/null || true
  elif systemctl is-enabled --quiet "$1" 2>/dev/null; then
    systemctl restart "$1"      # pick up a changed schedule
  else
    warn "$1 is disabled and was left disabled. To turn it on: sudo systemctl enable --now $1"
  fi
}

log "Installing timers: daily backup, weekly patch check"
new_backup=0 new_patch=0
! is_new_timer gitlab-backup.timer || new_backup=1
! is_new_timer gitlab-patch-upgrade.timer || new_patch=1
cat > /etc/systemd/system/gitlab-maint-alert@.service <<UNIT
[Unit]
Description=Report failed GitLab maintenance job %i

[Service]
Type=oneshot
ExecStart=/bin/bash "$install_dir/notify.sh" --unit %i
UNIT
# A missed backup is caught up after boot (Persistent). A missed upgrade is not:
# it must not start right after a daytime reboot. The time limits are far above
# what the scripts themselves wait for, so systemd never kills a hop half-way.
write_timer gitlab-backup "Daily GitLab backup bundle" "*-*-* 02:15:00" true 12h "backup.sh --scheduled"
write_timer gitlab-patch-upgrade "GitLab CE patch releases: apply (AUTO_PATCH=yes) or report (AUTO_PATCH=no)" "Sun *-*-* 03:30:00" false 24h "upgrade.sh --scheduled"
systemctl daemon-reload
set_timer gitlab-backup.timer "$new_backup"
set_timer gitlab-patch-upgrade.timer "$new_patch"
if [[ "$AUTO_PATCH" == yes ]]; then
  echo "    AUTO_PATCH=yes: patch releases of the current minor version are installed unattended (Sundays 03:30)."
else
  echo "    AUTO_PATCH=no: nothing is upgraded unattended; the weekly job reports new patch releases."
fi
if [[ -z "${ALERT_URL:-}" ]]; then
  warn "ALERT_URL is not set in .env: a failed backup or upgrade is only recorded in
         /var/log/gitlab-maint-alerts.log and the journal. Nobody is notified."
fi

if systemctl is-enabled --quiet gitlab-backup.timer 2>/dev/null; then
  backup_note="daily at about 02:15; copy them OFF this server"
else
  backup_note="NO AUTOMATIC BACKUP: gitlab-backup.timer is disabled; turn it on with: sudo systemctl enable --now gitlab-backup.timer"
fi
# What the first line may say depends on Caddy. If the step stopped before
# Caddy was touched (status 1), a Caddy that was already running still serves
# as before. If `docker compose up` failed, only "is a Caddy running" is known.
caddy_running=0; [[ -z "$(docker compose ps -q --status running caddy 2>/dev/null || true)" ]] || caddy_running=1
if (( caddy_rc == 0 )); then
  up_line="GitLab is up:  https://$GITLAB_DOMAIN"
elif (( caddy_rc == 3 )); then
  up_line="GitLab is up, but https://$GITLAB_DOMAIN does NOT answer on this server (see the warning at the end)"
elif (( caddy_rc == 1 && caddy_running )); then
  up_line="GitLab is up:  https://$GITLAB_DOMAIN   (through the Caddy that was already running; it was NOT replaced, see the warning at the end)"
elif (( caddy_running )); then
  up_line="GitLab is running; Caddy did not start cleanly (see the warning at the end)"
else
  up_line="GitLab is running, but NOT served: Caddy is not running (see the warning at the end)"
fi
cat <<EOF

$up_line
Git over SSH:  ssh://git@$GITLAB_DOMAIN:$GITLAB_SSH_PORT/<group>/<project>.git
Backups:       $BACKUP_DIR  ($backup_note)
               $( [[ "$BACKUP_ENCRYPT" == yes ]] && echo "encrypted with $BACKUP_KEY_FILE - without a copy of that key they cannot be restored" || echo "NOT encrypted (BACKUP_ENCRYPT=no): they hold the database and all secrets in the clear" )
EOF
# Only right after a first start: GitLab rewrites that file on later starts with
# a value that was never applied, and a restored instance has its old passwords.
if [[ -n "$RESTORE_BUNDLE" ]]; then
  echo "Accounts and passwords are those of the restored instance."
elif (( first_start )) && pw=$(docker compose exec -T gitlab grep 'Password:' /etc/gitlab/initial_root_password 2>/dev/null); then
  cat <<EOF

Log in as 'root'. The initial password (auto-deleted after 24h) is:
  $pw
Change it right away, and turn off public sign-up if not needed:
  Admin > Settings > General > Sign-up restrictions.
EOF
fi
# How the run ends when the Caddy step did not succeed. Everything else was done.
#   Caddy not started or not replaced: non-zero, in every mode.
#   Caddy runs, HTTPS does not answer: non-zero, except with --restore: on a new
#   server DNS usually still points at the old one, and no certificate can be
#   issued before it moves.
if (( caddy_rc == 3 )); then
  warn "Caddy is running, but https://$GITLAB_DOMAIN did not answer on this server with a valid certificate.
         Everything else was done, including the timers.
         Check: sudo docker compose ps; sudo docker compose logs caddy   (certificate issue needs DNS pointing here and port 80 reachable)"
  [[ -z "$RESTORE_BUNDLE" ]] ||
    echo "         After a restore on a new server this is expected until DNS points here; then run: sudo docker compose restart caddy" >&2
  [[ -n "$RESTORE_BUNDLE" ]] || exit 1
elif (( caddy_rc != 0 )); then
  if (( caddy_rc == 1 && caddy_running )); then
    warn "the running Caddy was NOT replaced (see the message further up); it was not touched and keeps serving https://$GITLAB_DOMAIN as before."
  elif (( caddy_running )); then
    warn "'docker compose up' for Caddy failed (see the message further up). A Caddy container is running, but it is not known to serve https://$GITLAB_DOMAIN."
  else
    warn "Caddy could NOT be started (see the message further up): https://$GITLAB_DOMAIN is not served."
  fi
  echo "         Everything else was done, including the timers. Fix the cause, then run: sudo ./install.sh" >&2
  echo "         Check: sudo docker compose ps; sudo docker compose logs caddy" >&2
  exit 1
fi
