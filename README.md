# GitLab CE behind Caddy (Docker, Ubuntu)

```
Internet ──443/80──► Caddy (Let's Encrypt, auto-renew) ──http──► GitLab CE (omnibus container)
         ──2222────────────────────────────────────────────────► GitLab sshd (git over SSH)
```

- **GitLab CE**, official `gitlab/gitlab-ce` image. Its version is **pinned** in `.env` (`19.5.1-ce.0` in `.env.example`). The `latest` tag is never used, and Compose never downloads a GitLab image by itself (`pull_policy: never`).
- **Caddy**, pinned to an exact release and digest in `docker-compose.yml`. It gets and renews the Let's Encrypt certificate, sends HTTP to HTTPS and adds HSTS. Nothing updates Caddy automatically.
- All data of GitLab and Caddy lives in `GITLAB_HOME` (default `/srv/gitlab`): GitLab config, data and logs, Caddy certificates, and with them the backup bundles (unless `BACKUP_DIR` is set), the maintenance logs and the scripts' state files. Outside `GITLAB_HOME` the scripts create or change only this:
  - `.env` in this directory. While `upgrade.sh` or `restore.sh` rewrites its version line there is also a `.env.<random>` next to it for a moment, and during the first run of `install.sh --restore` a `.env.from-bundle`;
  - the backup key `/etc/gitlab-backup.key` (or what `BACKUP_KEY_FILE` names), with `BACKUP_ENCRYPT=yes`;
  - the alert log `/var/log/gitlab-maint-alerts.log`;
  - the lock file `/run/gitlab-maint.lock` (empty; `/run` is cleared at every boot);
  - five unit files in `/etc/systemd/system` (`gitlab-backup.service` and `.timer`, `gitlab-patch-upgrade.service` and `.timer`, `gitlab-maint-alert@.service`) and the links `systemctl enable` makes for the two timers; plus, only between writing a timer unit for the first time and enabling it, a hidden file `.<timer>.first-enable` next to it;
  - temporary directories under `/tmp` (or `TMPDIR`), readable by root only, while a script runs: gpg's working directory, and in `restore.sh` the bundle's copies of `docker-compose.yml` and `Caddyfile` (for an encrypted bundle also its `.env`) for the comparison. They are removed when the step or the script ends; if the script is killed at that moment they stay until `/tmp` is cleaned;
  - the bundles, if you set `BACKUP_DIR` to a place outside `GITLAB_HOME`;
  - what `install.sh` installs when it is missing: the packages it lists, and for Docker the apt source `/etc/apt/sources.list.d/docker.list` with its key `/etc/apt/keyrings/docker.asc`. It also enables the Docker service, and starts it if it is not running.

  Docker keeps its images, the two containers, their network and their logs (capped, see below) in its own data directory, and alerts and timer runs are also in the systemd journal.
- `restart: unless-stopped` and the Docker service bring both containers back after a reboot, unless a script or you stopped them on purpose (failed restore, `backup.sh --migrate`, `docker compose stop`) or a restore is not verified yet (until then its GitLab container has restart policy `no`).

