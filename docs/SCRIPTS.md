# The scripts, step by step

This document walks through every shell script in this directory in the order in which it runs: `install.sh`, `upgrade.sh`, `backup.sh`, `restore.sh`, `notify.sh` and the library `lib.sh` that the first four load. For each script it lists the options, the settings it reads, the steps, the files it touches and what happens when a step fails.

It describes what the code does. For how to use the scripts (which command for which situation), read the [README](../README.md).

- [What the four main scripts have in common](#what-the-four-main-scripts-have-in-common)
- [install.sh](#installsh)
- [upgrade.sh](#upgradesh)
- [backup.sh](#backupsh)
- [restore.sh](#restoresh)
- [notify.sh](#notifysh)
- [lib.sh](#libsh)

Names used below: `GITLAB_HOME`, `BACKUP_DIR` and the other capitalised names are settings from `.env`. "The install directory" is the directory that holds the scripts. "Web and jobs" are the two GitLab services `puma` and `sidekiq` inside the GitLab container.

## What the four main scripts have in common

`install.sh`, `upgrade.sh`, `backup.sh` and `restore.sh` all begin the same way. (`notify.sh` is different on purpose; see [notify.sh](#notifysh).)

1. `set -euo pipefail`: a command that fails, an unset variable or a failing part of a pipeline ends the script.
2. `cd` to the directory of the script itself (`readlink -f "$0"`, so it also works through a symlink). Every relative path (`.env`, `docker-compose.yml`, `./notify.sh`) is relative to the install directory from here on.
3. `. ./lib.sh`. Loading the library sets the exit and signal handling described under [lib.sh](#when-libsh-is-sourced).
4. The options are read. `-h` or `--help` prints the comment block at the top of the script and exits 0; this works without root.
5. `require_root`: not root means `ERROR: run as root (sudo ...)`, exit 1.
6. `load_env` reads `.env` (see [load_env](#env)). Before it reads the file it checks that the install directory, every directory above it, and in it the scripts, `docker-compose.yml`, `Caddyfile` and `.env` belong to root and are not writable by group or others, and stops with the fixing command otherwise.
7. `take_lock` takes the lock `/run/gitlab-maint.lock`, so only one of these scripts works at a time. Without `--scheduled` a script does not wait: if the lock is held it stops with `another GitLab maintenance task (install/upgrade/backup/restore) is running`. `backup.sh --scheduled` and `upgrade.sh --scheduled` wait up to 7200 seconds (2 hours) first.

The exact order of steps 4 to 7 differs a little per script and is given in each section.

### Exit status and messages

| Status | Meaning |
|---|---|
| 0 | The script finished (or printed its help, or had nothing to do) |
| 1 | `die`: a line `ERROR: ...` on stderr says why. Also a question answered with anything but `y` or `Y` |
| 2 | An unknown option |
| another status | A command failed outside a test (`set -e`): the script ends with the status of that command, usually without an `ERROR:` line of its own. `restore.sh` turns such a 10 into 1 |
| 10 | Only `restore.sh`: restored and verified, but Caddy could not be started |
| 129, 130, 143 | The script got SIGHUP, SIGINT (Ctrl-C) or SIGTERM. The exit hooks still run |

`log` prints `[date time] ==> text` on stdout, `skip` prints `    [skip] text` on stdout, `warn` prints `WARNING: text` on stderr and goes on, `die` prints `ERROR: text` on stderr and exits 1.

A script that ends while exit hooks are registered runs them first, whatever ends it (an error, a failed check, a signal): they are cleanups that a step registered with `on_exit` and that no later step removed. Each section names its hooks. SIGKILL and a power loss cannot be caught; the state files below and the cleanup at the start of the next run cover those.

### State files

All are in `GITLAB_HOME`. Their paths are set by `load_env`.

| File | Written by | Meaning |
|---|---|---|
| `.upgrade-in-progress` | `upgrade.sh` | A hop started and was not verified. `preflight` stops `upgrade.sh` and `install.sh` (not `install.sh --restore`) at it, and `backup.sh --migrate` stops at it; other backups are not stopped by it (the daily bundle is labelled `unverified`) |
| `.restore-in-progress` | `restore.sh` | A restore started and was not verified. `preflight` stops `install.sh` (not `install.sh --restore`), `backup.sh` and `upgrade.sh` at it |
| `.frozen-for-migration` | `backup.sh --migrate` (not with `--keep-running`) | The final snapshot for a move was taken. `preflight` stops `install.sh` (not `install.sh --restore`) at it, and `backup.sh` and `upgrade.sh` without `--scheduled`. `backup.sh --scheduled` and `upgrade.sh --scheduled` exit 0 without backing up or upgrading; they send an alert if the GitLab container is running all the same |
| `.upgrade-hold` | `restore.sh` adds lines; `upgrade.sh` removes the line of a version it has installed and verified | One line per version that was rolled back: `<version> <UTC time> <reason>`. `upgrade.sh --scheduled` does not install such a version; `upgrade.sh` by hand asks first, and refuses with `--yes` |
| `maintenance-logs/` | `backup.sh` and `upgrade.sh` (the `backup-*.log` files, through `create_bundle`), `upgrade.sh` (`upgrade-*.log`), `restore.sh` (`restore-*`). `install.sh` writes nothing there | Output of the checks the scripts run. `create_bundle` and `restore.sh` set the directory to mode 700 |

`preflight` checks the three markers in this order: `.restore-in-progress`, `.frozen-for-migration`, `.upgrade-in-progress`; the first one found is the one the script stops at. `backup.sh --scheduled` and `upgrade.sh --scheduled` look for `.frozen-for-migration` before they call `preflight`, so on a frozen instance they exit 0 whatever other markers exist.

`install.sh --restore` does not run `preflight`: it hands over to `restore.sh`, which calls only `check_mounts` of the `check_*` guards. `restore.sh` refuses to replace existing data or config without `--force` (and prints the ways out of an unfinished restore if `.restore-in-progress` exists); with `--force`, or if `GITLAB_HOME/data` and `GITLAB_HOME/config` are both empty or missing, it goes on whichever of these files exist, replaces `.restore-in-progress` with its own, and sets the other two markers aside once the bundle is loaded (step 21 of [restore.sh](#restoresh)).

## install.sh

Sets up a server: packages, Docker, the GitLab and Caddy containers, the two timers. It is also the command that is run again later: after a change, after a state file was removed, or to see what state the instance is in.

### Options

| Option | Effect |
|---|---|
| (none) | Run on an existing installation. A running GitLab container is not recreated or restarted, unless it is the leftover of an unfinished restore (step 13c); web and jobs are started in it if they were stopped. Caddy is recreated only if Compose finds its service changed |
| `--fresh` | Allow starting GitLab when `GITLAB_HOME/data` is empty (a new, empty GitLab). Has no effect when the data carries a version: it is reused. Data that is not empty and has no `VERSION` file stops the script with or without it |
| `--redeploy` | Go through `docker compose up` for GitLab although it is running (Compose recreates the container if its configuration changed), and always recreate Caddy |
| `--restore <bundle>` | Restore this bundle with `restore.sh`, then install the timers. The bundle must be a directory |
| `--key-file <file>` | With `--restore`: the backup key for an encrypted bundle. The file must exist and not be empty |
| `--allow-unencrypted` | With `--restore`: accept a bundle that is not encrypted |
| `--keep-local-stack`, `--force`, `--yes` or `-y` | With `--restore`: passed on to `restore.sh` unchanged |
| `-h`, `--help` | Print the header comment, exit 0 |

The five restore options without `--restore` stop the script (`... only make sense together with --restore <bundle>`). `--fresh` and `--redeploy` are not rejected together with `--restore`: `--fresh` is then ignored, and `--redeploy` only makes the Caddy step recreate Caddy.

### Settings it uses

From `.env`: all of them (see [load_env](#env) for defaults and checks). Checked here in addition: `GITLAB_DOMAIN` must not be `sub.domain.com`, `ACME_EMAIL` must not be `admin@domain.com`, and `AUTO_PATCH` and `BACKUP_ENCRYPT` must not be empty. `PUBLIC_IP` is used only by the DNS check in this script.

### Steps

1. **Start.** `set -euo pipefail`, `cd` to the install directory, load `lib.sh`. The path of the install directory may only contain letters, digits, spaces and `. _ / @ + , -`, because it is written into systemd units; otherwise the script stops.
2. **Options** are read as in the table. Then: restore options without `--restore` stop the script, and so does a `--restore` argument that is not a directory (`bundle not found`).
3. **Root and Ubuntu.** `require_root`. `/etc/os-release` is sourced: an `ID` other than `ubuntu` stops the script; a `VERSION_ID` other than 22.04 or 24.04 is only a warning.
4. **No `.env` yet.**
   - With `--restore`: the install directory's ownership is checked, the bundle is verified (`verify_bundle`, with the key from `--key-file` or `/etc/gitlab-backup.key`), and the bundle's `.env` is written to `.env.from-bundle` (mode 600) and renamed to `.env`. For an encrypted bundle it is taken out of `stack.tar.gz.gpg`; for an unencrypted one it is copied from `stack/.env`, and only with `--allow-unencrypted`. The file is not executed. The script then prints `Copied .env from the bundle. Review it ..., then re-run the same command.` and exits 1.
   - Without `--restore`: `.env.example` is copied to `.env` (mode 600) and the script stops with `created .env from template — edit it, then re-run`.
5. **Read `.env`** (`load_env`) and make the four extra checks named above. Each stops the script.
6. **Lock** (`take_lock`, no waiting).
7. **Packages.** `ca-certificates`, `curl`, `jq`, `dnsutils`, `iproute2`, and `gnupg` if `BACKUP_ENCRYPT=yes`. Those already installed are skipped; the rest are installed with `apt-get install -y`. `apt-get update` runs before the first installation of a run, and once more before the next installation after step 9 or 11 has added Docker's apt source (`add_docker_repo` resets the flag). If nothing has to be installed, it does not run at all.
8. **Backup key**, only with `BACKUP_ENCRYPT=yes`:
   - `--key-file` was given and `BACKUP_KEY_FILE` does not exist: the file is installed there (owner root, mode 600).
   - else, no key, and the `--restore` bundle is encrypted: stop, asking for `--key-file <file>`.
   - else, no key: a new one is created (32 random bytes, base64, mode 600), a banner shows how to read it, and the script asks `Have you stored a copy of this key somewhere else?`. Any answer but `y` or `Y` stops the script; the key stays in place.
   - Then `require_backup_key` checks the key: gpg installed, file not empty, owned by root, not accessible by group or others.

   A `--key-file` is not installed when `BACKUP_KEY_FILE` already exists or when `BACKUP_ENCRYPT` is not `yes`; it is still passed on to `restore.sh`.
9. **Docker Engine.** If a `docker` command exists it is kept, whatever installed it. Otherwise Docker's apt source is added (key in `/etc/apt/keyrings/docker.asc`, list in `/etc/apt/sources.list.d/docker.list`; skipped if `docker.list` or `docker.sources` is already there) and `docker-ce`, `docker-ce-cli`, `containerd.io`, `docker-buildx-plugin` and `docker-compose-plugin` are installed.
10. **Docker daemon.** If `docker info` answers, the service is enabled for boot if it is not (errors ignored). Otherwise `systemctl enable --now docker` if there is a `docker.service`, or `snap start --enable docker` for the snap. If `docker info` still does not answer, the script stops.
11. **Docker Compose v2.** If `docker compose version` fails: with `docker-ce` installed the package `docker-compose-plugin` is installed (after Docker's apt source is added, if it is not there), with Ubuntu's `docker.io` the package `docker-compose-v2`; with neither the script stops and names the manual. It stops as well if `docker compose` still does not work afterwards.
12. **What runs here already.** The Compose project name is read (`gitlab` if it cannot be). The script notes whether the GitLab container of this stack is running. If a running container from an image `gitlab/gitlab-ce` or `gitlab/gitlab-ee` belongs to another Compose project (or none), the script stops and leaves it alone.
13. **One of three branches:**

    **a. `--restore`.** `prepare_host` (below), then `bash ./restore.sh <bundle> --called-by-install <restore options>`.
    - `restore.sh` ended with 0: go on.
    - It ended with 10 and `.restore-in-progress` is gone: go on; Caddy is tried once more in step 15.
    - Anything else: `ERROR: the restore did not complete ...`, no timers are installed or changed, and the script exits with the status of `restore.sh` (a 10 becomes 1).
    - In the two cases that go on, `.env` is read again, because `restore.sh` wrote the bundle's version into it.

    **b. The GitLab container is running, no `--redeploy`, and the container is not the leftover of an unfinished restore.** `preflight` (all guards, see [lib.sh](#guards)). The container is not recreated or restarted; `docker compose ps` is shown. Web and jobs are started in it, which does nothing if they run (a killed backup or upgrade may have left them stopped). No DNS or port check is made in this branch.

    **c. Everything else** (not running, `--redeploy`, or a leftover container):
    - `preflight`.
    - The version of the data is read from `GITLAB_HOME/data/gitlab-rails/VERSION`. If there is one, the data is reused. (A file that is there and holds no version has ended the script before this, in `preflight`, with the message of `data_version`.) If there is none but `data` is not empty, the script stops (`Refusing to start on unknown data`) and prints how to move a half-created installation away. If `data` is empty or missing and `--fresh` was not given, it stops with the three possibilities (`--fresh`, wrong `GITLAB_HOME` or unmounted disk, `--restore <bundle>`).
    - `prepare_host`.
    - If the container is the leftover of an unfinished restore (restart policy `no`, git over SSH on 127.0.0.1 only), it will be recreated (`--force-recreate`).
    - The image `gitlab/gitlab-ce:<GITLAB_VERSION>` is pulled if it is not on the machine (`pull_image`, which checks free space first); failure stops the script.
    - `docker compose up -d --no-deps gitlab`. If the container that was running before is still the running one, web and jobs are started in it.

    **`prepare_host`** does this: the DNS check; a port check; a note if `ufw` is active (it does not filter Docker's ports; no rule is added); `mkdir -p GITLAB_HOME/{config,logs,data,caddy/data,caddy/config}` and `chmod 755 GITLAB_HOME`.
    - *DNS check.* The A records of `GITLAB_DOMAIN` (`dig`) are compared with `PUBLIC_IP` if that is set (commas or spaces between several), otherwise with the IPv4 addresses on the local interfaces plus the outbound address reported by `https://api.ipify.org`. A `PUBLIC_IP` that is set and holds no IPv4 address stops the script. No A record at all stops the script. If the name has AAAA records and none of them is on a local interface, that is a warning. If at least one A record is among the expected addresses, the check passes. If none is, the addresses are printed and the script asks `Continue anyway? [y/N]`; anything but `y` or `Y`, or no input, ends it with exit 1 and no further message.
    - *Port check.* Only if `docker compose ps -q` prints nothing. It is called without `-a`, so stopped containers of this stack are not listed: the check runs when no container of the stack is running. If something then listens on TCP port 80, 443 or `GITLAB_SSH_PORT`, the script stops and shows what.
14. **Wait for GitLab**: `wait_healthy 30`, up to 30 minutes. If it does not get healthy, the reason and (if there is a container) its last 40 log lines are printed and the script stops (`GitLab is not healthy`). Then `confirm_pinned_version`: the container and the data must both be of the version pinned in `.env`, or the script stops (a container whose version cannot be read is only a warning if the data matches).
15. **Caddy**: `recreate_caddy`, with `apply` (always recreate) under `--redeploy`. It runs in a subshell and its status is only remembered, so the timers are installed whatever happens to Caddy. See [recreate_caddy](#caddy) for the steps and the statuses 0, 1, 3 and 4.
16. **Timers.** Written on every run that gets this far:
    - For each of `gitlab-backup.timer` and `gitlab-patch-upgrade.timer`: the timer counts as new if its unit file is missing or empty, or if `/etc/systemd/system/.<timer>.first-enable` exists. For a new timer that hidden file is created now, before the unit.
    - `/etc/systemd/system/gitlab-maint-alert@.service`: runs `notify.sh --unit %i`.
    - `gitlab-backup.service` and `.timer`: `backup.sh --scheduled`, `OnCalendar=*-*-* 02:15:00`, `Persistent=true`, `TimeoutStartSec=12h`.
    - `gitlab-patch-upgrade.service` and `.timer`: `upgrade.sh --scheduled`, `OnCalendar=Sun *-*-* 03:30:00`, `Persistent=false`, `TimeoutStartSec=24h`.
    - Both services are `Type=oneshot`, run in the install directory, have `OnFailure=gitlab-maint-alert@%n.service`, and `After=` and `Wants=` the Docker unit if systemd has one (`docker.service` or `snap.docker.dockerd.service`). Both timers have `RandomizedDelaySec=30m`.
    - `systemctl daemon-reload`. A new timer is enabled and started (`systemctl enable --now`) and its `.first-enable` file removed. A timer that is not new is restarted if it is enabled, and otherwise left disabled with a warning.
    - A line says what `AUTO_PATCH` means for the weekly job, and a warning is printed if `ALERT_URL` is empty.
17. **Summary.** The address (worded after the result of the Caddy step), the SSH clone URL, where the bundles go and whether they are encrypted, and whether the backup timer is enabled. After `--restore`: `Accounts and passwords are those of the restored instance.` After the first start of a new installation: the initial `root` password, read from `/etc/gitlab/initial_root_password` in the container, if it can be read.
18. **Exit status**, from the Caddy step:

    | Caddy step | Exit |
    |---|---|
    | 0: Caddy runs and HTTPS answers | 0 |
    | 3: Caddy runs, HTTPS does not answer on this server | warning; 1, but 0 with `--restore` |
    | 1 or 4: Caddy was not replaced, or could not be started | warning; 1 in every mode |

### Files it touches

- `.env` (created from `.env.example` or from the bundle; `.env.from-bundle` for a moment). Never changed once it exists, except through `restore.sh` in the `--restore` branch.
- `BACKUP_KEY_FILE` (created or installed, with `BACKUP_ENCRYPT=yes`, if it does not exist).
- Packages, `/etc/apt/keyrings/docker.asc`, `/etc/apt/sources.list.d/docker.list`, the Docker service.
- `GITLAB_HOME` and its directories `config`, `logs`, `data`, `caddy/data`, `caddy/config`.
- Five unit files in `/etc/systemd/system` and the two `.first-enable` files, as in step 16.
- `/run/gitlab-maint.lock`.
- Docker: the GitLab and Caddy images, the two containers.
- With `--restore`, everything `restore.sh` touches.

### If something fails

- A stop before step 13 has not touched the GitLab and Caddy containers or the timers. What was installed up to then (packages, Docker, the key, `.env`) stays; the script can be run again.
- Apart from `--restore`, `install.sh` has no step that only stops a container. `docker compose up` may replace one: the GitLab container in step 13c (if its configuration changed, or always if it is the leftover of an unfinished restore) and Caddy in step 15. If a guard in `preflight` refuses (unfinished restore or upgrade, frozen instance, wrong data directory, version of `.env`, data or container not matching), the message says what to do, and this run has started or changed no container.
- If GitLab does not get healthy (step 14), the script stops there. It does not stop or remove the GitLab container, which may be running, restarting, exited or missing at that point (`wait_healthy` gives up early for the last three). `install.sh`'s own Caddy step (15) and the timers (16) are not reached. (With `--restore`, `restore.sh` has already run its Caddy step by then.)
- A Caddy failure does not stop the timers from being installed; it decides the exit status (step 18).
- `install.sh` registers no exit hooks. (`restore.sh`, which it starts with `--restore`, is a process of its own with its own hooks.)

## upgrade.sh

Upgrades GitLab along GitLab's required upgrade path, one hop at a time, with a verified backup bundle before each hop.

### Options

| Option | Effect |
|---|---|
| (none) | Upgrade to the newest release, through every required stop |
| `--patch-only` | Only go to the newest patch release of the current minor version |
| `--one-hop` | Do one hop, then stop |
| `--dry-run` | Print the planned path and exit 0 (steps 1 to 11, without the cleanup of step 4). It still needs root, the lock, passing guards, GitLab data and the release list |
| `--yes`, `-y` | Do not ask `Proceed?` |
| `--scheduled` | What the weekly timer runs. Sets `--patch-only` and `--yes`, waits up to 2 hours for the lock, and applies a patch only if `AUTO_PATCH=yes` |
| `--skip-backup` | No longer exists: stops with `--skip-backup was removed` |
| `-h`, `--help` | Print the header comment, exit 0 |

### Settings it uses

`AUTO_PATCH` (only with `--scheduled`), `GITLAB_VERSION` (rewritten at each hop), `GITLAB_HOME`, and through the bundle `BACKUP_DIR`, `BACKUP_KEEP`, `BACKUP_ENCRYPT`, `BACKUP_KEY_FILE` and `GITLAB_DOMAIN`. `load_env` checks all settings in every run.

### Steps

1. **Start**, options, `require_root`. The commands `jq`, `curl`, `flock` and `sha256sum` must exist. `load_env`. `take_lock` (2 hours of waiting with `--scheduled`, none otherwise).
2. **Frozen instance, `--scheduled` only.** If `.frozen-for-migration` exists the run logs that nothing is upgraded here any more, sends an alert if the GitLab container is running all the same, and exits 0.
3. **Guards.** `preflight` (unfinished restore, frozen instance, unresolved upgrade, data directory, versions), then `check_container_in_service` (the container must not be the leftover of an unfinished restore).
4. **Cleanup after a killed run**, not with `--dry-run`: unfinished bundles (`BACKUP_DIR/gitlab-*.partial`) and leftover archives in `GITLAB_HOME/data/backups` are removed, and web and jobs are started. This is done before any of the early exits below.
5. **Current version**: the version of the data. No data stops the script (`nothing to upgrade`).
6. **Release list.** All tags `X.Y.Z-ce.0` of `gitlab/gitlab-ce` are fetched from Docker Hub (a list of 100 pages or more counts as a failed fetch). A failed fetch or an empty list stops the script. If the current version is not in the list, that is a warning.
7. **Required stops**, not with `--patch-only`: `config/upgrade_path.yml` is fetched from gitlab.com. The script stops if it cannot be fetched, if it yields fewer than 5 stops, or if a stop that GitLab's rule requires (X.2, X.5, X.8, X.11 of major 18 or later) lies after the current minor version and before the minor version of the newest release (neither of the two itself) and is not in the list.
8. **Plan.** The next version after version V is:
   - with `--patch-only`: the newest patch of V's minor version;
   - otherwise: the newest patch of V's minor version if that is newer than V; else the newest patch of the first required stop in the list that is a later minor version than V's and not beyond the newest release (the script stops if Docker Hub has no release of that stop); else the newest release.

   This is repeated from the current version until nothing newer comes out; with `--one-hop` only the first hop is kept.
9. **Out-of-maintenance note**, with `--patch-only`: if three or more newer minor versions exist, a warning says this minor no longer gets security fixes (with `--scheduled` it is also sent as an alert). With one or two, a note is printed.
10. **Nothing to do**: `GitLab <version> is up to date`, exit 0.
11. **The path is printed.** `--dry-run` exits 0 here.
12. **Versions on hold.** For each version of the plan that is in `.upgrade-hold`: with `--scheduled` an alert is sent and the run exits 0; with `--yes` the script stops (`Not retrying with --yes`); otherwise it asks `Try <version> again?`, and anything but `y` or `Y` exits 1.
13. **`AUTO_PATCH`**, `--scheduled` only: if it is not `yes`, an alert says which patch is available and that it was not applied; exit 0.
14. **Confirmation**, unless `--yes`: `Proceed?`; anything but `y` or `Y` exits 1.
15. **Health.** `wait_healthy 15` (up to 15 minutes); not healthy stops the script. `confirm_pinned_version`.
16. **For each hop** from the current version to the target:
    1. `wait_migrations`: wait until no batched background migration is unfinished, checking every 60 seconds for up to 6 hours. A failed migration, 10 failed status reads in a row, or the 6 hours running out stops the script.
    2. Pull `gitlab/gitlab-ce:<target>-ce.0` if it is not on the machine. Failure stops the script; this hop has changed nothing yet.
    3. `create_bundle pre-upgrade yes`: a verified bundle with web and jobs stopped (see [create_bundle](#bundles)). They stay stopped.
    4. The exit hook `hop` is registered, and the `services` hook of `create_bundle` is removed. The row counts, their table names and the `gitlab:check` and `gitlab:doctor:secrets` results are read from the bundle's `MANIFEST` as the baseline (a result that is not a number counts as 0).
    5. `.upgrade-in-progress` is written: `from=`, `to=`, `bundle=`, `started=`.
    6. `GITLAB_VERSION` in `.env` is set to the target (`set_env_version`).
    7. `docker compose up -d --no-deps gitlab`: Compose replaces the container with one of the new image. `new_container=started` is appended to the marker.
    8. `wait_healthy 60`: up to 60 minutes.
    9. The version the running GitLab reports and the version of the data must both be the target, and the version of the container's image must be the target or unreadable.
    10. `gitlab-rake db:abort_if_pending_migrations` must succeed (output in `maintenance-logs/upgrade-pending-migrations.log`).
    11. The row counts are read again: no table may have fewer rows than the bundle recorded.
    12. `gitlab:doctor:secrets` and `gitlab:check` are run again (logs `upgrade-doctor-secrets.log`, `upgrade-gitlab-check.log`): neither may report more problems than the baseline, and a task that cannot be run fails the hop.
    13. Success: the marker is removed, the hook removed, the target's line removed from `.upgrade-hold`, and the image of the version just left deleted (`docker image rm`, errors ignored).
17. **End.** `pre-upgrade` bundles beyond the newest `BACKUP_KEEP` are deleted, never one made by this run. `docker image prune -f` removes dangling images. `Done. GitLab <version>`.

### Files it touches

- `.env`: the `GITLAB_VERSION` line (through a temporary `.env.<random>` that replaces it in one step).
- `GITLAB_HOME/.upgrade-in-progress` (written, appended to, removed) and `GITLAB_HOME/.upgrade-hold` (a line removed after a successful hop).
- One bundle per hop in `BACKUP_DIR`, and what `create_bundle` writes on the way.
- Deleted: unfinished bundles and leftover archives of a killed run (step 4), old automatic bundles if `create_bundle` has to make room, and `pre-upgrade` bundles beyond `BACKUP_KEEP` (step 17).
- `GITLAB_HOME/maintenance-logs/upgrade-*.log` and the `backup-*.log` files of `create_bundle`.
- `/run/gitlab-maint.lock`; Docker images (pulled, the old one removed, dangling ones pruned); the GitLab container (replaced).
- It reads from `hub.docker.com` and `gitlab.com`.

### If something fails

There is no automatic rollback. The script never starts the old image again and never stops the new container.

- **Before the bundle of a hop exists** (steps 1 to 16.2, and inside `create_bundle`): this hop has not changed the version, the container or `.env`. (`create_bundle` may have deleted old automatic bundles to make room.) If `create_bundle` had registered its `services` hook, which it does just before it stops web and jobs, the hook starts them again and says whether a bundle was written; its `bundle` hook removes the unfinished bundle and archive.
- **Between the bundle and `docker compose up`** (16.4 to 16.6): the `hop` hook starts web and jobs again in the old container and says so. If the marker was not yet written: `the hop ... did not start and nothing was changed`, and the bundle is kept. If it was written, it stays, and the hook prints the ways out.
- **After `docker compose up`** (16.7 to 16.12): a failed check stops the script with `ERROR:`, the reason, `GitLab <target> was not stopped or rolled back by this script, and <marker> stays`, the ways out for the state at that moment (`explain_failed_upgrade`) and the path of the pre-upgrade bundle. If the run ends for another reason (a signal, a failing command), the `hop` hook prints the same information; it starts web and jobs only if the container that ran before is still the running one.
- While `.upgrade-in-progress` exists, `upgrade.sh` and `install.sh` (except `install.sh --restore`, which runs no `preflight`) stop at it and print the ways out; `backup.sh --migrate` stops too; `backup.sh --scheduled` continues with the label `unverified` and `backup.sh` without options with the label `manual`, unless `.env` pins another version than the data carries (see step 4 of [backup.sh](#backupsh)).
- `upgrade.sh` itself sends alerts only in steps 2, 9, 12 and 13, and only with `--scheduled`. A failed run of the weekly timer is reported by systemd's `OnFailure=` unit, which runs `notify.sh --unit`; a failed run by hand is reported only on the terminal.

## backup.sh

Writes one verified backup bundle to `BACKUP_DIR`.

### Options

| Option | Effect |
|---|---|
| (none) | Online backup, GitLab keeps serving. Label `manual`; never deleted by the scripts |
| `--scheduled` | What the daily timer runs. Label `scheduled`, or `unverified` while an upgrade is unresolved. Waits up to 2 hours for the lock. Old bundles of its label are pruned afterwards |
| `--migrate` | Final snapshot for a move: web and jobs are stopped for the dump, then the GitLab container is stopped and the instance frozen. Label `migration`; never deleted by the scripts |
| `--keep-running` | With `--migrate`: start web and jobs again after the dump; no freeze |
| `-h`, `--help` | Print the header comment, exit 0 |

`--migrate` with `--scheduled`, and `--keep-running` without `--migrate`, stop the script.

### Settings it uses

`BACKUP_DIR` (default `GITLAB_HOME/bundles`), `BACKUP_KEEP` (default 5), `BACKUP_ENCRYPT`, `BACKUP_KEY_FILE`, `GITLAB_HOME`, and `GITLAB_DOMAIN` (recorded in the bundle and printed in the migration instructions).

### Steps

1. **Start**, options and the two checks on their combination, `require_root`, `load_env`, `take_lock` (2 hours of waiting with `--scheduled`, none otherwise).
2. **Frozen instance, `--scheduled` only.** If `.frozen-for-migration` exists: a log line says no backup is made here any more, an alert is sent if the GitLab container is running all the same, exit 0.
3. **Unresolved upgrade.** If `.upgrade-in-progress` exists:
   - `--migrate`: the script stops. It reports an unfinished restore or a freeze first if there is one, otherwise the unresolved upgrade and its ways out.
   - `--scheduled`: a warning; the label becomes `unverified`.
   - by hand: a warning; the label stays `manual`.

   In the last two cases the bundle's `MANIFEST` records the upgrade (`unresolved_upgrade=`).
4. **Guards.** `preflight allow-failed-upgrade` (all guards except the one for an unresolved upgrade), `check_container_in_service`, and there must be GitLab data (`nothing to back up` otherwise). One of these guards can still stop a backup while an upgrade is unresolved: if `.env` pins another version than the data carries, `check_version_matches_data` stops with `Nothing is backed up in this state`.
5. **Cleanup after a killed run**: unfinished bundles and leftover archives are removed; web and jobs are started.
6. **Health.** `wait_healthy 15` (up to 15 minutes). Not healthy stops the script: `not backing up a broken instance`. `confirm_pinned_version`.
7. **The bundle**: `create_bundle <label> <yes with --migrate, otherwise no>`. All steps are under [create_bundle](#bundles). In short: free space is checked (the oldest automatic bundles may be deleted to make room); `gitlab:check` and `gitlab:doctor:secrets` are recorded; with `--migrate` web and jobs are stopped and the artifacts, LFS and uploads checks recorded; `gitlab-backup create` runs; the archive is verified member by member; the archive, `GITLAB_HOME/config` and the stack files (`.env`, `docker-compose.yml`, `Caddyfile`) are stored, encrypted with `BACKUP_ENCRYPT=yes`; `MANIFEST` and `SHA256SUMS` are written; the directory gets its final name `BACKUP_DIR/gitlab-<UTC time>-<version>-<label>`.
8. **After a `--migrate` bundle:**
   - with `--keep-running`: web and jobs are started again, with the warning that later changes are not in the bundle.
   - otherwise: `.frozen-for-migration` is written (`frozen=<UTC time>`, `bundle=<path>`), the GitLab container is stopped (`docker compose stop gitlab`), and the next steps of the move are printed: copy the bundle, `install.sh --restore` on the new server with `--key-file <key file>` or `--allow-unencrypted`, move DNS, and how to abandon the move.
9. **Retention.** For the labels `scheduled` and `unverified` only: bundles of that label beyond the newest `BACKUP_KEEP` are deleted. The bundle just made is never deleted.
10. **End.** `Bundle: <path>` and a reminder to copy it off the server.

### Files it touches

- The new bundle in `BACKUP_DIR` (first as `<name>.partial`), mode 700 for `BACKUP_DIR` and `GITLAB_HOME/maintenance-logs`, no access for group or others inside the bundle.
- `GITLAB_HOME/data/backups/<id>_gitlab_backup.tar` while the bundle is made; it is moved into the bundle or deleted after encryption.
- `GITLAB_HOME/maintenance-logs/backup-gitlab-check.log`, `backup-doctor-secrets.log`, and with `--migrate` `backup-artifacts-check.log`, `backup-lfs-check.log`, `backup-uploads-check.log`.
- `GITLAB_HOME/.frozen-for-migration` (`--migrate` without `--keep-running`).
- Older bundles: deleted by retention (step 9) or to make room (step 7). Unfinished bundles and leftover archives of a killed run: deleted in step 5 and at the start of step 7.
- `/run/gitlab-maint.lock`. It reads `.env`, `docker-compose.yml`, `Caddyfile` and `GITLAB_HOME/config`.

### If something fails

- A directory under the final name is always a complete, verified bundle; an unfinished one is named `<name>.partial`. From just before `<name>.partial` is created until it has been renamed, the hook `bundle` is registered: any early end deletes `<name>.partial` and the archive in `data/backups`. After a SIGKILL no hook runs; the cleanup at the start of the next run of `backup.sh` (step 5) or `upgrade.sh` (its step 4, not with `--dry-run`) removes them.
- With `--migrate`, the hook `services` is registered just before web and jobs are stopped and removed in step 8: an early end in between starts them again and says whether the bundle had been written.
- Stopping the container for the freeze comes after the marker is written. If the run ends between the two (or `docker compose stop` fails), the instance is marked frozen while its container still runs, with web and jobs still stopped in it (the `services` hook was removed just before); the scripts say so (`check_not_frozen`), and the timer runs send an alert.
- A failed run of the daily timer is reported by systemd's `OnFailure=` unit through `notify.sh --unit`. `backup.sh` itself sends an alert only in step 2.
- Retention (step 9) runs only after a new bundle succeeded. Making room in step 7 is different: it can delete old automatic bundles before the new one exists.

## restore.sh

Restores a bundle into `GITLAB_HOME`, verifies the result and only then puts GitLab back into service.

### Options

| Option | Effect |
|---|---|
| `<bundle-dir>` | Required. Exactly one |
| `--force` | Replace GitLab data or config that is already here. It is moved aside, not deleted |
| `--yes`, `-y` | Do not ask `Proceed?` |
| `--key-file <file>` | Use this key instead of `BACKUP_KEY_FILE`. For an encrypted bundle it must be owned by root and not accessible by group or others, like the key itself |
| `--allow-unencrypted` | Accept a bundle that is not encrypted |
| `--keep-local-stack` | Go on although `docker-compose.yml` or `Caddyfile` here differ from the bundle's |
| `--called-by-install` | Internal, set by `install.sh --restore`: do not print the warning about missing timers or a disabled backup timer at the end |
| `-h`, `--help` | Print the header comment, exit 0 |

### Settings it uses

`GITLAB_HOME`, `GITLAB_DOMAIN`, `GITLAB_SSH_PORT`, `BACKUP_KEY_FILE`, and `GITLAB_VERSION`, which it rewrites to the bundle's version; `load_env` checks all settings. It starts the GitLab container with two extra variables that `docker-compose.yml` understands: `GITLAB_RESTART_POLICY=no` and `GITLAB_SSH_PUBLISH=127.0.0.1:<GITLAB_SSH_PORT>` ("unverified" below).

### Steps

1. **Start.** `set -euo pipefail`, `cd`, load `lib.sh`. The exit handler of `lib.sh` is replaced by one that also turns a stray exit status 10 into 1: only the last step of this script may end with 10.
2. **Options.** No bundle stops the script with the usage line; a second bundle stops it too. An unknown option beginning with `-` exits 2.
3. `require_root`, `load_env`, the `--key-file` replaces `BACKUP_KEY_FILE` for this run, `take_lock` (no waiting; started by `install.sh` it uses the lock that `install.sh` holds), `check_mounts` (an existing GitLab container must not have its data mounted from another directory than `GITLAB_HOME/data`).
4. **Verify the bundle** (`verify_bundle`): it must be a complete bundle directory with `MANIFEST` and `SHA256SUMS`; an encrypted bundle must authenticate with the key; every file must match its checksum. An unencrypted bundle is refused without `--allow-unencrypted`.
5. **Read the `MANIFEST`**: version, backup id, row counts and their tables. A bundle made with web and jobs stopped (`quiesced=yes`) must later match the row counts exactly; any other bundle may not have fewer rows. A malformed `MANIFEST` stops the script, and so does a bundle that lies inside `GITLAB_HOME/data` or `GITLAB_HOME/config`.
6. **Domain.** If the bundle's domain differs from `GITLAB_DOMAIN`, a warning.
7. **Stack files.** The bundle's `docker-compose.yml` and `Caddyfile` are put into a temporary directory (for an encrypted bundle `stack.tar.gz.gpg` is decrypted and unpacked there) and compared with the ones in the install directory. A difference is printed as a diff, a file the bundle does not have as a line saying so. If there is either, the script stops there without `--keep-local-stack` and goes on with the files of this server with it. The bundle's files are never installed. The temporary directory is removed by the exit hook `stack`, registered here. An encrypted bundle without `stack.tar.gz.gpg`, or one whose stack archive cannot be read, stops the script.
8. **Existing data.** If `GITLAB_HOME/data` or `GITLAB_HOME/config` is not empty and `--force` was not given, the script stops: with the ways out of an unfinished restore if `.restore-in-progress` exists, otherwise with `already contains GitLab data/config ... Re-run with --force`.
9. **Free space**: four times the size of the archive plus 2 GiB must be free where `GITLAB_HOME` is.
10. **Summary and question.** What will be restored, from when and which host, and where to. If there is existing data: that it is moved to `GITLAB_HOME/{data,config}.pre-restore-<time>` and that everything written since the bundle was made will be missing. Also, where it applies: an unresolved upgrade that this restore replaces, a newer version that will be put on hold, and that a freeze ends. Then `Proceed?` unless `--yes`; anything but `y` or `Y` exits 1.
11. **Images.** `gitlab/gitlab-ce:<bundle version>-ce.0` and the Caddy image named in `docker-compose.yml` are pulled if they are not on the machine. Failure stops the script; no data, state file or container has changed yet.
12. **Marker.** `GITLAB_HOME/.restore-in-progress` is written (as `.restore-in-progress.new`, then renamed): `bundle=`, `bundle_version=`, `started=`, `previous_version=`, `retry=` (the command that runs this restore again), `old_data=`, `old_config=`, `stage=preparing`, and what an earlier attempt of the same restore recorded (`upgrade_marker=`, `frozen_marker=`, `hold=`). Every later change replaces the file in one step. The exit hook `restore` is registered.
13. **Stop** Caddy and GitLab (`docker compose stop caddy gitlab`, if the stack has containers). If old data is in place, its version is read again now and written to the marker (`previous_version=`), together with the newer version to hold, if any (`hold=`).
14. **Move the old data aside**: `data` and `config` go to `GITLAB_HOME/data.pre-restore-<time>` and `config.pre-restore-<time>`; the marker says `moving to ...` before each move and `moved to ...` after it. What an earlier unfinished attempt left is moved aside as well, without being recorded as the old data. Then `GITLAB_HOME/{data,logs,caddy/data,caddy/config}` are created.
15. **Restore `/etc/gitlab`**: `config.tar.gz` (decrypted if needed) is unpacked into `GITLAB_HOME`. `config/gitlab-secrets.json` must be there afterwards.
16. **Pin the version**: `GITLAB_VERSION` in `.env` is set to the bundle's version.
17. **Start an empty GitLab**, unverified: `docker compose up -d --no-deps --force-recreate gitlab`, `wait_healthy 30` (up to 30 minutes), `confirm_pinned_version`, and the data must report the bundle's version.
18. **Copy the archive** to `GITLAB_HOME/data/backups/` (decrypting it if needed), compare its SHA-256 with the bundle's, and give it to the `git` user in the container.
19. **Stop web and jobs** (`gitlab-ctl stop puma`, `gitlab-ctl stop sidekiq`).
20. **`gitlab-backup restore BACKUP=<id> force=yes`** in the container; its output goes to the terminal and to `maintenance-logs/restore-<time>.log`. A non-zero exit stops the script. After a zero exit the archive copy is deleted.
21. **State of the replaced instance.** If a newer version than the bundle's was replaced, it is added to `.upgrade-hold` (`rolled back to <version> with restore.sh`). `.upgrade-in-progress` and `.frozen-for-migration`, if present, are moved to `<file>.pre-restore-<time>`, recorded in the marker. The marker gets `stage=verifying`.
22. **Verify, part 1** (web and jobs still stopped). All checks run even if one fails:
    - the restore log has none of the failure markers (`scan_restore_log`);
    - row counts against the bundle (exact for a quiesced bundle, otherwise no table with fewer rows);
    - repository checksums, if the bundle has `repo-checksums.txt`: every project repository that had content at backup time has content now, and for a quiesced bundle the same checksum.

    Then `ANALYZE` is run in the database; its failure is only a warning.
23. **Restart GitLab on the restored data**, still unverified: `--force-recreate`, `wait_healthy 30`, `confirm_pinned_version`.
24. **Verify, part 2**: `gitlab:doctor:secrets` and `gitlab:check` may not report more problems than the bundle recorded. The `gitlab:artifacts:check`, `gitlab:lfs:check` and `gitlab:uploads:check` results may not be worse than recorded for a quiesced bundle; for an online bundle failing files are only a warning. A check that cannot be run fails the restore. Logs are in `maintenance-logs/restore-*.log`.
25. **Verdict.** If any check failed the script stops: `the restore finished but verification FAILED`. Otherwise the marker gets `stage=verified`.
26. **Into service**: the container is recreated without the two unverified variables (normal restart policy, public SSH port), `wait_healthy 30`, `confirm_pinned_version`.
27. **Caddy**: `recreate_caddy apply` in a subshell; its status is remembered. The `restore` hook is removed.
28. **Markers removed**: `.restore-in-progress` (and a leftover `.restore-in-progress.new`), `.upgrade-in-progress`, `.frozen-for-migration`, and the `.pre-restore-*` copies of the last two. The `data.pre-restore-*` and `config.pre-restore-*` directories are kept.
29. **Last messages**: the result, where the old data is kept, a note about runners and webhooks, a warning if a freeze has ended with this restore, and (not when started by `install.sh`) a warning if the timers are not installed or the backup timer is disabled.

### Exit status

| Status | Meaning |
|---|---|
| 0 | Restored, verified, GitLab in service, Caddy started. If HTTPS does not answer on this server yet (Caddy status 3), that is a warning |
| 10 | Restored, verified, GitLab in service, marker removed, but Caddy could not be started (Caddy status 1 or 4) |
| 1 | Not restored or not verified: a `die`, a declined `Proceed?`, or a stray status 10 |
| 2 | Unknown option. Also a command that failed with status 2 (`set -e`) |
| another status | Not restored or not verified: a command failed outside a test (`set -e`) and the script ended with its status |
| 129, 130, 143 | Ended by a signal |

### Files it touches

- `GITLAB_HOME/.restore-in-progress` (and `.new`), written and at the end removed.
- `GITLAB_HOME/data` and `config`: moved to `*.pre-restore-<time>`, then created anew from the bundle.
- `GITLAB_HOME/logs`, `caddy/data`, `caddy/config`: created if missing.
- `.env`: the `GITLAB_VERSION` line.
- `GITLAB_HOME/.upgrade-hold` (a line added), `.upgrade-in-progress` and `.frozen-for-migration` (set aside, then removed).
- `GITLAB_HOME/maintenance-logs/` (mode 700): `restore-<time>.log`, `restore-repo-checksums.txt`, `restore-doctor-secrets.log`, `restore-gitlab-check.log`, `restore-artifacts-check.log`, `restore-lfs-check.log`, `restore-uploads-check.log`.
- A temporary directory for the stack files (removed by the exit hook `stack`) and gpg's temporary directories.
- `/run/gitlab-maint.lock`; Docker images; the GitLab and Caddy containers.
- The bundle is only read.

### If something fails

- **Before the marker** (steps 1 to 11): no data, state file or container was changed. (Images may have been pulled in step 11.)
- **From the marker to the end of step 27**: the `restore` hook runs on any early end. It stops GitLab and Caddy (`docker compose stop gitlab caddy`, errors ignored), prints `RESTORE NOT COMPLETED`, and prints the ways out for the state the marker records (`explain_unfinished_restore`): run the restore again (the `retry=` command), accept the instance by hand where that is allowed, or go back to the old data with the printed `mv` commands. The marker stays and stops `install.sh` (without `--restore`), `backup.sh` and `upgrade.sh`, which print the same ways out.
- **After a SIGKILL or power loss** no hook runs: the marker is there, and a GitLab container may still be running: the one that was here before, if the run was killed before step 13; the unverified one, which Docker does not start again after a reboot, from step 17 until step 26 recreates it; the one for service after that.
- **Old data is never deleted**, only moved aside. The script deletes nothing but its own archive copy, its temporary directories and the state files in step 28.
- **Caddy fails** after a verified restore: the restore stands; exit 10, or 0 with a warning if only HTTPS does not answer.

## notify.sh

Reports a message to a person. It is run by the unit `gitlab-maint-alert@.service` when a timer job fails, and through `alert` in `lib.sh` by `upgrade.sh` (steps 2, 9, 12 and 13 there) and `backup.sh` (step 2 there). `install.sh` and `restore.sh` never call it.

It does not load `lib.sh`, does not check for root, does not take the lock and takes only `ALERT_URL` from `.env`, without parsing the rest, so it still works when `.env` is broken. It runs with `set -uo pipefail`, without `-e`: a failing step does not end it.

### Arguments

| Call | Message |
|---|---|
| `./notify.sh "<message>"` | All arguments, joined by spaces |
| `./notify.sh --unit <unit>` | `<unit> FAILED. Details: sudo journalctl -u <unit> -e` |
| `./notify.sh --test` | `test message from <install directory>/notify.sh` |
| `./notify.sh -h`, `--help` | Prints lines 2 to 14 of the script, exit 0 |

`--unit`, `--test` and `--help` are only recognised as the first argument. No argument at all (or an empty first argument) prints the usage line and exits 2; `--unit` without a unit name prints `--unit needs a unit name` and exits 2.

### Setting it uses

`ALERT_URL`: the last line of `.env` that begins with `ALERT_URL=`, without a trailing carriage return, ` # comment`, trailing spaces or one pair of quotes.

### Steps

1. `cd` to the install directory (exit 1 if that fails).
2. Read the arguments as in the table (help and wrong usage end here), build the message and put `[gitlab-maint] <host name>: ` in front of it.
3. Print it on stderr.
4. Write it to the journal: `logger -t gitlab-maint -p daemon.alert`.
5. Append it, with date and time, to `/var/log/gitlab-maint-alerts.log` (created with mode 600 if it does not exist).
6. Show it on logged-in terminals with `wall`; a failure is ignored.
7. Read `ALERT_URL`:
   - an `http://` or `https://` URL without spaces: the message is sent as the body of an HTTP POST with the header `Title: GitLab maintenance alert` (`curl`, 20 seconds per try, 2 retries). If that fails, a warning is printed.
   - something else: a warning that it is not an http(s) URL.
   - empty or absent: a line saying that nobody was notified.

### Exit status

| Status | Meaning |
|---|---|
| 0 | Written to the journal or to the log file, and, if `ALERT_URL` is set, delivered there |
| 1 | Neither the journal nor the log file could be written, or `ALERT_URL` is set and is not a URL or the POST failed. Also if the `cd` in step 1 fails |
| 2 | Wrong usage |

`--test` has no separate check: it sends a message the same way, so a status 0 with `ALERT_URL` set means the POST succeeded.

### Files it touches

`/var/log/gitlab-maint-alerts.log` (appended) and the journal. It reads `.env`.

## lib.sh

`lib.sh` is not run by itself. `install.sh`, `upgrade.sh`, `backup.sh` and `restore.sh` load it with `. ./lib.sh`. It expects `set -euo pipefail` and the install directory as current directory.

### When lib.sh is sourced

Loading it does the following and nothing else. It reads no file, writes no file and runs no Docker command.

1. Defines all functions below.
2. Creates the list of exit hooks (`EXIT_HOOKS`, empty) and sets `trap _run_exit_hooks EXIT`: when the script ends, for whatever reason, every registered hook runs (in no particular order, a failing hook does not stop the others) and the script's exit status is kept.
3. Sets the signal traps: SIGHUP exits with 129, SIGINT with 130, SIGTERM with 143. A kill therefore takes the normal exit path, and the hooks run.
4. Sets these values: `ENV_VARS` (the names of the settings read from `.env`), `LOCK_FILE=/run/gitlab-maint.lock`, `FINGERPRINT_FIELDS` (the tables whose rows are counted: `projects users namespaces issues merge_requests notes keys members lfs_objects uploads snippets`), `CADDY_IMAGE_KB=524288` (the space asked for before pulling Caddy, 512 MiB), `KEEP_BUNDLES` (empty; bundles this run must not delete).
5. Exports two small programs as environment variables for the archive check: `GL_ROWCOUNT_AWK` and `GL_MEMBER_CHECK`.

It does not set shell options and does not read `.env`; the latter happens when a script calls `load_env`.

### Options, files and failures

- **Options and settings.** `lib.sh` takes no options. Its settings are the `.env` settings in the table under [.env](#env); what each function takes as arguments is in the tables below.
- **Files its functions write.** `.env` (`set_env_version`); `/run/gitlab-maint.lock` (`take_lock`); `GITLAB_HOME/.upgrade-hold` (`hold_version`, `unhold_version`); `BACKUP_DIR` and `GITLAB_HOME/maintenance-logs` themselves (created, mode 700), the bundle in `BACKUP_DIR`, the archive in `GITLAB_HOME/data/backups` and the `backup-*.log` files in `GITLAB_HOME/maintenance-logs` (`create_bundle`; the three `*_failures` functions write the log their caller names); `GITLAB_HOME/caddy/data` and `caddy/config` (`recreate_caddy`, `migrate_caddy_volumes`); a temporary gpg home directory (`gpg_sym`). `alert` writes through `notify.sh`.
- **Files its functions delete.** Bundles (`make_room`, `prune_bundles`); unfinished bundles and leftover archives (`sweep_backup_leftovers`, `_bundle_cleanup`); inside `create_bundle`, its scratch directory `<name>.partial/.work` and, for an encrypted bundle, the plain archive in `GITLAB_HOME/data/backups` once the encrypted copy is checked; the temporary gpg home directory (`gpg_sym`); the temporary `.env.<random>` of `set_env_version` is renamed, not deleted.
- **The three markers** `.upgrade-in-progress`, `.restore-in-progress` and `.frozen-for-migration` are only read by `lib.sh`. They are written by `upgrade.sh`, `restore.sh` and `backup.sh --migrate`, and removed by `upgrade.sh` (its own, after a verified hop), by `restore.sh` (all three, after a verified restore) or by hand.
- **Failures.** A function that "dies" calls `die`: it prints `ERROR: ...` and ends the calling script with status 1 (the exit hooks then run). Inside a subshell, as for `recreate_caddy`, it ends only the subshell. Where a table gives a status instead, the function returns it and the caller decides. Because the callers run with `set -e`, a failing command inside a function also ends the script, unless the function was called in a test (`if`, `||`, `&&`).

### Functions

In the order of the file.

#### Messages, exit hooks, small helpers

| Function | What it does |
|---|---|
| `log`, `skip`, `warn`, `die` | Print a message (see [Exit status and messages](#exit-status-and-messages)). `die` exits 1 |
| `on_exit <name> <command>` | Registers a command to run when the script ends. A second call with the same name replaces the first |
| `off_exit <name>` | Removes it |
| `_run_exit_hooks` | Runs the registered commands; returns the status the script was ending with |
| `require_root` | Dies unless run as root |
| `q <string>` | Prints the string as one shell word (in single quotes if it has other than ordinary characters), for commands that are printed for you to paste |
| `alert <text>` | Runs `bash ./notify.sh "<text>"`; its failure is ignored |
| `confirm <question>` | Asks `<question> [y/N]`; true only for the answer `y` or `Y`. No input counts as no |
| `_root_only <path>` | True if the path belongs to root and is not writable by group or others |
| `check_install_dir` | Dies if one of `lib.sh`, `install.sh`, `backup.sh`, `restore.sh`, `upgrade.sh`, `notify.sh`, `docker-compose.yml`, `Caddyfile`, `.env` (those that exist), the install directory or any directory above it fails `_root_only`. The message lists them and the fixing commands |

#### .env

| Function | What it does |
|---|---|
| `parse_env <file>` | Reads the file line by line; it is never executed. Empty lines and `#` comments are skipped. Any other line must be `KEY=value`, or the script dies. A key beginning with `COMPOSE_` dies. Keys not in `ENV_VARS` are ignored. A value may be in one pair of double quotes (without `$`, backticks or backslashes inside) or single quotes, and may be followed by ` # comment`; an unquoted value containing a quote, `$`, backtick or backslash dies |
| `load_env` | Dies if there is no `.env`. Runs `check_install_dir`. Removes from the environment every name in `ENV_VARS`, `GITLAB_RESTART_POLICY`, `GITLAB_SSH_PUBLISH` and every `COMPOSE_*` variable, then `parse_env .env`. Checks and defaults are in the table below. Sets the paths of the [state files](#state-files) and exports `GITLAB_DOMAIN`, `ACME_EMAIL`, `GITLAB_VERSION`, `GITLAB_HOME`, `GITLAB_SSH_PORT`, `BACKUP_DIR` (and `TZ` if set) for Docker Compose. Also sets `PINNED_VERSION`, the version without `-ce.0` |
| `set_env_version <X.Y.Z>` | Writes `GITLAB_VERSION=<X.Y.Z>-ce.0` into `.env`: a copy `.env.<random>` with the line replaced (or added) gets the mode of `.env` and is renamed over it. Dies if the line is not there afterwards. Updates `GITLAB_VERSION` and `PINNED_VERSION` in the running script |

| Setting | Default | Check in `load_env` (dies otherwise) |
|---|---|---|
| `GITLAB_HOME` | none | Absolute path, not `/`. A trailing `/` is dropped |
| `GITLAB_VERSION` | none | Like `19.5.1-ce.0` |
| `GITLAB_DOMAIN` | none | Letters, digits, `.` and `-` only |
| `ACME_EMAIL` | none | `something@something`, no spaces |
| `GITLAB_SSH_PORT` | `2222` | Digits only |
| `TZ` | none | Not checked |
| `PUBLIC_IP` | empty | Not checked here (`install.sh` does) |
| `BACKUP_DIR` | `GITLAB_HOME/bundles` | Absolute path. A trailing `/` is dropped |
| `BACKUP_KEEP` | `5` | A number, 1 or more |
| `AUTO_PATCH` | empty | `yes`, `no` or empty (`install.sh` refuses empty) |
| `BACKUP_ENCRYPT` | empty | `yes`, `no` or empty (`install.sh` refuses empty) |
| `BACKUP_KEY_FILE` | `/etc/gitlab-backup.key` | Absolute path |
| `ALERT_URL` | empty | Empty, or an `http://` or `https://` URL without spaces |

#### Locking

| Function | What it does |
|---|---|
| `take_lock [seconds]` | Opens `/run/gitlab-maint.lock` on file descriptor 9, unless descriptor 9 already is that file (`restore.sh` started by `install.sh` inherits it), and locks it with `flock -w <seconds>`, 0 by default. Dies if the lock is not obtained |

<a id="guards"></a>
#### Guards

The `check_*` functions and `preflight` refuse to go on when GitLab could be started on the wrong data: each dies with a message that says what to do. The other functions in this table read state or print text for them.

| Function | What it does |
|---|---|
| `data_version` | Prints the version in `GITLAB_HOME/data/gitlab-rails/VERSION`. Prints nothing if the file does not exist. If it exists and holds no version: an error message and status 1 |
| `data_version_quiet` | The same without message or failure: empty when unreadable |
| `restore_cmd <bundle>` | Prints the command that restores that bundle here: `sudo ./restore.sh <bundle> --force`, with `--allow-unencrypted` if the bundle directory exists and has no `SHA256SUMS.gpg` |
| `_restored_since_hop` | True if a `data.pre-restore-<time>` directory is not older than the `started=` time in `.upgrade-in-progress` |
| `explain_failed_upgrade` | Prints the marker, what an unresolved hop means and the ways out, and says so if the pre-upgrade bundle is no longer there. Changes nothing. The ways out are chosen by the version of the data and the container: (1) the data carries the old version, a container is active and its version is not the old one (`unknown` included): wait and run `install.sh` again, stop the container and run `install.sh`, or roll back with the bundle. (2) The data carries the old version otherwise. If a restore moved data aside since the hop started (`_restored_since_hop`): keep the restored old version, with a line that puts the target on hold and the command that removes the marker, or restore the bundle again. If not: go on with the old version (the command removes the marker and runs `install.sh`; a line that puts the target on hold comes first if the hop had started the new version and the target is not on hold yet), or restore the bundle. In both, the command first sets the old version in `.env` if `.env` pins another. (3) Anything else (the data carries the target version, another one, or none that can be read): accept the new version by removing the marker and running `install.sh`, or roll back with the bundle |
| `check_no_failed_upgrade` | Dies with that text if `.upgrade-in-progress` exists |
| `check_not_frozen` | Dies if `.frozen-for-migration` exists; notes if the container is running all the same; prints how to end the freeze |
| `alert_if_frozen_but_running` | Sends an alert if the GitLab container is running; otherwise does nothing |
| `check_no_unfinished_restore` | Dies if `.restore-in-progress` exists, with the marker and the text of `explain_unfinished_restore` |
| `_restore_old <data\|config>` | From the marker and the disk: what became of the old data or config (`none`, `inplace`, `moved <dir>`, `gone <dir>`, `unknown`) |
| `_restore_aside <upgrade_marker\|frozen_marker>` | Prints where that state file was set aside to, if that file exists |
| `explain_unfinished_restore` | Prints the ways out of an unfinished restore, from the marker and the disk. Changes nothing. **First case:** neither the old data nor the old config was moved, at least one of the two is still in place, the marker is not unclear about either, and the stage is not `verifying` or `verified`. Then it prints two ways (put the instance back as it was by removing the marker and running `install.sh`, or run the restore again) and nothing else. **Otherwise, by stage:** `verified`: put the restored instance into service, or run the restore again. `verifying`: run the restore again, or accept the instance by hand. `preparing`: run the restore again only, with the warning not to remove the marker. Any other or missing stage: run the restore again, or accept the instance, only if the restore itself finished and you checked it. The command that accepts or puts into service removes the restore marker and any `.upgrade-in-progress` and `.frozen-for-migration` still in place, then runs `install.sh`; a line that puts the newer version of an unresolved upgrade on hold is put before it where that applies, and a note that this ends a freeze follows if the replaced instance was frozen for a move. **After that:** a note for each of data and config that the marker says was moved but is not there, or that the marker says nothing usable about; then, if the old data or config was moved aside and is there, the commands that go back to it (stop the containers, move the restored directories away, move the old ones and the set-aside state files back, set the old version in `.env` if it differs, remove the marker, run `install.sh`); or, if nothing was moved, nothing is in place and nothing is unclear, the line that there was no GitLab data before the restore |
| `hold_version <version> <reason>` | Appends `<version> <UTC time> <reason>` to `.upgrade-hold` unless the version is already there |
| `is_held <version>` | True if `.upgrade-hold` has a line for that version |
| `unhold_version <version>` | Removes its lines |
| `gitlab_cid`, `gitlab_running_cid` | The id of the GitLab container, or of the running one; empty if none. Never fail |
| `gl <command>` | Runs a command in the GitLab container (`docker compose exec -T gitlab`) |
| `gitlab_state` | Docker's state of the container (`running`, `restarting`, `exited`, ...); empty if none |
| `gitlab_active` | True if there is a container and its state is not `exited`, `created` or `dead` |
| `container_version` | The GitLab version of the image the container was created from: from the image tag; else the pinned version if the image id is that of the pinned image; else what the running container says; else `unknown`. Empty if there is no container |
| `container_is_unverified` | True if the container has restart policy `no` and a port bound to 127.0.0.1 (what `restore.sh` sets) and is not what Compose would create from the files now (its configuration hash differs or cannot be read) |
| `check_container_in_service` | Dies if `container_is_unverified` |
| `check_mounts` | Dies if the existing GitLab container has a mount at `/var/opt/gitlab` whose source is not `GITLAB_HOME/data`. Passes if there is no container, or the container has no such mount |
| `check_version_matches_data` | Passes if there is no data version or it equals the pinned one. Otherwise dies, with the first message that applies: `.upgrade-in-progress` exists; an active container is of a known version other than the data's; the pinned version is newer than the data's (upgrades go through `upgrade.sh`); the pinned version is older (no downgrades). A `VERSION` file that holds no version ends the script here with the message of `data_version` |
| `check_container_version` | Dies if an active container is of a known version other than the pinned one |
| `confirm_pinned_version` | After GitLab answered: dies unless container and data are both of the pinned version. If the container's version is `unknown` and the data matches, it warns and goes on |
| `preflight [allow-failed-upgrade]` | In this order: `check_no_unfinished_restore`, `check_not_frozen`, `check_no_failed_upgrade` (left out with the argument), `check_mounts`, `check_version_matches_data`, `check_container_version` |

#### Health

| Function | What it does |
|---|---|
| `gitlab_answers` | True if, in the container, `/opt/gitlab/etc/gitlab-healthcheck-rc` exists and `gitlab-healthcheck` succeeds |
| `wait_healthy [minutes]` | Looks every 10 seconds, for 30 minutes by default. 0: Docker says running and healthy, and `gitlab_answers`. 1: time ran out. 2: no container (or it cannot be inspected), the container exited or is dead, or Docker restarted it twice or more while waiting |
| `explain_unhealthy <status> [start]` | Prints on stderr why (no container, not running, restart loop, did not answer in time) and, if there is a container, its last 40 log lines. With `start`, the first two messages add that `sudo ./install.sh` starts GitLab |
| `explain_no_data <text>` | Prints `there is no GitLab data in GITLAB_HOME/data<text>` and the three possibilities (`install.sh --fresh`, wrong `GITLAB_HOME` or unmounted disk, `install.sh --restore <bundle>`) |
| `running_version` | The version the running container reports from the VERSION file of its image |

#### Background migrations

| Function | What it does |
|---|---|
| `migration_counts` | Prints two numbers from the table `batched_background_migrations`: unfinished (status 0, 1 or 5) and failed (status 4) |
| `wait_migrations` | Up to 360 rounds, 60 seconds apart. Dies if a migration failed, if the status could not be read 10 times in a row, or after the last round. Returns when none is unfinished |

#### Row counts

| Function | What it does |
|---|---|
| `data_fingerprint [tables]` | Prints the row count of each table (default `FINGERPRINT_FIELDS`), from one SQL query in the container. Status 1 if a name is not a plain table name, the query fails, or the answer is not one number per table |
| `fingerprint_min <a> <b>` | The lower count of each position |
| `compare_fingerprint <tables> <before> <after> <exact\|nodecrease>` | Prints the tables that differ (`exact`) or have fewer rows (both modes), or whose counts are unreadable; status 1 if any |

#### GitLab's own checks

These rake tasks do not exit non-zero when they find a problem, so their output is parsed. `gitlab_check_failures`, `secrets_failures` and `file_check_failures` save the output under `maintenance-logs/`, print the number of problems found and fail only if the task could not be run or its output is not what the task normally prints.

| Function | What it does |
|---|---|
| `plain` | Removes colour codes from its input |
| `gitlab_check_failures <log>` | Runs `gitlab-rake gitlab:check SANITIZE=true`; counts the lines with `Try fixing it:`, `Exception: `, `... FAIL` or `self-check failed` |
| `secrets_failures <log>` | Runs `gitlab-rake gitlab:doctor:secrets`; sums the `failures: <n>` values |
| `file_check_failures <artifacts\|lfs\|uploads> <log>` | Runs `gitlab-rake gitlab:<kind>:check`; sums the `Failures: <n>` values |
| `repo_checksums <file>` | Runs `gitlab-rake gitlab:git:checksum_projects`; writes the lines `<project id>,<checksum>` sorted by id |
| `compare_repo_checksums <expected> <actual> <exact\|online>` | Every project that had content in `<expected>` must have content in `<actual>` (listed, not blank, not all zeros, not an error). With `exact` the checksum must be equal as well; with `online` a different checksum is only counted and reported. Status 1 if any project fails |
| `repos_with_content <file>` | Number of projects in such a file whose repository has content |
| `scan_restore_log <log>` | Looks for failure markers in the output of `gitlab-backup restore`: `ERROR:`, `FATAL:` or `PANIC:` lines between `BEGIN ERRORS` and `END ERRORS`; `[FAILED]`; `gitaly-backup exit status`; `"level":"error"`; `rake aborted!` or `Not enough database permissions`; a missing closing line `Restore task is done.` Prints each finding; status 1 if any |

#### Disk space

| Function | What it does |
|---|---|
| `avail_kb`, `fs_of`, `size_kb`, `human`, `existing_dir` | Free KiB at a path; its filesystem; the size of paths in KiB; a KiB number as GiB; the nearest existing directory at or above a path |
| `need_space <path> <KiB> <what> [advice]` | Dies with `not enough free disk ...` if less is free |
| `make_room <path> <KiB> <label>` | Only if the path is on the filesystem of `BACKUP_DIR`: while less than that is free, deletes the oldest bundle among the `scheduled`, `unverified` and `pre-upgrade` ones, with a warning each time. The newest bundle of each of these labels and the bundles of this run are never deleted, nor are `manual` and `migration` bundles. If the label is `unverified` or an upgrade is unresolved, only `unverified` bundles are deleted. It returns when nothing is left to delete; `need_space` after it then decides |
| `pull_image <image> [KiB]` | Nothing if the image is on the machine. Otherwise `need_space` on Docker's data directory (4 GiB by default; if Docker does not name a directory that exists, a warning instead) and `docker pull`. Returns the status of the pull |

<a id="bundles"></a>
#### Backup bundles

A bundle is a directory `BACKUP_DIR/gitlab-<UTC time>-<version>-<label>`:

| File | Content |
|---|---|
| `<id>_gitlab_backup.tar` | The `gitlab-backup` archive. `<id>` is `<label>_<UTC time>_<version>` |
| `config.tar.gz` | `GITLAB_HOME/config` (`/etc/gitlab` in the container), with `gitlab-secrets.json` |
| `stack/` | `.env`, `docker-compose.yml`, `Caddyfile` |
| `repo-checksums.txt` | One line per project repository (absent if the checksum task could not be run) |
| `backup_information.yml` | Copy of the archive's own metadata |
| `MANIFEST` | `key=value` lines: version, id, label, time, host, domain, `quiesced`, row counts and their tables, repository counts, check results, the archive's SHA-256, `encrypted`, `unresolved_upgrade` |
| `SHA256SUMS` | Checksums of all other files (except `SHA256SUMS.gpg`) |

With `BACKUP_ENCRYPT=yes` the first three are `<id>_gitlab_backup.tar.gpg`, `config.tar.gz.gpg` and `stack.tar.gz.gpg`, and `SHA256SUMS.gpg` (the encrypted copy of `SHA256SUMS`) is added.

| Function | What it does |
|---|---|
| `start_web_and_jobs` | `gitlab-ctl start puma` and `gitlab-ctl start sidekiq` in the container; failures are ignored |
| `_quiesce_undo` | The exit hook `services`: warns whether the bundle had been written, then `start_web_and_jobs` |
| `verify_archive <tar> <version> <projects> <dir> <scratch>` | Dies on any defect of the archive: missing or unreadable; no `db/database.sql.gz`; no `backup_information.yml`, or one of another GitLab version; a damaged member. In one pass over the archive (through `GL_MEMBER_CHECK`) the database dump is decompressed and the rows of the counted tables are counted (`GL_ROWCOUNT_AWK`), every other `.gz` member is tested, every repository manifest read, and the pack checksum of every repository bundle recomputed. There must be at least as many repository manifests as projects, and a bundle for every manifest that says the repository is not empty. A manifest without a bundle path, or one without an `empty =` line whose bundle is not in the archive, is only a warning |
| `sweep_backup_leftovers` | Deletes `BACKUP_DIR/gitlab-*.partial` directories and, in `GITLAB_HOME/data/backups`, archives named `scheduled_*`, `unverified_*`, `manual_*`, `migration_*` or `pre-upgrade_*` ending in `_gitlab_backup.tar`. Prints each |
| `_bundle_cleanup` | The exit hook `bundle`: deletes the unfinished bundle directory and the archive |
| `countable_fields` | The tables of `FINGERPRINT_FIELDS` that can be counted now; warns for each that cannot |
| `create_bundle <label> [yes\|no]` | Makes a bundle; steps below. Sets `BUNDLE` to its path |
| `verify_bundle <dir>` | Dies unless the bundle is sound: a directory not ending in `.partial`, with `MANIFEST` and `SHA256SUMS` and a valid `backup_id`. With `SHA256SUMS.gpg` present: `require_backup_key`, and the decrypted file must equal `SHA256SUMS` (`cannot authenticate ...` otherwise). Without it: the `MANIFEST` must not say `encrypted=yes`. Then every file listed in `SHA256SUMS` must match its checksum, and `MANIFEST`, the archive and the config archive must exist and be listed there. Sets `BUNDLE_ENCRYPTED` to `yes` or `no` |
| `manifest_field <file> <key>`, `manifest_get <bundle> <key>` | The value of a `key=value` line, from any such file or from a bundle's `MANIFEST`. Empty if absent |

**`create_bundle`, step by step.** The second argument `yes` means "quiesced": web and jobs are stopped before the dump and are still stopped when the function returns.

1. Read the version of the data; die if there is none.
2. `BACKUP_ENCRYPT=yes`: `require_backup_key`. `no`: a line says the bundle is unencrypted. Empty: a warning; the bundle is written unencrypted.
3. Choose the name from the current UTC second (waiting a second if that name exists).
4. Create `BACKUP_DIR` and `maintenance-logs` (mode 700 each); `sweep_backup_leftovers`.
5. Free space. With D the size of `GITLAB_HOME/data` without `data/backups`: 1.5 × D + 2 GiB must be free where the data is. If `BACKUP_DIR` is on another filesystem, D + 1 GiB must be free there too; if it is on the same one and the bundle is encrypted, 2 × D + 2 GiB instead. `make_room` runs before each `need_space`.
6. Record `gitlab:check` and `gitlab:doctor:secrets` (logs `backup-gitlab-check.log`, `backup-doctor-secrets.log`). A task that cannot be run is recorded as `unknown`, with a warning; problems found are a warning too.
7. Quiesced only: register the hook `services`, then stop `puma` and `sidekiq`, then record `gitlab:artifacts:check`, `gitlab:lfs:check` and `gitlab:uploads:check` the same way. For an online bundle these three are recorded as `not-recorded`.
8. Register the hook `bundle`; create `<name>.partial` (mode 700).
9. Count the rows of the tables. If that fails, count only the tables that can be counted; die if none can.
10. Online only: take the repository checksums before the dump.
11. `gitlab-backup create STRATEGY=copy BACKUP=<id>` in the container; die if it fails.
12. Count the rows again and keep the lower number of each table.
13. Take the repository checksums into `repo-checksums.txt`. For an online bundle only projects that had content before the dump, or have none now, are kept. If the task cannot be run (for an online bundle: now or in step 10): a warning, and no such file.
14. `verify_archive`; compute the archive's SHA-256.
15. Decide the row counts to record: the count from the dump itself where the table was found there (for a quiesced bundle only if it equals the count of the database); otherwise the count of the database, with a note or a warning.
16. Die if `GITLAB_HOME/config/gitlab-secrets.json` is missing or empty.
17. Store the files. Encrypted: the archive is encrypted into the bundle, decrypted again and compared with its SHA-256, and the plain archive deleted; `config` and the stack files are archived and encrypted, and the config archive is checked for `gitlab-secrets.json`. Unencrypted: the archive is moved into the bundle and its SHA-256 compared; `config.tar.gz` is written and checked the same way; the stack files are copied to `stack/`.
18. Write `MANIFEST`, then `SHA256SUMS`, and for an encrypted bundle `SHA256SUMS.gpg`.
19. Remove access for group and others, rename `<name>.partial` to its final name, sync, remove the hook `bundle`, set `BUNDLE` and add the bundle to `KEEP_BUNDLES`.

The hook `services` is still registered on return of a quiesced bundle; the caller removes it once it has done what the services were stopped for.

#### Retention

| Function | What it does |
|---|---|
| `list_bundles <label>` | The complete bundles of that label in `BACKUP_DIR` (directories `gitlab-*-<label>` with a `MANIFEST`), newest first |
| `_unprotected` | Passes on the paths that are neither in `KEEP_BUNDLES` nor `BUNDLE` |
| `prune_bundles <label>...` | For each label, deletes the bundles after the newest `BACKUP_KEEP`, except the protected ones. The scripts call it only for `scheduled`, `unverified` and `pre-upgrade` |

#### Encryption

| Function | What it does |
|---|---|
| `require_backup_key` | Dies unless `gpg` is installed, `BACKUP_KEY_FILE` is not empty, belongs to root and gives no access to group or others |
| `gpg_sym <encrypt\|decrypt> <in> <out>` | Symmetric gpg (AES-256, no compression) with the content of `BACKUP_KEY_FILE` as passphrase. `-` stands for standard input or output. It uses a new, empty gpg home directory (`mktemp -d`) that is removed afterwards, and does not pass the lock on to gpg. Returns gpg's status |

#### Caddy

| Function | What it does |
|---|---|
| `caddy_image` | The image of the `caddy` service, read from `docker-compose.yml` |
| `compose_project` | The Compose project name; `gitlab` if it cannot be read |
| `migrate_caddy_volumes` | For installations made with an earlier version of the stack: if a named volume `<project>_caddy_data` or `<project>_caddy_config` exists and `GITLAB_HOME/caddy/data` (or `config`) is empty, its content is copied there with a container of the Caddy image. Dies if the copy fails. The volume is kept |
| `probe_https` | Asks `https://<GITLAB_DOMAIN>/users/sign_in` on 127.0.0.1 (so DNS does not matter), up to 12 times, 10 seconds apart. True on an HTTP status 2xx or 3xx with a valid certificate |
| `recreate_caddy [apply]` | Steps below |

**`recreate_caddy`, step by step:**

1. Create `GITLAB_HOME/caddy/data` and `caddy/config`.
2. Pull the Caddy image if it is not on the machine. If the pull fails: a warning, status 1. (Too little disk space dies, which is status 1 as well.)
3. `migrate_caddy_volumes`.
4. Validate the `Caddyfile` with a throw-away container of the Caddy image (`caddy validate`). Invalid: die, status 1.
5. `docker compose up -d --no-deps caddy`, with `--force-recreate` if the argument is `apply`. Without it, Compose replaces a running Caddy only if its service changed (image, environment, ports, mounts); a changed `Caddyfile` alone is not such a change. Failure: status 4.
6. `probe_https`. No answer: status 3.

| Status | Meaning |
|---|---|
| 0 | Caddy runs and HTTPS answers |
| 1 | Stopped before Caddy was touched; a Caddy that was running still runs, unchanged |
| 3 | Caddy was started, but HTTPS does not answer on this server |
| 4 | `docker compose up` for Caddy failed; it may or may not be running |

`install.sh` and `restore.sh` call it in a subshell, so that a `die` inside it ends only the subshell.