**Read [What is not covered](#what-is-not-covered) and [What has not been tested on a real instance](#what-has-not-been-tested-on-a-real-instance) before you rely on this.** The scripts were tested against stand-ins for Docker, systemd and GitLab, not against a running GitLab.

## Files

| File | Purpose |
|---|---|
| `docker-compose.yml` | Both services. All GitLab settings are in `GITLAB_OMNIBUS_CONFIG` |
| `Caddyfile` | Reverse proxy and TLS |
| `.env.example` | Domain, email, pinned version, paths, and the required choices `AUTO_PATCH` and `BACKUP_ENCRYPT`. Copy it to `.env` |
| `install.sh` | Installs Docker, checks DNS, starts the stack (or restores a bundle with `--restore`), installs the backup and patch timers |
| `upgrade.sh` | Upgrades along GitLab's required upgrade path, with a verified backup before each hop |
| `backup.sh` | Writes a verified backup bundle (`--migrate` when moving servers) |
| `restore.sh` | Restores a bundle on this or a new server and verifies the result |
| `notify.sh` | Reports failures: journal, `/var/log/gitlab-maint-alerts.log`, logged-in terminals, and `ALERT_URL` if set |
| `lib.sh` | Shared checks and helpers used by the four main scripts |

What each script does, step by step, with its options, the files it touches and what happens when a step fails: [docs/SCRIPTS.md](docs/SCRIPTS.md).

## Prerequisites

- Ubuntu 22.04 or 24.04 (`install.sh` warns on other releases). **At least 4 vCPU and 8 GB RAM** recommended. 4 GB works if you uncomment the three memory settings at the end of `GITLAB_OMNIBUS_CONFIG` in `docker-compose.yml`. SSD storage.
- A DNS **A record** `sub.domain.com → <server public IP>`. `install.sh` checks that it matches one of the server's interface IPs or its outbound IP. If the server sits behind NAT, a floating IP or an outbound proxy/VPN, or cannot reach `api.ipify.org`, set `PUBLIC_IP=` in `.env`; this replaces auto-detection. If the name has an **AAAA** record that is not on one of the server's interfaces, `install.sh` warns: Let's Encrypt prefers IPv6, so a wrong AAAA record makes the certificate fail.
- Ports **80, 443 (tcp+udp) and 2222** open in the provider's firewall or security group. Port 80 is needed for the ACME HTTP-01 challenge. **`ufw` does not filter these ports**: ports published by Docker bypass it, so `install.sh` adds no ufw rules and a `ufw deny` does not close them. Restrict access in the provider's firewall.

## Install (new server, new GitLab)

The timers run these scripts as root. The directory, every directory above it, and in it the scripts, `docker-compose.yml`, `Caddyfile` and `.env` must therefore belong to root and must not be writable by group or others. `install.sh`, `backup.sh`, `restore.sh` and `upgrade.sh` refuse to run otherwise and print the command that fixes it. The commands below make the whole directory root-owned, which is the simplest way to get there.

```bash
sudo git clone <this repository> /opt/gitlab-caddy
# or: copy the directory to the server, then
#     sudo mv gitlab-caddy /opt/ && sudo chown -R root:root /opt/gitlab-caddy && sudo chmod -R go-w /opt/gitlab-caddy
cd /opt/gitlab-caddy
sudo cp .env.example .env && sudo chmod 600 .env
sudo nano .env          # GITLAB_DOMAIN, ACME_EMAIL, AUTO_PATCH, BACKUP_ENCRYPT; ALERT_URL is strongly recommended
sudo ./install.sh --fresh
```

- `--fresh` is required to create a new, empty GitLab. Without it `install.sh` refuses to start when `GITLAB_HOME` holds no GitLab data, because that usually means a mistyped path or an unmounted disk.
- `.env` is parsed, never executed: plain `KEY=value` lines only (a value may be in one pair of quotes).
- With `BACKUP_ENCRYPT=yes` the first run creates the backup key `/etc/gitlab-backup.key`, shows where it is and asks whether you stored a copy. Answering no stops that run. The key stays in place and the question is asked only once: the next run goes on without it. **Without a copy of that key no bundle can be restored.** See [Encryption](#encryption).
- On the first start the script prints the initial `root` password. Log in at `https://sub.domain.com` and change it right away. Then, under **Admin → Settings → General → Sign-up restrictions**, turn off open sign-up if you don't need it.
- When GitLab is healthy, `install.sh` starts (or replaces) Caddy and checks that `https://<domain>` answers on this server with a valid certificate. If that step fails, it still installs the timers, so the backup and its alerts do not depend on Caddy. How the run ends then:
  - **Caddy could not be started or replaced** (its image cannot be pulled, the `Caddyfile` does not validate, Docker reports an error): a warning as the last message, and a non-zero exit. If the cause was the image or the `Caddyfile`, a Caddy that was already running has not been touched and keeps serving; after an error from `docker compose up` it may be down. The closing text and the warning say whether a Caddy is running.
  - **Caddy runs but HTTPS does not answer:** a warning as the last message, and a non-zero exit; with `--restore` the exit status is 0, because on a new server DNS usually still points at the old one.
  - With `--restore` this holds once `restore.sh` has verified the restore and GitLab is in service: if `restore.sh` could not start Caddy at its end (exit status 10), `install.sh` goes on, tries Caddy once more, installs the timers and ends as above. A restore that did not complete or was not verified is different: `install.sh` stops right there with `restore.sh`'s exit status and installs or changes no timer (a Caddy image that cannot be pulled also belongs here, because `restore.sh` checks that before it changes anything).
- Send yourself a test alert: `sudo ./notify.sh --test`.

Check the certificate: `curl -vI https://sub.domain.com 2>&1 | grep -E 'issuer|HTTP/'` should show Let's Encrypt and a 302 to `/users/sign_in`.

## Updating an installation made with an earlier version of these scripts

Nothing changes on the server until you do this. In particular, the old weekly unit keeps installing patch releases until `install.sh` has rewritten it. Do steps 1 to 4 in one sitting: between step 1 and step 4 the old timer units are still in place, and they do not report a failing run.

1. Update the files in the install directory (`git pull` as the directory's owner, or copy them over). `.env`, the data and existing bundles are kept as they are.
2. Make the directory root-owned: `sudo chown -R root:root /opt/gitlab-caddy && sudo chmod -R go-w /opt/gitlab-caddy`. Until then `install.sh`, `backup.sh` (so also the nightly backup), `restore.sh` and `upgrade.sh` refuse to run.
3. Add the two required choices to `.env` (see `.env.example`): `AUTO_PATCH=yes` or `no`, and `BACKUP_ENCRYPT=yes` or `no`. Optionally `ALERT_URL=`. `.env` must contain plain `KEY=value` lines; a line the parser does not accept is reported with its number.
4. Run `sudo ./install.sh`. It rewrites the timer units (they now report failures and run `--scheduled`) and does not recreate or restart the running GitLab container. It starts web and background jobs if a killed backup had left them stopped. Caddy is recreated if its part of the compose file changed, which it did if you come from the original scripts (pinned image, bounded logs; a few seconds without HTTPS). The pinned Caddy image is pulled first if it is not on the machine, which needs 512 MiB free on Docker's disk. If the image cannot be pulled, or the `Caddyfile` does not validate with it, the running Caddy is left as it is; `install.sh` still rewrites the timers and then exits non-zero with a warning, so fix the cause and run it again. A timer you had disabled stays disabled; `install.sh` warns about it, and if it is the backup timer its closing text says `NO AUTOMATIC BACKUP`.
5. Apply the rest of the new `docker-compose.yml` to GitLab (bounded container logs, stricter volume and proxy settings) at a quiet time: `sudo ./install.sh --redeploy`. This recreates the GitLab container, so GitLab is down for a few minutes, and then creates Caddy anew (a few seconds without HTTPS; see [Operations cheat-sheet](#operations-cheat-sheet)).

What behaves differently afterwards:

- Until step 3 is done, `backup.sh` still writes unencrypted bundles and warns on every run; `install.sh` refuses to run.
- Bundles made before this version stay restorable. `restore.sh` asks for `--allow-unencrypted` for them, and for `--keep-local-stack` because their copy of `docker-compose.yml` differs from the new one.
- `sudo ./install.sh` on a server without GitLab data now needs `--fresh`; `install.sh --restore` no longer adds `--force` by itself.
- `backup.sh --migrate` now stops the GitLab container and freezes the instance (see [Migrating](#migrating-to-a-new-server)).
- A failed restore now leaves GitLab and Caddy **stopped**, and a restore takes longer (GitLab is restarted once more, after verification).
- `upgrade.sh` no longer touches Caddy. The pre-upgrade backup is taken with web and background jobs stopped, so each hop has a longer downtime than before (the length of one backup, plus three checks that read every artifact, LFS object and upload).
- `install.sh` no longer runs `ufw allow`. Rules it added earlier stay in place; they never had an effect on Docker's ports.
- Every `backup.sh` run, every `upgrade.sh` run except `--dry-run` (so also the weekly job when there is nothing to upgrade) and every `install.sh` run, with or without `--redeploy`, start web and background jobs again if they find them stopped in a running container. (A run that a state file or another guard stops does not get that far.) Stopping only puma or sidekiq by hand for maintenance therefore does not last. Stop the container instead: `sudo docker compose stop gitlab`. It then stays stopped, also across a reboot, until `sudo ./install.sh` starts it again; meanwhile the nightly backup fails and alerts, because it does not back up an instance that is not healthy.
- A restore over an instance with an unresolved upgrade or a freeze sets `.upgrade-in-progress` and `.frozen-for-migration` aside once the bundle is loaded, and puts a replaced newer version on hold at that moment (see [State files](#state-files-and-how-to-clear-them)). A state file left by an earlier version of these scripts needs nothing from you: the scripts read it and print the ways out for it.
- A backup made by hand while an upgrade is unresolved is labelled `manual`, no longer `unverified`, and is therefore never deleted automatically.
- The scripts no longer take Docker's "healthy" alone for "GitLab is up", and they look at the version of the GitLab container, not only at the data (both are defined under [What counts as success](#what-counts-as-success)). On an installation that runs normally this changes nothing and needs nothing from you. If a GitLab container of another version than the data is running or being restarted, `install.sh`, `backup.sh` and `upgrade.sh` now refuse and print `sudo docker compose stop gitlab && sudo ./install.sh` (or, while an upgrade is unresolved, the ways out of that).
- The message after a failed hop has changed: it depends on what is on the disk and which container exists at that moment, and `upgrade.sh` and `install.sh` print the same text (see [If a hop fails](#if-a-hop-fails)). A `.upgrade-in-progress` written by an earlier version is read the same way.

## What counts as success

A script prints its success line and exits 0 only if every point below holds. If one does not, the script exits non-zero, and a timer run then sends an alert. A run can also fail for reasons outside these lists (not enough disk space, row counts that cannot be read, a missing backup key, Docker not answering); that too is a non-zero exit. A timer run that has nothing to do or may not do it (frozen instance, no patch to install, `AUTO_PATCH=no`, a patch that is on hold) exits 0 without a success line; in the last two cases it sends an alert, and on a frozen instance it sends one only if the GitLab container is running although the instance is frozen.

Two terms used below:

- GitLab is **healthy** (or "answers") when Docker reports the container as healthy **and** the scripts' own probe inside the container succeeds: the settings file of the image's health check (`/opt/gitlab/etc/gitlab-healthcheck-rc`) exists, and that check, run at that moment, passes. Docker's status alone is not used, because the image's check passes while that file is missing, and GitLab writes the file only at the end of the first configuration run of a container. A container that was just created (first install, every restore, every hop, a recreate by `--redeploy`) is therefore "healthy" for Docker about a minute after its start, long before GitLab is up.
- The **version of the GitLab container** is the version of the image it was created from, read from the image reference Docker recorded for the container (`gitlab/gitlab-ce:X.Y.Z-ce.0`; a registry prefix or a digest behind the tag do not matter). If that reference carries no version tag, the container counts as the pinned version when its image id is the id of the pinned image on this machine; failing that, the scripts ask the running container. If nothing gives a version, the scripts say so in a warning and go on only when GitLab answers and the data carries the pinned version.

`install.sh`, `backup.sh` and `upgrade.sh` do nothing beside a GitLab container that is not of the pinned version and that is running or that Docker keeps restarting: they refuse and say what the container, `.env` and the data are. If the container is of the data's version (only `.env` was changed), the message prints the command that puts that version back into `.env`, and the container is not touched. If it is of another version than the data (or, where there is no data version yet, than `.env`), it has not written its version into the data yet and may do that, and migrate the database, at any moment; only when it has stopped can the disk be trusted. The message then prints `sudo docker compose stop gitlab && sudo ./install.sh`, or, while an upgrade is unresolved, the ways out under [If a hop fails](#if-a-hop-fails) (`backup.sh` names `sudo ./install.sh` for them). `install.sh` does not stop a container itself. And before `install.sh` prints "GitLab is up", before `backup.sh` backs up and before `upgrade.sh` starts a hop, they check once more that what answers is the pinned version on data of that version.

**A backup bundle is written only if**

1. the GitLab container is running, healthy and of the version in `.env`, the data's `gitlab-rails/VERSION` names a version and it is the one in `.env`, no restore is unfinished, the instance is not frozen, and the GitLab container is not one left behind by an unfinished restore;
2. `gitlab-backup create` exits 0;
3. the archive contains the database dump and records the same GitLab version as the data;
4. every compressed member of the archive passes `gzip -t` (the database dump is decompressed to its end), and every repository bundle in it passes a recomputation of its pack checksum (this catches truncated and damaged repository bundles);
5. the archive holds at least one repository manifest per project, and the bundle file is present for every manifest that says its repository has content (`empty = false`). Gitaly also writes a manifest, with a bundle path, for a repository that is empty or does not exist (a project without a wiki, for example) and writes no bundle for it; those are not missing. A manifest in a form the scripts do not know gives a warning, not a failed backup;
6. `gitlab-secrets.json` exists and is in the stored copy of `/etc/gitlab`;
7. the copy of the archive in `BACKUP_DIR` has the same SHA-256 as the archive that was verified (for an encrypted bundle: it decrypts, with the key on this server, to exactly that archive).

The bundle also records, for later comparison:

- **Row counts of 11 tables** (`projects users namespaces issues merge_requests notes keys members lfs_objects uploads snippets`). They are counted from the `COPY` blocks of the database dump while it is verified, so they are what a restore will load, whatever was added or deleted while an online backup ran. A partitioned table (`uploads`) is counted through its partitions. If a table is not found in the dump that way, the lower of two counts of the running database (before and after the dump) is recorded instead; `fingerprint_source` in `MANIFEST` says `dump` or `live` per table. For a `--migrate` or pre-upgrade bundle the dump and the stopped database must agree; if they do not, the database's count is recorded as `live`, with a warning. A table that a later GitLab version no longer has is left out, with a warning.
- **A checksum per project repository** (`gitlab:git:checksum_projects`). For an online bundle, only repositories that had content both before and after the dump are recorded as having content.
- **How many problems `gitlab:check` and `gitlab:doctor:secrets` reported.**
- **For a `--migrate` or pre-upgrade bundle, how many files `gitlab:artifacts:check`, `gitlab:lfs:check` and `gitlab:uploads:check` reported.** These read every artifact, LFS object and upload, and they run after web and jobs were stopped, so they add to the downtime of `--migrate` and of every upgrade hop. They are not run for the daily and manual bundles.

If one of these checks or the repository checksums cannot be computed, the bundle is still written, with a warning. `MANIFEST` then says `unknown` or `unavailable`; a restore compares an unknown number as 0 and skips an unavailable repository comparison.

A verified bundle is not a tested restore. Only a restore on a spare machine proves that (see [Restore](#restore)).

**A restore counts as successful only if**

1. the bundle passes its checksums (and, if encrypted, was sealed with your key);
2. `gitlab-backup restore` exits 0 and its output contains none of GitLab's failure markers: SQL errors in the `BEGIN ERRORS … END ERRORS` block, `[FAILED]`, a failed `gitaly-backup`, `rake aborted!`, missing database permissions, or a missing closing line `Restore task is done.` (the task itself exits 0 in several of these cases);
3. no table has fewer rows than the bundle recorded; for a `--migrate` or pre-upgrade bundle the counts are equal. They are read while web and background jobs are still stopped;
4. every project whose repository had content at backup time has a repository with content now. A project that is no longer listed, has no repository, has an empty one, or whose checksum cannot be computed fails the restore, for every kind of bundle. For a `--migrate` or pre-upgrade bundle the checksum is also equal;
5. GitLab becomes healthy on the restored data;
6. `gitlab:doctor:secrets` and `gitlab:check` report no more problems than they did at backup time;
7. for a `--migrate` or pre-upgrade bundle: `gitlab:artifacts:check`, `gitlab:lfs:check` and `gitlab:uploads:check` report no more failing files than at backup time. For the other bundles (manual, scheduled, unverified) their result is printed as a **warning and does not fail the restore**; see below why;
8. GitLab becomes healthy again when it is restarted for service.

Until points 1 to 7 hold, nothing is reachable from outside: Caddy is stopped, and GitLab runs with git over SSH published on `127.0.0.1` only. Once they hold, the GitLab container is recreated for service. From that moment **git over SSH is on its public port again**, while point 8 is still open. Caddy, and with it HTTPS, is started only after point 8, and the marker is removed last.

Caddy is not one of the eight points. If they all hold and Caddy then starts but HTTPS does not answer on this server yet, `restore.sh` prints a warning with its success line and exits 0. If Caddy cannot be started at all, the restore still stands (the marker is removed, GitLab stays in service), but `restore.sh` prints an error instead of the success line and exits with status 10; see [Restore](#restore).

If point 1 fails, nothing has been touched and no marker is written. If a later point fails, GitLab is stopped too (also after point 8 failed) and `GITLAB_HOME/.restore-in-progress` blocks backups, upgrades and `install.sh`. See [If a restore fails](#if-a-restore-fails).

**An upgrade hop counts as successful only if**

1. before it: GitLab is healthy, no batched background migration is unfinished or failed, the new image could be pulled, and a pre-upgrade bundle was written (criteria above) with web and background jobs stopped;
2. after it: GitLab becomes healthy within 60 minutes;
3. the running version, the version of the container and the data version equal the target;
4. `db:abort_if_pending_migrations` finds no pending database migration;
5. no table has fewer rows than the pre-upgrade bundle recorded;
6. `gitlab:doctor:secrets` and `gitlab:check` report no more problems than before the hop.

If point 1 fails, nothing was changed and no marker is written. If a later point fails, `GITLAB_HOME/.upgrade-in-progress` stays. See [If a hop fails](#if-a-hop-fails).

**False alarms, and what is only a warning.** The output of the restore and of GitLab's checks is kept under `GITLAB_HOME/maintenance-logs/`, and the message of a failed check names its file. The final message of a failed hop whose new version got as far as the data, and of a restore that got as far as verification, prints the command that accepts the result by hand once you have looked at it (for the other endings of a hop see [If a hop fails](#if-a-hop-fails)). A restore that failed earlier has nothing to accept; its final message says so and prints the ways out that do apply (see [If a restore fails](#if-a-restore-fails)).

- Points 6 (restore, upgrade) and restore point 7 compare with the state recorded before, so problems the instance already had do not fail a run. A bundle without such a record (made by an earlier version of these scripts, or the check could not run) is compared against 0.
- **Files after restoring an online bundle are a warning, not a failure.** In an online backup the database dump is a snapshot from the start and the files are copied later. A file deleted in between (an expired CI artifact, for example) is a database row without a file after the restore, and the checks cannot tell that from a file the restore lost. They also count files that never had a checksum recorded, which is normal on an instance that has been upgraded for years. Read the warning; `VERBOSE=1` lists the files. A failed extraction of the files is not affected by this: it makes `gitlab-backup restore` exit non-zero.
- The row-count check after an upgrade fails if rows of the 11 tables were deleted in the first minutes on the new version: by users, by background jobs (a project that was waiting for deletion), or by a migration that removes rows on purpose. The message says so; if that explains the numbers, accept the hop with the command the message prints (`sudo rm /srv/gitlab/.upgrade-in-progress && sudo ./install.sh`).
- The row-count check after a restore can fail for a good online bundle only for a table recorded as `live` (see above; every table of a bundle made by an earlier version of these scripts counts as `live`), if rows were deleted during that backup. Compare the numbers in the message; if that explains them, accept the restore as described under [If a restore fails](#if-a-restore-fails).
- `gitlab:check` is run as soon as GitLab reports healthy. If it reports a problem then that it did not report at backup time, the restore or hop fails.

## Data safety: what can and cannot lose data

Everything GitLab and Caddy store lives under `GITLAB_HOME` (default `/srv/gitlab`) and reaches the containers as **bind mounts**. The scripts keep their bundles, logs and state files there too:

| Path | Contents |
|---|---|
| `data/` | PostgreSQL, Git repositories (Gitaly), uploads, LFS, CI artifacts, packages, Redis |
| `config/` | `gitlab.rb`, **`gitlab-secrets.json`**, SSH host keys |
| `logs/` | GitLab's logs |
| `caddy/` | TLS certificates and ACME account (not part of a bundle; a new server gets a new certificate) |
| `bundles/` | backup bundles (or `BACKUP_DIR`) |
| `maintenance-logs/` | output of the checks the scripts run (root only) |
| `.upgrade-in-progress`, `.restore-in-progress`, `.frozen-for-migration`, `.upgrade-hold` | state files, see below |
| `data.pre-restore-<time>/`, `config.pre-restore-<time>/` | data moved aside by a restore. Never deleted automatically |
| `.upgrade-in-progress.pre-restore-<time>`, `.frozen-for-migration.pre-restore-<time>` | state files of an instance that a restore replaced, set aside with its data. Deleted by the next verified restore |

Containers are disposable. `docker compose down`, `down -v`, `rm`, recreating, image prunes and reboots do **not** touch these directories.

| Risk | Guard |
|---|---|
| `GITLAB_HOME` changed, mistyped or its disk not mounted, so an empty GitLab starts and the real data is orphaned | Compose fails if it is unset, and (`create_host_path: false`) if a data directory does not exist. `install.sh` refuses to start on a `GITLAB_HOME` without GitLab data unless `--fresh` is given. If a container exists, the scripts compare its mount with `.env` and stop on a mismatch |
| Image newer than the data, so an unplanned upgrade runs with no backup | The scripts compare the data's own `gitlab-rails/VERSION` with `GITLAB_VERSION` and refuse; the message prints the command that puts the data's version back into `.env`. They also refuse beside a running or restarting GitLab container of another version than the data, which may not have written its version there yet (the message then prints the command that stops it first). If that file exists but holds no version (empty or damaged), `install.sh`, `backup.sh` and `upgrade.sh` refuse with a message that says so; a restore over such data is still possible. `pull_policy: never`: a tag typed into `.env` is not downloaded by `docker compose up`, so Compose fails instead of starting it (unless that image happens to be on the machine already, see Not covered) |
| Image older than the data (a downgrade), which corrupts the DB | Same checks. Downgrades are refused. After a failed hop, the command that goes on with the old version is printed only if the data still carries the old version and no container of another version is running or being restarted; `install.sh` checks both again when that command runs |
| Docker's 10 s stop timeout kills PostgreSQL mid-write | `stop_grace_period: 5m` (for `docker compose stop/up/restart`) |
| A hop starts before the previous version's background migrations finish, or after one failed | `upgrade.sh` waits for 0 unfinished batched background migrations. It stops on any *failed* one, and if their status cannot be read |
| Backup lacks `gitlab-secrets.json` | Every bundle includes `/etc/gitlab`. Creation fails if the secrets file is missing |
| Corrupt or truncated backup that is only noticed on restore day | Backup criteria 3, 4, 5 and 7 above. Checksums are verified again before any restore |
| Restore or upgrade reported OK but is partial | Restore criteria 2, 3, 4, 6 and upgrade criteria 3 to 6 above; restore criterion 7 for `--migrate` and pre-upgrade bundles (for the others it is a warning) |
| A failed or unverified restore is put into service, and later backups of it push out the good bundles | Caddy is stopped before the restore changes any data and is started only after verification passed and GitLab is healthy again. Until verification passed GitLab runs only for the restore itself, with restart policy `no` (it does not come back after a reboot) and git over SSH on `127.0.0.1` only; on any failure the script can catch it is stopped. `.restore-in-progress` is written before anything is stopped or moved and is removed last; it survives a kill or reboot and blocks backups, upgrades and `install.sh`. Once you remove the marker by hand, `install.sh` recreates a container that the restore left behind, so it gets the normal restart policy and SSH port; until you have run it, `backup.sh` and `upgrade.sh` refuse such a container. A container counts as left behind only if it has both settings (restart policy `no` and SSH on `127.0.0.1`) and is not what `docker-compose.yml` as it is now would create: a compose file you edited to these settings yourself does not make the scripts recreate or refuse your container |
| Upgrade fails halfway and automation keeps going | `.upgrade-in-progress` blocks `upgrade.sh` and `install.sh` until a person resolves it. The daily backup keeps running with the label `unverified` and its own retention. A bundle you make by hand in that state (`sudo ./backup.sh`) keeps the label `manual` and is never deleted by the scripts; its `MANIFEST` records the unresolved upgrade (`unresolved_upgrade=`), and `restore.sh` shows that before it asks. No backup made in that state deletes a `scheduled` or `pre-upgrade` bundle, also not when the disk is short: then it deletes older `unverified` bundles only, and fails (the daily one with an alert) if that is not enough |
| A rolled-back patch release is installed again next Sunday | When `restore.sh` has loaded a bundle whose version is older than what it replaced (the data, a GitLab container that was running or being restarted when the restore began, or the target of an unresolved hop that had started its new container), it records that newer version in `.upgrade-hold`. It does so at once, before its checks run, so the version is on hold whether the restore then passes verification or you accept it by hand. The timer does not retry a held version (it alerts instead); a newer patch release is tried normally. By hand: `sudo ./upgrade.sh --patch-only` asks before retrying. (A hop that never got as far as starting the new version is not a rollback and puts nothing on hold, whether you go on with the old version or restore. If the new container was started and did not come up, the printed command for going on with the old version puts it on hold) |
| Restore runs over existing data by mistake | `restore.sh` refuses without `--force` if `data/` or `config/` is non-empty, and `install.sh --restore` passes `--force` on only if you gave it. With `--force` the old `data/` and `config/` are **moved** aside, never deleted, and the prompt states that everything written after the bundle was made is not in it |
| The old server goes back into service after a migration snapshot | `backup.sh --migrate` stops the GitLab container and writes `.frozen-for-migration`; `install.sh`, `backup.sh` and `upgrade.sh` then refuse to start, back up or upgrade it, and the timers skip it. The scripts put it back into service only through the command that removes `.frozen-for-migration` by name, or through a restore over it. A restore **ends the freeze**, because this server then serves whatever the bundle holds: `restore.sh` says so before it asks, again in its last message, and in the message of a restore that you accept by hand. If you go back to the data from before such a restore, the freeze comes back with it. If the GitLab container is found running on a frozen instance, the scripts that refuse say so and name the command that stops it, and the timer runs send an alert |
| Two maintenance jobs at once | One lock (`/run/gitlab-maint.lock`). A timer run waits up to 2 hours for it; a manual run fails at once |
| A killed run leaves things half done | On `SIGTERM`/`SIGINT`/`SIGHUP` the scripts clean up what is there at that moment: the partial bundle and the archive are removed, and web and jobs are started again if they were stopped for a snapshot. The signal stops the script, not necessarily a `gitlab-backup create` that is still running inside the container: that one may go on and write its archive into `data/backups` afterwards. Such an archive is removed by the next run of `backup.sh`, or of `upgrade.sh` without `--dry-run`, like the leftovers of a killed run. After `SIGKILL` or power loss nothing is cleaned up at once; see [After a kill or power loss](#after-a-kill-or-power-loss) |
| Disk fills up | Free space is checked before a backup, before a restore, and before every image pull. The scripts pull each image they use themselves (`install.sh`, `restore.sh`: GitLab and Caddy; `upgrade.sh`: GitLab), so `docker run` and `docker compose up` find it and pull nothing. A GitLab image needs 4 GiB free on Docker's disk, the Caddy image 512 MiB. An image that is already on the machine is not pulled; if Docker does not report its data directory the pull goes ahead with a warning. Container logs are capped at 5 × 50 MB per container. If the disk holding the bundles is too full for the next backup, the oldest `scheduled`, `unverified` and `pre-upgrade` bundles are deleted, down to the newest one of each kind (an `unverified` backup deletes `unverified` bundles only); if that is not enough the backup fails and alerts |
| Another user can change what root runs | `install.sh`, `backup.sh`, `restore.sh` and `upgrade.sh` refuse to run if one of the six scripts, `docker-compose.yml`, `Caddyfile`, `.env`, the directory or one of its parent directories is not owned by root or is writable by group or others. Other files in the directory are not checked. `.env` is parsed, not executed. Files from a bundle are never executed; a bundle's `.env` is copied only after the bundle was verified, and you review it before the next run |
| Certificates in Caddy named volumes from earlier versions of this stack | Copied once into the bind mount before Caddy is recreated |

### State files and how to clear them

| File in `GITLAB_HOME` | Meaning | What to do |
|---|---|---|
| `.upgrade-in-progress` | A hop was started and not verified | [If a hop fails](#if-a-hop-fails) |
| `.restore-in-progress` | A restore was started and is not verified and in service. GitLab and Caddy are stopped, unless the restore was killed outright or could not stop them. The file says how far the restore got | [If a restore fails](#if-a-restore-fails) |
| `.frozen-for-migration` | `backup.sh --migrate` took the final snapshot | To serve from this server again: `sudo rm /srv/gitlab/.frozen-for-migration && sudo ./install.sh` |
| `.upgrade-hold` | One line per version the weekly job must not install by itself: a version that was rolled back, or that a hop started and that did not come up | Delete the line to let the timer try that version again |

A script that refuses to run because of one of the first three files prints the file's contents and the ways out that apply in the state it finds, as commands to paste. `restore.sh` and `install.sh --restore <bundle>` are not stopped by them: a restore replaces the instance. `.upgrade-in-progress` and `.frozen-for-migration` describe the instance that is replaced, so once `gitlab-backup restore` has loaded the bundle, `restore.sh` sets them aside next to the old data (as `<file>.pre-restore-<time>`). From then on `.restore-in-progress` is the only state file in force. A verified restore deletes all of them; going back to the data from before the restore puts them back. A timer run on a frozen instance is skipped without an error, and a timer run that meets a version on hold sends an alert with its line.

### After a kill or power loss

A script that gets `SIGTERM`, `SIGINT` or `SIGHUP` cleans up as described above. `SIGKILL`, an out-of-memory kill or a power loss cannot be caught. What is left then, and what picks it up:

| Killed during | State left behind | What happens next |
|---|---|---|
| `backup.sh`, online | A `*.partial` directory in `BACKUP_DIR`, perhaps an archive in `data/backups` | The next run of `backup.sh`, or of `upgrade.sh` without `--dry-run`, removes both, provided its guards pass (no unfinished restore, not frozen; for `upgrade.sh` also no unresolved hop) |
| `backup.sh --migrate`, or the pre-upgrade backup of `upgrade.sh` | The same, and web and background jobs are stopped (users get a 502). After a reboot the container starts them again by itself | The next run of `backup.sh`, of `upgrade.sh` without `--dry-run` (so also the weekly job, whether or not there is something to upgrade), or of `sudo ./install.sh` starts them, under the same guards. `--migrate` killed in the moment between writing `.frozen-for-migration` and stopping the container: the scripts treat the instance as frozen while the container still runs (and would serve again after a reboot). `install.sh`, `backup.sh` and `upgrade.sh` then say in their refusal that the container is running and print `sudo docker compose stop gitlab`; the timer runs send an alert |
| `upgrade.sh`, after `.upgrade-in-progress` was written | The marker. `.env` may already pin the new version while the old one is still running with web and jobs stopped, or the container of the new version is starting, and goes on starting by itself: it may write its version into the data and migrate the database minutes after the kill | `upgrade.sh` and `install.sh` refuse and print the ways out for what they find at that moment (see [If a hop fails](#if-a-hop-fails)): the command that goes on with the old version only if the data is still the old version **and** no container of another version is running or being restarted. The daily backup runs as `unverified`, or fails with an alert if `.env` and the data disagree or GitLab is not healthy |
| `restore.sh`, after `.restore-in-progress` was written | The marker; its `old_data=`, `old_config=` and `stage=` lines say how far the restore got. The GitLab container may still be **running**, with restart policy `no` and SSH on `127.0.0.1`, so not reachable from outside and not restarted after a reboot. Caddy is stopped. If the kill came in the first seconds, the old instance is still running and serving, untouched; if it came in the last seconds, the restored GitLab may already be in service and Caddy started | `install.sh`, `backup.sh` and `upgrade.sh` refuse until you follow [If a restore fails](#if-a-restore-fails), and print the ways out for the state they find; the nightly backup fails and alerts |
| `install.sh` | Whatever step it was in. With `--restore`: see the row above | Run it again. A timer whose unit was written but not yet enabled is enabled by that run. If the very first start of a new instance was interrupted while its container goes on starting, the next `sudo ./install.sh` waits for it. If `data/` is half created (it has content but no `VERSION` file yet) and that container is stopped or keeps exiting, or the run is one with `--redeploy`, `install.sh` refuses and prints the command that stops the container, moves that directory aside and runs `--fresh` again |

A timer run that is killed counts as failed for systemd, so the alert below is sent (not after a power loss).

### Alerts

Both timers name `gitlab-maint-alert@.service` in `OnFailure=`, so a run that fails, is killed or times out calls `notify.sh`. The scripts also alert when the weekly job finds a patch it may not install (`AUTO_PATCH=no`), when a version is on hold, and when the current minor version is no longer maintained.

Every alert goes to the journal (`sudo journalctl -t gitlab-maint`), to `/var/log/gitlab-maint-alerts.log` and to logged-in terminals. **If `ALERT_URL` is empty, that is all: nobody is notified**, and `install.sh` says so on every run. Set `ALERT_URL` to a URL that accepts a plain-text HTTP POST (an ntfy topic, a healthchecks.io `/fail` URL, your own endpoint) and check it with `sudo ./notify.sh --test`. An alert is not sent when the server is down or cannot reach the URL; for that, monitor from outside.

## Upgrading

GitLab does **not** support jumping across minor versions at will. You must stop at the "required stops" (e.g. 18.11 → 19.2 → 19.5 …), and each stop's background migrations must finish before the next step. `upgrade.sh` gets the release list from Docker Hub and the required stops from GitLab's [`config/upgrade_path.yml`](https://gitlab.com/gitlab-org/gitlab/-/blob/master/config/upgrade_path.yml). It refuses to plan a path if a required stop on the way has no release in the list, or if the stop list lacks an `X.2`, `X.5`, `X.8` or `X.11` version (GitLab's rule, applied here from 18.0 on) that lies between the current and the newest minor version. Each hop:

1. Waits until batched background migrations are finished, and aborts if any **failed**. (GitLab's health is checked before the first hop; after that, each hop ends with it.)
2. Pulls the new image first, so a registry outage changes nothing.
3. Stops web and background jobs, records what the three file checks say (they read every artifact, LFS object and upload) and writes a verified pre-upgrade bundle. They stay stopped until the new version starts, so the bundle holds everything written up to the switch. If this step fails, they are started again and nothing has changed.
4. Writes `.upgrade-in-progress`, pins the new version in `.env`, and recreates GitLab. If the run ends between step 3 and the end of step 5 for another reason than a failed check (an error from Docker, a signal), its last message says where the pre-upgrade bundle is, whether the marker was written, and whether web and background jobs were started again in the old container. They are, unless `docker compose up` had already replaced that container; nothing is run inside a container that is being replaced or is booting the new version.
5. Checks the [upgrade criteria](#what-counts-as-success). Only then does it remove the marker, remove the previous GitLab image, and go on to the next hop.

GitLab is unavailable from step 3 until the new version is healthy.

```bash
sudo ./upgrade.sh --dry-run       # show the plan only
sudo ./upgrade.sh                 # full upgrade to the newest release
sudo ./upgrade.sh --one-hop       # one step at a time
sudo ./upgrade.sh --patch-only    # security/bug-fix patches only (same minor)
```

Pre-upgrade bundles made by a run are never pruned by that run, so the bundle of the version you started from survives a long multi-hop upgrade. `upgrade.sh` does not change Caddy.

### If a hop fails

The new version is not stopped or rolled back: its container keeps running, or, if it exits by itself, Docker starts it again and again (`restart: unless-stopped`). `.upgrade-in-progress` stays. The failure message of `upgrade.sh` and the refusal of every later `upgrade.sh` or `install.sh` run print the same text: the ways out for what is on the disk and which container exists **at that moment**. The message is one of these:

- **"The data … carries the version of GitLab <new>"** (the usual case). The new version has written its version into the data and has migrated the database or was about to. **Do not set the old version back in `.env`**: an older GitLab on a migrated database corrupts it; the message offers no command that does. The message also says whether the container is running, restarting or stopped. Two ways out:
  - The new version is fine after all, or only needed a fix (`sudo docker compose restart gitlab` restarts the new version on the data as it is now; it does not apply changes in `docker-compose.yml` or `.env`). Check `https://<domain>` and `sudo docker compose exec gitlab gitlab-rake gitlab:check`, then `sudo rm /srv/gitlab/.upgrade-in-progress && sudo ./install.sh`. `install.sh` checks versions and state files once more, starts whatever is not running and waits until GitLab is healthy.
  - Roll back: run the `sudo ./restore.sh <pre-upgrade bundle> --force …` command that was printed. This restores the old version and **loses everything written since the hop started**. As soon as the bundle is loaded, the failed version is on hold and `.upgrade-in-progress` is set aside with the replaced data; a verified restore deletes it. If that restore fails its checks and you accept it by hand, the hold is already in place.
- **"The data … still carries the version of GitLab <old>, but a GitLab <new> container is running/restarting now."** The new container has not written its version yet: it is still starting, or it fails before that point and is started again each time. It may write its version and migrate at any moment, so nothing is decided while it runs. Three ways out: wait until it is up or has clearly failed and run `sudo ./install.sh` again; or `sudo docker compose stop gitlab && sudo ./install.sh`, which stops it and then prints the ways out for what is on the disk (stopping can take five minutes, and a start-up that is under way may complete in that time; the message after it then is the first one above); or the rollback with `restore.sh`, which stops the container itself.
- **"The data is still GitLab <old> … GitLab <new> did not get to work on the data."** Printed only when no container of another version is running or being restarted: the hop ended before `docker compose up`, or the new container is stopped and never wrote its version. The first way out goes on with the old version: it puts that version back into `.env` if needed, removes the marker and runs `install.sh`, which creates the container of the old version again if another one is there. If the hop had started the container of the new version (the marker then has the line `new_container=started`, or such a container still exists), a line before that command puts the new version on hold, so that the weekly job does not repeat the outage; otherwise nothing is put on hold and the hop can be tried again. The second way out is the rollback.
- If the data is the old version because a restore put it back, and the marker is left over from before that restore (this happens only with a restore made by an earlier version of these scripts), the message says so and prints two lines: one that puts the failed version on hold, one that removes the marker and runs `install.sh`.

### The weekly patch job

`install.sh` installs `gitlab-patch-upgrade.timer` (Sundays 03:30, plus up to 30 minutes; a run missed while the server was off is not caught up). What it does is your choice in `.env`, and `install.sh` refuses to run until you made it:

- `AUTO_PATCH=yes`: installs the newest patch release of the **current minor** version unattended, with the same backup and checks as above. Patch releases are where GitLab ships its security fixes.
- `AUTO_PATCH=no`: upgrades nothing and sends an alert when a patch release is available. You run `sudo ./upgrade.sh --patch-only`.

In both cases the job, unless a state file stops or skips it, first cleans up after a backup run that was killed outright: it removes the unfinished bundle and starts web and background jobs if they were left stopped (see [After a kill or power loss](#after-a-kill-or-power-loss)).

Minor and major upgrades are always manual: read the [upgrade notes](https://docs.gitlab.com/update/versions/) first. A patch-only job can never leave the minor version; when three or more newer minor versions exist, GitLab no longer maintains yours and the job sends an alert on every run.

```bash
systemctl list-timers 'gitlab-*'
sudo journalctl -u gitlab-patch-upgrade.service -e
sudo systemctl disable --now gitlab-patch-upgrade.timer   # switch the job off completely
```

A timer is enabled when `install.sh` first installs it. If that run is killed or fails after it wrote the unit and before it enabled the timer, the next `install.sh` run enables it. After that `install.sh` never re-enables a timer you disabled: it prints a warning instead, and when it is the backup timer its closing text says `NO AUTOMATIC BACKUP` and how to turn it on.

One case cannot be repaired automatically: if the very first `install.sh` run on a server was made with an earlier version of these scripts and was killed at exactly that point, both timers exist and are disabled, which looks the same as timers you disabled yourself. They stay disabled, with the warnings above. Check once with `systemctl is-enabled gitlab-backup.timer gitlab-patch-upgrade.timer`.

For notices of new security releases, subscribe at https://about.gitlab.com/company/contact/ (Security Notices) or watch the [security releases RSS](https://about.gitlab.com/security-releases.xml).

## Backup and restore

A **bundle** is one directory with everything needed to rebuild the instance, here or on another server, except Caddy's certificates, the backup key of an encrypted bundle, and anything kept in external object storage:

```
gitlab-20261026T021500Z-19.5.1-scheduled/
  scheduled_..._19.5.1_gitlab_backup.tar   DB, repositories, uploads, LFS, artifacts, packages, ...
  config.tar.gz                             /etc/gitlab incl. gitlab-secrets.json + SSH host keys
  stack/                                    .env, docker-compose.yml, Caddyfile
  repo-checksums.txt  backup_information.yml
  MANIFEST  SHA256SUMS
```

With `BACKUP_ENCRYPT=yes` the first three are `…_gitlab_backup.tar.gpg`, `config.tar.gz.gpg` and `stack.tar.gz.gpg`, and there is a `SHA256SUMS.gpg`. `MANIFEST`, `repo-checksums.txt` and `backup_information.yml` stay readable: they hold version, host name, domain, row counts, project ids with repository checksums, and GitLab's backup metadata, but no secrets and no content.

```bash
sudo ./backup.sh                  # manual bundle; GitLab keeps serving
sudo ./backup.sh --scheduled      # what the daily timer runs
```

The daily timer starts between 02:15 and 02:45; a run missed while the server was off is caught up after boot.

### Encryption

`BACKUP_ENCRYPT` in `.env` is a required choice:

- **`yes`**: every bundle is encrypted with `gpg` (symmetric, AES-256). The passphrase is the content of `BACKUP_KEY_FILE` (default `/etc/gitlab-backup.key`, owner root, mode 600). `install.sh` creates the key if there is none, tells you so, and asks whether you stored a copy (answering no stops that run; the key stays and later runs do not ask again).
  - **Keep a copy of the key off this server and not next to the bundles** (password manager, printed copy). If the server is lost and you have no copy, every bundle is useless. Nobody can recover it.
  - A backup fails, and alerts, if the key file is missing or readable by others. It never falls back to writing an unencrypted bundle.
  - The archive and the copy of `/etc/gitlab` in each new bundle are decrypted again with the key on the server before the bundle counts as written.
  - On restore, the checksum list must match its encrypted copy. Only someone with the key can produce that, so a bundle that was changed on the backup host is refused.
  - To change the key: replace the key file. Older bundles still need the older key (`restore.sh --key-file`); keep it.
- **`no`**: bundles contain the database and `gitlab-secrets.json` in the clear. Whoever can read a bundle has every secret of the instance, and `SHA256SUMS` only detects accidental damage, not deliberate changes. `install.sh` prints this on every run, and `restore.sh` refuses such a bundle unless you pass `--allow-unencrypted`.

If `BACKUP_ENCRYPT` is missing from `.env` (an installation from before this option), `backup.sh` keeps writing unencrypted bundles and warns on every run until you choose.

### Retention

- `scheduled`, `pre-upgrade` and `unverified` bundles: the newest `BACKUP_KEEP` (default 5) of each kind are kept. `unverified` is the label of daily bundles made while an upgrade is unresolved.
- When the disk is too full for a new backup, older bundles of these three kinds are deleted earlier, down to the newest one of each kind. While an upgrade is unresolved, every backup (the daily one and one made by hand) deletes only `unverified` bundles this way.
- `manual` and `migration` bundles and the `*.pre-restore-*` directories are never deleted automatically. That includes a `manual` bundle made while an upgrade was unresolved; its `MANIFEST` has the line `unresolved_upgrade=<from> -> <to>`, and it takes disk space until you delete it.
- A directory ending in `.partial` is an unfinished bundle. The next run of `backup.sh`, or of `upgrade.sh` without `--dry-run`, removes it, provided no state file or other guard stops that run first.

**Copy bundles off the server.** A backup on the same disk is not a backup. Nothing in this repository does the copying or tells you when it stops working:

```bash
sudo rsync -aH /srv/gitlab/bundles/ backup-host:/backups/gitlab/
```

Bundles are readable by root only, so run this as root: from root's crontab or a timer, after 03:00. On the target, `cd <bundle> && sha256sum -c SHA256SUMS` detects damage, also for encrypted bundles and without the key.

### Restore

`restore.sh`:

- verifies the bundle (checksums; for an encrypted one, that it was sealed with your key) and compares the bundle's `docker-compose.yml` and `Caddyfile` with the local ones;
- writes `.restore-in-progress`, then stops Caddy and GitLab;
- moves existing data aside;
- restores `/etc/gitlab`;
- starts the **exact** GitLab version of the bundle on empty data, not reachable from outside;
- runs `gitlab-backup restore`;
- once that has loaded the bundle: puts the newest version that the restore replaces on hold if it is newer than the bundle's (a rollback), and sets `.upgrade-in-progress` and `.frozen-for-migration` aside if they exist (they describe the replaced instance);
- checks the [restore criteria](#what-counts-as-success), restarting GitLab once in between;
- only then restarts GitLab for service, starts Caddy and, last, removes the marker and the state files it set aside.

`restore.sh` does not install or change the timers. When it succeeds on a server where the timer units are missing, or where `gitlab-backup.timer` is disabled, its last lines say that there is no automatic backup and print the command (`sudo ./install.sh`, or the `systemctl enable` line). `install.sh --restore <bundle>` installs the timers itself.

Before it asks, `restore.sh` says what the restore does to the instance that is here: that an unresolved upgrade is set aside, that a newer version is put on hold (which one: the newest of the version of the data, the version of a GitLab container that is running or being restarted, and the target of an unresolved upgrade that had started its new container; the data is read once more after the container has stopped, and the hold is taken from that), that a freeze for a move **ends**, and whether the bundle was made while an upgrade was unresolved.

Before it writes the marker, `restore.sh` pulls the GitLab image of the bundle's version and the pinned Caddy image, each only if it is not on the machine already. So a rollback works without the registry as long as both are still there (`upgrade.sh` removes the GitLab image of the version it left after a verified hop), and a restore that cannot get an image stops before it has changed anything.

GitLab boots three times during a restore, so expect at least 10 to 15 minutes on top of the restore itself.

Exit status of `restore.sh`:

| Status | Meaning |
|---|---|
| 0 | Restored, verified, GitLab in service, Caddy started. If HTTPS does not answer on this server yet, there is a warning before the success line |
| 10 | Restored, verified, GitLab in service and the marker removed, but **Caddy could not be started**, so nothing is served over HTTPS. The last message says so. Fix the cause it names (usually the `Caddyfile`), then run `sudo ./install.sh`. The daily backup works meanwhile. `install.sh --restore` handles this status itself, see [Install](#install-new-server-new-gitlab) |
| anything else | Not restored, or not verified; see [If a restore fails](#if-a-restore-fails). A declined question, an unknown option and a refused bundle are in this group too, with nothing changed. `restore.sh` never ends with 10 in such a case |

```bash
sudo ./restore.sh /srv/gitlab/bundles/gitlab-<...>           # refuses if data exists
sudo ./restore.sh /srv/gitlab/bundles/gitlab-<...> --force   # replace; old data moved aside
```

| Option | Meaning |
|---|---|
| `--force` | Replace existing data. It is moved to `data.pre-restore-<time>` and `config.pre-restore-<time>`. **Everything written after the bundle was made is not in the restored instance** |
| `--yes` | Do not ask for confirmation |
| `--key-file <file>` | Decrypt with this key instead of `BACKUP_KEY_FILE` |
| `--allow-unencrypted` | Accept an unencrypted bundle. Nothing proves where it came from |
| `--keep-local-stack` | Continue although `docker-compose.yml` or `Caddyfile` differ from the bundle's |

GitLab settings live in `docker-compose.yml`. The bundle's copy is never installed; if it differs from the local file, `restore.sh` prints the difference and stops, because settings missing here (object storage, registry) make GitLab skip that data. Copy over what you need, then use `--keep-local-stack`. Differences that only come from a newer version of these scripts need no action.

Test a restore on a spare VM now and then. It is the only real proof that a backup works, and nothing here does it for you.

### If a restore fails

`restore.sh` stops GitLab and Caddy when it fails, so nothing is served, and `.restore-in-progress` stays. Two exceptions: a restore that was killed outright (`SIGKILL`, power loss) could not stop anything, so its GitLab container may still be running, unreachable from outside (see [After a kill or power loss](#after-a-kill-or-power-loss)); and if stopping the containers is itself what failed, they are still running. `sudo docker compose ps` in the install directory shows it. (A restore that stops before it wrote the marker, because of a bad checksum, a missing `--force`, too little disk space, an image that cannot be pulled or a declined prompt, has changed nothing and leaves no marker.)

The marker records how far the restore got. Each change replaces the file in one step, and a move is noted before it starts and again after it happened, so the file is also right after a kill or a reboot:

| Line | Meaning |
|---|---|
| `bundle=`, `bundle_version=`, `started=` | the bundle being restored |
| `previous_version=` | GitLab version of the data that was here before (`none` if there was none) |
| `retry=` | the command that runs the same restore again, with the options you gave (a path with spaces or other shell-special characters is in single quotes, so the line can be pasted) |
| `old_data=`, `old_config=` | what became of `data/` and `config/` as they were before: `none` (there was none), `in place` (not moved, still there), `moved to <dir>` (moved aside to `<dir>`), or `moving to <dir>` (the run stopped at the moment of the move: it happened if `<dir>` exists, otherwise the directory is still in place) |
| `upgrade_marker=`, `frozen_marker=` | only if the replaced instance had `.upgrade-in-progress` or `.frozen-for-migration`: where that file was set aside (`moving to <file>`, then `moved to <file>`) |
| `stage=` | `preparing`: nothing, or only a part, of the bundle is restored. `verifying`: `gitlab-backup restore` finished, and a check failed or did not run. `verified`: every check passed, but GitLab was not yet healthy in service |

The last message of a failed `restore.sh` run lists the ways out that apply in that state, with the commands and paths filled in. While the marker exists, `sudo ./install.sh`, `sudo ./backup.sh` and `sudo ./upgrade.sh` refuse to run and print the same list, worked out again from the marker and from what is on the disk. After a kill or a reboot, run `sudo ./install.sh` to see it. (A marker written by an earlier version of these scripts has one `aside=` line instead of `old_data=`, `old_config=` and `stage=`; it is read too, and the list then shows every way out with its condition. If an earlier version left `.upgrade-in-progress` or `.frozen-for-migration` in place beside the marker, the accept command names those files too, and a line that puts the rolled-back version on hold is printed before it.) `restore.sh` without `--force` also prints the list when it refuses because of the marker. The ways out:

1. **Fix the cause and restore again.** Always possible: run the `retry=` command. (It does not install timers; on a server that never had them, run `sudo ./install.sh` afterwards, as the last lines of the successful restore say.) Each attempt moves the current (empty or half-restored) `data/` and `config/` aside as well, to `*.pre-restore-<time of that attempt>`. The marker's `old_data=`, `old_config=` and `previous_version=` keep describing what was here before the first attempt, however many attempts follow. Delete the `*.pre-restore-*` directories you do not need once you are done.
2. **Nothing was moved** (`old_data` and `old_config` are `in place`): the instance is what it was before the restore, at most stopped. `sudo rm /srv/gitlab/.restore-in-progress && sudo ./install.sh` puts it back as it was. If it had an unresolved upgrade or was frozen, it still is: `install.sh` then stops at that state file and prints its ways out.
3. **Accept the restored instance.** Only with `stage=verifying`, after reading the findings and the logs in `/srv/gitlab/maintenance-logs/` (for example when the source already had the same missing files), or with `stage=verified`: `sudo rm /srv/gitlab/.restore-in-progress && sudo ./install.sh`. `install.sh` recreates the GitLab container the restore left behind (it would otherwise keep restart policy `no` and SSH on `127.0.0.1`), waits for it to be healthy and starts Caddy. This one command is enough also when the restore was a rollback of a failed upgrade (the failed version is on hold since the bundle was loaded, and `.upgrade-in-progress` was set aside) and when the server was frozen for a move (accepting **ends the freeze**; the message says so, so make sure no other server serves a copy of this data). With `stage=preparing` and the old data moved aside, `data/` holds an empty or half-restored GitLab and the message tells you not to do this. Nothing but that message stops you: removing the marker is your decision.
4. **Go back to the data from before the restore.** Possible when `old_data` or `old_config` names a directory that exists. The message prints the exact commands for the state it finds, with every path that needs it in single quotes; they follow this pattern:
   ```bash
   cd /opt/gitlab-caddy
   sudo docker compose stop gitlab caddy                              # nothing may run while the data is moved
   # for data, and likewise for config, each only if the marker says it was moved:
   sudo mv /srv/gitlab/data /srv/gitlab/data.failed-restore           # only if the restore has made a new data/
   sudo mv /srv/gitlab/data.pre-restore-<time> /srv/gitlab/data
   # only if .env now pins another version than previous_version= (the restore pins the bundle's version):
   sudo sed -i 's/^GITLAB_VERSION=.*/GITLAB_VERSION=<previous_version>-ce.0/' .env
   # only if the marker has upgrade_marker= or frozen_marker=: the state file goes back with its data
   sudo mv /srv/gitlab/.upgrade-in-progress.pre-restore-<time> /srv/gitlab/.upgrade-in-progress
   sudo rm /srv/gitlab/.restore-in-progress && sudo ./install.sh
   ```
   The instance is then what it was before the restore, including an unresolved upgrade or a freeze: `install.sh` stops at that state file and prints its ways out. A version that the restore put on hold stays on hold; the line can be deleted from `/srv/gitlab/.upgrade-hold`.

## Migrating to a new server

1. **Old server:** take the final snapshot.
   ```bash
   sudo ./backup.sh --migrate
   ```
   Web and background jobs are stopped for the dump. Afterwards the **GitLab container is stopped** and the instance is frozen: users get a 502 from Caddy, it stays down across reboots, and the timers skip it. Nothing can be written after the snapshot. Then copy the bundle (the command is printed):
   ```bash
   sudo rsync -aH --info=progress2 /srv/gitlab/bundles/gitlab-<...>-migration root@NEW:/root/
   ```
   For an encrypted bundle also take the backup key to the new server, over a separate channel.
2. **New server:** put this directory there, root-owned (see [Install](#install-new-server-new-gitlab)), without a `.env`, then run:
   ```bash
   sudo ./install.sh --restore /root/gitlab-<...>-migration --key-file /root/gitlab-backup.key
   # unencrypted bundle:  sudo ./install.sh --restore /root/gitlab-<...>-migration --allow-unencrypted
   ```
   The key file must belong to root with mode 600. The first run verifies the bundle, copies `.env` out of it and stops so you can review it (`PUBLIC_IP`, `GITLAB_HOME`, `BACKUP_DIR`). Run the same command again. It installs Docker and installs the key as `BACKUP_KEY_FILE`. While DNS still points at the old server the DNS check then says so and asks whether to continue; answer `y`. `restore.sh` then shows what it is about to restore and asks once more (`--yes` skips that question, not the one about DNS). It restores the bundle on its exact version, verifies it, starts Caddy and enables the timers. HTTPS cannot answer before DNS has moved, so this run ends with a warning about it and still exits 0. If Caddy cannot be started at all (for example because the `Caddyfile` in this directory does not validate), the restored GitLab stays in service and the timers are still installed, but the run ends non-zero; its last message says so and names `sudo ./install.sh` as the command to run once the cause is fixed. If the bundle was made by an older version of these scripts, add `--keep-local-stack` after reading the difference it prints.

   Upgrade afterwards with `sudo ./upgrade.sh`, not during the move.
3. Point DNS at the new server, then run `sudo docker compose restart caddy` in the install directory there so Caddy asks for the certificate right away (it asks when it starts, and after failures only retries with growing pauses). The SSH host keys are restored, so users see no host-key warning.
4. To abort before the DNS switch and serve from the old server again: `sudo rm /srv/gitlab/.frozen-for-migration && sudo ./install.sh` there.

The scripts put the frozen old server back into service only through the command in step 4 or through a restore on it. A restore there (`restore.sh`, `install.sh --restore`) ends the freeze, and says so before it asks: do that only if the old server is to serve again. If `sudo ./install.sh` on the frozen server reports that the GitLab container is running (a `--migrate` run that was killed before it stopped it, or a container started by hand), run the `sudo docker compose stop gitlab` it prints: what is written to a running frozen instance is not in the migration bundle.

`sudo ./backup.sh --migrate --keep-running` takes the same quiesced snapshot but starts web and jobs again and does not freeze; whatever is written afterwards is not in the bundle.

## Operations cheat-sheet

Run these in the install directory. `docker compose` needs `sudo` there, because `.env` is readable by root only.

```bash
sudo docker compose ps                                   # status / health
sudo docker compose logs -f gitlab                       # GitLab logs
sudo docker compose logs -f caddy                        # TLS / ACME issues
sudo docker compose exec gitlab gitlab-ctl status
sudo docker compose exec gitlab gitlab-rake gitlab:env:info
sudo ./install.sh --redeploy                             # apply changes in docker-compose.yml, Caddyfile, or container settings in .env
sudo ./notify.sh --test                                  # test the alert channel
sudo tail /var/log/gitlab-maint-alerts.log               # past alerts
```

To change GitLab settings (SMTP, registry, etc.), edit `GITLAB_OMNIBUS_CONFIG` in `docker-compose.yml`. To change the proxy, edit the `Caddyfile`. Then run `sudo ./install.sh --redeploy`. The same command applies a changed `GITLAB_DOMAIN`, `GITLAB_SSH_PORT` or `TZ` from `.env`. In this order, it:

1. runs the same checks as every `install.sh` run (state files, versions, mounts, the version of a running GitLab container). It refuses on a frozen instance, after an unresolved upgrade or restore, and beside a running or restarting GitLab container of another version than `.env` pins;
2. runs `docker compose up` for GitLab. Compose recreates the container if its part of `docker-compose.yml` or one of its `.env` values changed (GitLab is then down for a few minutes). If nothing changed, the container keeps running untouched, and web and background jobs are started if they were stopped;
3. waits until GitLab is healthy, and checks that the container and the data are of the pinned version. If it is not healthy after 30 minutes, or the container exits and is restarted twice while the script waits, the run stops here with an error and Caddy is not touched;
4. pulls the pinned Caddy image if it is not on the machine and validates the `Caddyfile` with it. If either fails, the running Caddy is left exactly as it is; the run still rewrites the timers and ends non-zero;
5. creates the Caddy container anew, **every time**, whether or not anything changed. This is what puts a changed `Caddyfile` into effect: Compose does not look at the content of a mounted file, and a running container keeps the file it was started with. HTTPS is down for the few seconds this takes;
6. checks that HTTPS answers on this server, and ends non-zero with a warning if it does not.

A plain `sudo ./install.sh` validates the `Caddyfile` but does **not** apply a changed one, and it does not recreate a running GitLab container; its output names `--redeploy` for both. The one exception is a container left behind by a restore that was accepted by hand (see [If a restore fails](#if-a-restore-fails)): that one is recreated for service. A container that has restart policy `no` and SSH on `127.0.0.1` because you wrote both into `docker-compose.yml` is not taken for such a leftover. It replaces a running Caddy only if Caddy's section of `docker-compose.yml` (its `image:` line, for example) or its `.env` values (`GITLAB_DOMAIN`, `ACME_EMAIL`) changed. So to update Caddy, change its `image:` line (version and digest) and run `sudo ./install.sh`, with or without `--redeploy`.

A hand-typed `sudo docker compose up -d` also applies changed settings in `docker-compose.yml` and `.env`, but it runs none of the guards, and it does not apply a changed `Caddyfile` either. `sudo docker compose restart caddy` makes Caddy read the current `Caddyfile` without validating it first: if the file is wrong, Caddy does not come back up.

Run the scripts and any `docker compose` command with `sudo`, not from a root shell that has `GITLAB_HOME`, `GITLAB_VERSION` or `COMPOSE_*` variables exported for other purposes; the scripts drop these variables (everything in `.env.example` and every `COMPOSE_*`) before they call Docker, a hand-typed `docker compose` command does not. Other Docker variables such as `DOCKER_HOST` or `DOCKER_CONTEXT` are passed on unchanged.

## What is not covered

- **Loss of the disk or the server.** Copying bundles off the server, and noticing when that copy stops, is up to you.
- **Loss of the backup key** with `BACKUP_ENCRYPT=yes`: the bundles cannot be decrypted by anyone.
- **Restore testing.** No script restores a bundle to prove it works. Backup-time checks cover the archive's structure and integrity, not whether GitLab can load it.
- **Replay of an old bundle.** An encrypted bundle proves it was made with your key, not that it is the newest one. Check the creation time `restore.sh` shows.
- **Someone who already has root, or write access to the install directory.** The ownership check keeps `install.sh` from setting up root timers in a directory others can write to, and stops later runs if permissions drift. It cannot stop someone who can already change the scripts.
- **The GitLab image itself** is pulled by tag from Docker Hub over TLS, not by digest, and the release list and required stops come from Docker Hub and gitlab.com. With `AUTO_PATCH=yes` whatever those sources serve as the next patch release is started. `AUTO_PATCH=no` keeps a person in between.
- **Manual `docker compose` commands** bypass the scripts' guards. `pull_policy: never` and `create_host_path: false` stop the two worst cases (new image, missing data directory), but if an image for a hand-typed `GITLAB_VERSION` is already on the machine, `docker compose up -d` will start it.
- **Wikis, snippets and design repositories** are covered by the archive integrity check and by the restore log scan, but not by the per-repository comparison after a restore (GitLab has a checksum task for project repositories only).
- **A repository that Gitaly itself records as empty or missing at backup time although it has content.** The backup check trusts the manifest for which repositories have a bundle. For project repositories the comparison after a restore would show it; nothing at backup time does.
- **Files missing after the restore of an online bundle** are reported, not treated as a failure (see "False alarms, and what is only a warning" under [What counts as success](#what-counts-as-success)).
- **Tables other than the 11 counted ones**, and changed content inside a row: row counts detect missing rows, not altered ones.
- **The time the checks take on a large instance.** Every backup runs `gitlab:check` and `gitlab:doctor:secrets` (the latter reads every encrypted row), decompresses the database dump once more, and starts one small process per compressed file, repository manifest and repository bundle in the archive (a few per project). An online backup runs `gitlab:git:checksum_projects` twice, a quiesced one once (one Gitaly call per project each time). A `--migrate` or pre-upgrade backup also reads every artifact, LFS object and upload once, during its downtime, and a restore does the same.
- **Object storage.** If you configure external object storage, its contents are not in the bundle (GitLab's backup skips them); back it up separately.
- **Host shutdown.** `stop_grace_period: 5m` applies to Compose commands. On host shutdown systemd may give Docker less time.
- **Alerts when the server is down** or cannot reach `ALERT_URL`.
- **Free space** is estimated before a backup or restore; a disk that fills for another reason during the run still fails it (the run then fails cleanly and alerts).
- **Downtime.** Every upgrade hop and every restore takes GitLab offline.

## What has not been tested on a real instance

The scripts were exercised in a sandbox in which these commands were replaced by stand-ins: `docker`, `systemctl`, `curl`, `apt-get`, `dpkg`, `dpkg-query`, `snap`, `df`, `dig`, `ip`, `ss`, `ufw`, `jq`, `hostname`, `logger`, `wall` and `sleep` (which returns at once and only moves a counter that the Docker stand-in uses as its clock, so no wait or timeout ever ran its real length). `gpg` and `mv` were the real programs behind a wrapper that can damage a file or kill the calling script on purpose. So the real `jq` never ran: the three `jq` filters in `upgrade.sh` and `lib.sh` (the tag names and the next-page link of Docker Hub's answer, the Compose project name) were only checked against a stand-in that knows exactly those three. The stand-in for Docker follows the Compose documentation: `up` leaves a running container whose service is unchanged alone, `restart` does not apply configuration changes, and a stopped container stays stopped across a reboot. Its GitLab container starts in the order of the GitLab 19.5.1 image's own start script and recipes (upgrade-path check, configuration, `VERSION` written, migrations, services, health-check settings file), can fail or hang at each of these points, is restarted under `unless-stopped` when it exits, and reports Docker's health as the image defines it. All of that was written from the sources, not observed. Real were: `bash`, `tar`, `gzip`, `gpg`, `git` bundles, `sha256sum`, `flock`, `awk`, `sed` and the other coreutils, `systemd-analyze verify` on the generated units, and `caddy validate` on the `Caddyfile`. Not tested against the real thing:

- `jq` (see above), `dig`, `ip`, `ss`, `ufw`, `logger` and `wall`: what the scripts make of their real output (the DNS check, the port check, the ufw note, the journal entry of an alert).

- A real `gitlab-backup create` or `restore`, and the exact wording of GitLab's output that the scripts parse (restore failure markers, `gitlab:check`, `gitlab:doctor:secrets`, the artifacts/LFS/uploads checks, `gitlab:git:checksum_projects`). The markers were taken from the GitLab 19.5.1 source; other versions may word things differently, which can cause a false alarm or a missed failure.
- The layout of repositories inside a real backup archive, and the text of Gitaly's manifests (`empty = …`, `non_existent = …`, `bundle_path = …`), taken from the Gitaly 19.5.1 source. The stand-in writes them as that source does; no real `gitaly-backup` was run. A manifest the scripts cannot read is a warning.
- The database dump of a real `pg_dump`: the row counter relies on `COPY <schema>.<table> (…) FROM stdin;` blocks closed by `\.`, and on `ALTER TABLE ONLY <parent> ATTACH PARTITION <partition>` lines for partitioned tables. A table it does not find falls back to the count of the running database.
- Whether the repository checksum of a quiesced bundle is identical after a real restore (the restore fails if it is not), and whether `gitlab-backup restore` prints SQL errors between `BEGIN ERRORS` and `END ERRORS` on a healthy instance (the restore fails if it does).
- The `docker inspect` fields (`HostConfig.RestartPolicy.Name`, `HostConfig.PortBindings`) by which `install.sh`, `backup.sh` and `upgrade.sh` recognise a container left by an unfinished restore. If they read differently on a real Docker, the worst case is a backup or upgrade run that refuses with that message until `sudo ./install.sh` has been run.
- That the label `com.docker.compose.config-hash` of a container equals what `docker compose config --hash gitlab` prints for an unchanged configuration. The scripts use this only to tell a compose file edited by hand to restart policy `no` **and** SSH on `127.0.0.1` from a leftover of a restore. If the two differ on a real Compose, or one cannot be read, such a hand-edited container is treated as a leftover: `backup.sh` and `upgrade.sh` refuse it and each plain `install.sh` recreates it. A compose file with only one of the two settings, or none, is not affected.
- **Everything the scripts assume about the start-up of a real GitLab container.** These are the assumptions behind "healthy", behind the version of the container, and behind the ways out after a failed hop:
  - that `/opt/gitlab/etc/gitlab-healthcheck-rc` does not exist in a new container until its first configuration run has completed, exists from then on in that container, and that `/opt/gitlab/bin/gitlab-healthcheck --fail` then succeeds only if GitLab's web service answers. If the file or the program is somewhere else in a real image, every wait of every script ends with "GitLab did not answer in time" although GitLab is up: nothing is damaged, but no script succeeds. `sudo docker compose exec gitlab sh -c '[ -f /opt/gitlab/etc/gitlab-healthcheck-rc ] && /opt/gitlab/bin/gitlab-healthcheck --fail --max-time 10'; echo $?` on a running instance must print `0`;
  - that GitLab writes `gitlab-rails/VERSION` into the data before it migrates the database (so data that still carries the old version, with no container of the new version running, was not migrated by the new version);
  - that `docker inspect -f '{{.Config.Image}}'` prints the image reference with its tag (`gitlab/gitlab-ce:X.Y.Z-ce.0`) for a container created by Compose, and `{{.State.Status}}` prints `running`, `restarting`, `exited`, `created`, `paused` or `dead`. A state the scripts do not know counts as running;
  - that a container that exits during its start-up is restarted by Docker under `restart: unless-stopped`, and that `docker compose stop gitlab` ends such a loop and keeps the container stopped, also across a reboot;
  - that `docker compose up -d gitlab` replaces a stopped container whose image differs from the pinned one, and starts a stopped one whose configuration is unchanged. `install.sh` checks the result (version of the container, version of the data) before it says "GitLab is up", so the worst case of a wrong assumption is a refusal;
  - how long a real `docker compose stop gitlab` takes during a start-up, and whether that start-up completes first (the scripts allow for both and look at the disk only afterwards).
- What `docker inspect` reports as health for a stopped container. The scripts look at the container's state first, so a stopped container is "not running" whatever its last health was.
- What happens to a `gitlab-backup create` inside the container when the script that started it is killed (only the Compose client that started it is killed with the script). The cleanup of leftovers by the next run does not depend on it.
- `docker image inspect` on the Caddy reference with tag and digest (`caddy:<version>@sha256:…`), by which the scripts decide that the image is already there. If a real Docker does not find it that way, every `install.sh` run and every restore asks Docker to pull it again (which downloads nothing) and needs the 512 MiB free.
- Whether `gitlab:check` is already clean right after GitLab is healthy; if not, a restore or hop fails with a false alarm that you accept by hand.
- Real Docker Compose behaviour for `pull_policy: never`, `create_host_path: false`, the `restart` override, log rotation, and `up -d --force-recreate`; these follow the Compose documentation.
- That a Caddy container created anew reads the `Caddyfile` as it is at that moment. This rests on Docker resolving a bind mount when a container starts. That a running container keeps the old file after an editor replaced it was confirmed with a plain Linux bind mount, not with Docker.
- `docker compose ps -q --status running gitlab` printing the same container id before and after a `docker compose up` that changed nothing. `install.sh --redeploy` uses this to decide whether to start web and background jobs. If the ids differ on a real Docker, they are not started and the run ends after 30 minutes with "GitLab is not healthy"; a plain `sudo ./install.sh` then starts them.
- systemd running the timers, `OnFailure=` firing, and the snap Docker unit name.
- Caddy obtaining a certificate, and the Caddy image digest pulling on a server.
- A real upgrade hop, a reboot in the middle of a restore or hop, and behaviour on Ubuntu 22.04 and 24.04 (development happened on another release, without Docker).
- Installing packages and Docker.
- A `GITLAB_HOME`, `BACKUP_DIR`, bundle path or install directory with spaces or shell-special characters. The scripts quote such paths in what they run and in the commands they print, and the sandbox tests ran the printed commands as printed, but Docker Compose, systemd and GitLab were never given such a path. `install.sh` refuses an install directory with characters other than letters, digits, space and `. _ / @ + , -`; `.env` values cannot contain `$`, backticks or backslashes. Plain paths are the safe choice.

Do one full cycle on a spare VM before trusting it: install, backup, restore the bundle on a second VM, one upgrade hop, and `sudo ./notify.sh --test`.

## Notes and choices

- **Docker instead of the native `.deb`:** the version is one line in one file, the host OS stays clean, and both services run the same way. Rolling back an upgrade is **not** a tag change: it is a restore of the pre-upgrade bundle with `restore.sh`.
- **Git SSH runs on port 2222** so the host's own sshd keeps port 22. To serve git on 22, move host sshd to another port first, then set `GITLAB_SSH_PORT=22` in `.env` and run `sudo ./install.sh --redeploy`.
- **Fixed subnet `172.30.0.0/24`:** GitLab trusts `X-Forwarded-For` only from Caddy's address `172.30.0.2`, so logs and rate limits see the real client IPs. If the subnet collides with an existing network, change it together with both addresses in `docker-compose.yml`.
- **Container Registry / Pages:** disabled by default. To enable the registry, add `registry_external_url 'https://registry.domain.com'` with `registry_nginx['listen_https']=false` and `registry_nginx['listen_port']=5050`, then add a second site block to the `Caddyfile` (the name needs its own DNS record) and run `sudo ./install.sh --redeploy`, which applies both files:
  ```
  registry.domain.com {
  	reverse_proxy gitlab:5050
  }
  ```
- **gpg rather than age** for bundle encryption: `gnupg` is in Ubuntu's main repository on both releases; `install.sh` installs it when `BACKUP_ENCRYPT=yes`.
