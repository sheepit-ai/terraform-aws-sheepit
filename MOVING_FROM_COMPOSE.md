# Moving a Docker Compose install to this module

This runbook moves a running Docker Compose install (one host, bundled Postgres) onto this module
(ECS on EC2, managed Postgres on RDS, managed Redis). It is written for the platform team that owns
the AWS account and the infrastructure repository. Read it to the end before you start; the
[README](README.md) has the detail behind each step.

> **Status.** Each step below was checked against the shipped scripts and the module. The
> procedure as a whole has not yet been rehearsed on a real ECS cluster. Run it on a staging copy
> first, or run it together with Sheepit.
>
> **Scripts.** The compose host's checks are scripts in the install directory (`sheepit-cutover-check`,
> `sheepit-move-to-managed`); the snapshot is `scripts/snapshot-rds.sh` in this module. Each step
> says which to run, and each script names what failed and exits with its own code.

## 0. The one rule

**From the module's first `terraform apply` on, nothing from the compose install may write to
the managed database, and the compose install is not a rollback any more.** That apply migrates
the database with the old-code guard turned off (README, "First install on ECS"), and the ECS
worker service (`<prefix>-worker`) starts at once and runs the schedulers, so it writes without any
request reaching it. Everything before that apply can be undone by restarting compose. Everything
after it is rolled forward, or restored from the snapshot you take in step 5.

| Phase                                    | Site     | Undo                                               |
| :--------------------------------------- | :------- | :------------------------------------------------- |
| 1-2 Prepare (no downtime)                | up       | nothing to undo                                    |
| 3-5 Move the data, check, snapshot       | **down** | start compose again (section 9.1)                  |
| 6 First apply                            | **down** | **none on compose.** Roll forward or restore (9.2) |
| 7-8 Traffic and smoke test, decommission | up (ECS) | roll forward or restore (9.2)                      |

**Downtime** runs from the stop in step 3 until the ECS tasks are healthy and traffic reaches them
in step 7. It is the move (dump, restore, verify), plus the snapshot wait (step 5; up to about an
hour on a large database), plus the first apply. Time a `backup once` on the compose host to size
the dump, and plan a window several times the sum.

## 1. Prepare the AWS side (no downtime)

Do all of this before the window.

1. **Managed services.** An RDS Postgres 17 or newer instance or cluster, with an **empty** database
   created as the master user, and a managed Redis. The master user must not be a superuser and must
   not have `BYPASSRLS` (RDS never grants either). Details: the release bundle's install runbook
   (`README.md` in the compose install directory), "Moving an existing install to managed Postgres".
2. **Secrets.** Every secret except the database and Redis ones is copied from the compose host's
   `.env` into Secrets Manager **exactly as it is**
   ([Moving an existing compose install](README.md#moving-an-existing-compose-install)). The five
   database and Redis secrets point at the managed services instead, and each comes from one place in
   the target env file (`.env.managed`, step 2.2):
   - `database_url_bypass_rls` and `migrate_database_url` are the **owner** (master) URLs, built from
     `POSTGRES_USER` and `POSTGRES_PASSWORD`;
   - `database_url` is the app-role URL (user `goatech_app_login`), and `postgres_app_password` is its
     password: both use `POSTGRES_APP_PASSWORD`;
   - `redis_url` is `REDIS_URL`.

   Build the two URLs in the shapes `database_url_formats` prints
   ([Secrets](README.md#secrets)). A wrong one fails only when the tasks start, after downtime has
   begun, so check them against the env file before the window. **For a section 10 install there is no
   `.env.managed`: read the five from `.env`**, which already points at the managed services. Do not generate new values
   for the rest: `SHEEPIT_ASSIGNMENT_TOKEN_KEYRING`, `MFA_ENCRYPTION_KEY` and the Class A
   secrets must be the compose values, or SDK configs in the field and enrolled MFA stop working, and
   the Class A secrets can never be rotated. The keyring goes in `optional_secret_arns`;
   `bump-tfvars.sh` does not add it, and the plan refuses a 0.7.0-or-newer release without it.

3. **Images.** Push the release into your ECR repositories with `push-release-tar.sh`
   ([Getting the images into your registry](README.md#getting-the-images-into-your-registry)).
   Choose the flag from the version the compose host runs (`grep '^SHEEPIT_VERSION=' .env` there):
   - the same release on ECS: `--no-installed-version`;
   - a newer release on ECS: `--installed-version <the compose release>`;
   - compose is **below** the target release's `from.supported` floor (the `upgrade-plan.json` shipped
     with the release files; the [Upgrading](README.md#upgrading) lineage check refuses it): either
     upgrade compose to a supported release first, or move on the release compose runs, with
     `--no-installed-version`. Never use that flag to jump the database to a newer release.

   Never push a release lower than the one compose runs: the database schema is already at that
   release, and nothing checks this on the first-install path.

4. **The infrastructure change, not merged.** Prepare the merge request that adds the module, the
   listener rule(s), `optional_secret_arns`, and the release file. Write the release file with
   `bump-tfvars.sh --file <the tfvars file> --env release.env --mode first-install` on a branch, and
   keep **one** tfvars file that sets `image_version` (README, "First install on ECS"). Run
   `terraform plan` from the branch to catch errors now. **If your pipeline applies on merge, the
   merge is step 6: do not merge before then.**

   This runbook assumes the module's own task definitions. If you write your own instead, every
   task that runs the API must start it only after `migrate` exits successfully (`dependsOn`
   `migrate` with condition `SUCCESS`, as the module does). Otherwise the API can start on a
   database whose latest stages have not been applied, and requests that need them fail with a
   500 (for example creating an experiment).

5. **Load balancer and DNS.** Decide how traffic reaches the ECS edge: a listener rule on an
   existing ALB, plus the DNS change (or listener change) that sends the install's hostnames to it.
   Lower the record's TTL now, at least one old TTL before the window, so step 7 takes effect quickly.

## 2. Prepare the compose host (no downtime)

1. **Disarm the updater.** An "Update now" request, or anyone running `sheepit-upgrade run`, brings
   compose's `api` and `web` back up on the bundled database (`up -d --wait` on `compose.byoc.yml`),
   and neither `sheepit-move-to-managed` nor the updater takes the other's lock. Either remove the
   updater:

   ```sh
   sudo ./sheepit-upgrade install-updater --remove
   ```

   or set `SHEEPIT_UPDATER=off` in `.env`, which refuses every request without removing anything.
   Then run:

   ```sh
   ./sheepit-cutover-check --prepare
   ```

   It exits 0 when no update is armed or running (exit 10: the updater is armed, 11: its service is
   running, 12: `.sheepit-upgrade.lock` exists) and names every failure. If the lock exists, an
   upgrade is running or died: wait for it, or read `./sheepit-upgrade status --to <version>`; do not
   remove the lock by hand. From here until you decommission the host, nobody runs
   `sheepit-upgrade run` or `sheepit-upgrade rollback` on it.

2. **Write the target env file**, `.env.managed`, from `.env` with the database and Redis settings
   pointing at the managed services (the install runbook lists the keys). Keep it beside `.env`.
   **Never copy it over `.env`**: the compose `.env` must keep pointing at the bundled database, so
   that restarting compose (section 9.1) can only ever reach the bundled data.
3. **Dry run the move:**

   ```sh
   ./sheepit-move-to-managed --target-env .env.managed --dry-run
   ```

   If the install uses an env file other than the default `.env`, add `--env-file <that file>` here and in
   step 3, and use that file wherever this runbook says `.env`. The dry run exits 0 when every check
   that needs nothing stopped passes. It does not check the Redis drain (exit 15); that runs after
   the stop.

   **Exit 10** means the source is not a bundled install the command can move. If `.env` already
   has a `POSTGRES_HOST` other than `postgres`, the install moved to managed Postgres earlier: follow
   section 10 instead of step 3.

## 3. Move the data (downtime starts)

Without `--switch`, always:

```sh
./sheepit-move-to-managed --target-env .env.managed
```

The command stops compose's `api`, `web` and `backup` (the proxy stays up and serves errors),
refuses (exit 15, and restarts them) if any Redis stream or dead-letter queue still holds
undelivered work, then dumps, restores and verifies. Redis is not copied; the drain check is what
makes that safe.

When it ends, it prints two commands for bringing compose up on the managed database. **Ignore
them**: they are for staying on compose. `api`, `web` and `backup` stay stopped, and their
`unless-stopped` restart policy keeps them stopped across a reboot.

It also writes `.sheepit-moved-to-managed` in the install directory (the target host, the version
and the time; no password). While that file exists `sheepit-upgrade` (`preflight`, `run`,
`rollback`) and the updater refuse, because `.env` still names the bundled database, which is now a
stale copy. Step 4 requires it, and `./sheepit-move-to-managed --abandon` (section 9.1) is the only
thing that should remove it. A `--dry-run` or a failed run writes none.

Any exit from 20 to 22 restarts the source stack on the bundled database. Empty the target
database before running the command again (exit 12 otherwise), and start again from step 3.

## 4. Check there is no writer

On the compose host:

```sh
./sheepit-cutover-check --target-env .env.managed
```

(With a non-default env file, add `--env-file <that file>`.) It changes nothing, runs every check and
prints one line per failure, then a summary naming all of them. It exits 0 only when:

- the updater is not armed (`sheepit-updater.path` is not enabled or active, or `SHEEPIT_UPDATER` in
  `.env` is something other than empty or `on`) and `sheepit-updater.service` is not running;
- `.sheepit-upgrade.lock` does not exist;
- no compose `api`, `web`, `backup` or `migrate` container is running, restarting or paused (a
  one-off `run` container included);
- on the managed database, the role has `pg_read_all_stats` (on RDS, grant it from the master user,
  or other roles' sessions are hidden) and no other client session is connected. Postgres's own
  background workers are not counted;
- the Redis ingest streams and their dead-letter queues are drained (Redis is not copied, so an entry
  written after the move's own check would be lost); for a dead-lettered entry it prints the
  `reconcile-ingest` commands;
- the move marker from step 3 exists and names the target host.

Otherwise the exit code is the first failed check's: 10 updater armed, 11 updater service running,
12 upgrade lock, 13 compose writer, 14 database sessions or access, 15 Redis not drained, 16 marker
missing. Fix what it names and run it again; **do not go on to step 5 until it exits 0.**
It also prints how many rows `ingest_quarantine` holds; they are durable in Postgres and travel with
the database, so that number is for information and never fails the check.

## 5. Snapshot the managed database

Take the snapshot **after** step 4 and **before** step 6. It is the only copy of the moved data
from before ECS writes to it. The script skips a zero-downtime-eligible release unless you add
`--always`, which this snapshot needs, so run it from this module's directory with the `release.env`
of step 1.3:

```sh
sh scripts/snapshot-rds.sh --env release.env --identifier <instance> --kind instance \
  --always --out snapshot.env
```

`--kind cluster` and the cluster identifier for Aurora. It creates `sheepit-pre-<identifier>-<version>-<time>`,
polls until it is `available` (up to 120 checks 30 seconds apart; raise `--max-polls` for a very large
database) and writes the name to `snapshot.env` as `SHEEPIT_SNAPSHOT_ID`. It exits non-zero on any
doubt: no `aws` CLI, an existing snapshot of that name, a failed create, a snapshot that is
`failed`, or one not `available` in time. Keep `snapshot.env`. A re-run takes a second snapshot;
keep the newest one that followed a passing step 4.

## 6. The first apply (point of no return)

Re-read section 0. Then merge the step 1.4 change and apply it. The apply creates the edge and
worker services; each task runs `migrate` first and starts the API only when it succeeds. Wait until:

- both services reach a steady state (`aws ecs describe-services --cluster <cluster>
--services <prefix>-edge <prefix>-worker`, `runningCount` equal to `desiredCount`, one deployment
  each, `rolloutState` `COMPLETED`);
- the edge target group(s) report every target healthy (`aws elbv2 describe-target-health
--target-group-arn <arn>`); the dashboard target group checks `/api/health/serving`.

A failing `migrate` stops the task before the API starts. On this first deployment there is no
earlier version for the circuit breaker to roll back to, so the service keeps failing to start
tasks. Read the `migrate` container's log in CloudWatch before you change anything.

## 7. Send traffic to ECS (downtime ends)

Apply the DNS or listener change from step 1.5. Until it takes effect, clients still reach the
compose host's proxy, which serves errors; no data reaches the bundled database, because `api` is
stopped.

Then smoke test from a client: sign in to the dashboard, open a project, and confirm a test event
from an SDK appears. Then stop the compose proxy:

```sh
docker compose --env-file .env -f compose.byoc.yml stop proxy
```

The traffic change itself can be reverted, but reverting it is not a rollback: it only sends
clients back to a stopped stack. See section 9.2.

## 8. Decommission the compose host (later)

Keep the host and its `pgdata` volume until you are sure you will not need them, at least until
the next release has been applied on ECS. Then stop the remaining services:

```sh
docker compose --env-file .env -f compose.byoc.yml stop postgres redis
```

**The bundled database is a stale copy (from step 3, or for section 10 from the earlier move) and
must never be started as the install again**, except by the last-resort rollback in 9.2 option 3,
which accepts losing everything written on ECS. Never run `docker compose down -v` on the host while you might still want that copy. Leave
`.sheepit-moved-to-managed` in place: it is what stops `sheepit-upgrade` and the updater from starting
that stale copy.

## 9. Rolling back

### 9.1 Before step 6 (abandon the move)

```sh
./sheepit-move-to-managed --abandon --target-env .env.managed
```

**The real gate is that the module has not been applied** (step 6): the command cannot see that, and a module
scaled to zero tasks has no database sessions either, so its session check cannot see an ECS module that was applied with zero tasks. Confirming that no `terraform apply` happened, or that every service is at desired count 0, is your attestation, not something the command verifies. `--target-env` (required) adds guards that catch the
common mistakes: it refuses (exit 10) if the marker's target host, port, database, compose project, version or
install directory differ from this install and `--target-env`, if the role lacks `pg_read_all_stats` (measured on PostgreSQL 17.11: without it another role's session row has its `backend_type` and `state` NULL, so the command's `client backend` count reads 0 whatever is connected), or while any client session is connected to the managed database. `--yes` skips
the prompt. It always reads the install's own `.env` and refuses `--env-file` (exit 2), so a pre-move copy
of `.env` cannot stand in for the live one. It also refuses (exit 10) unless
`.env` still names the bundled database (`POSTGRES_HOST` unset or `postgres`): if someone copied the
managed env over it, restore the bundled `.env` first. Otherwise it starts the bundled `postgres`, `redis`,
`api`, `web` and `backup` and removes `.sheepit-moved-to-managed` only after the `postgres` healthcheck reports healthy and `api` answers
`/health/serving` (up to `SHEEPIT_ABANDON_WAIT_SECONDS`, default 120); if the stack does not come up (exit 20) or is not
confirmed serving in time (exit 24) the marker stays. The bundled database was never written to, so nothing is lost. Re-arm the updater
(`sudo ./sheepit-upgrade install-updater`, or remove `SHEEPIT_UPDATER=off`). Before you try the move again,
drop and recreate the managed database empty (the move exits 12 on a target that is not empty), and make
sure the module has not been applied.

### 9.2 After step 6

Compose is not a rollback. In order of preference:

1. **Roll forward.** Fix the cause on ECS. There is no earlier ECS release to go back to after a
   first install; once a later release has been applied, README "Rolling back an upgrade" applies.
2. **Restore the step 5 snapshot**, only if the first apply's migration damaged data. A restore
   creates a new RDS instance, which you point the module at. **Every write made on ECS since the
   apply is lost**, including events ingested since step 7.
3. **Back to compose, last resort. Not for a section 10 install**, whose bundled copy is older than
   everything on the managed database: for that install, option 2 is the last resort. Everything
   written on ECS since the apply is lost, and the managed copy can no longer be used:
   1. set `maintenance_stop = true` and apply; wait until the two "no task" checks in
      [Upgrading](README.md#upgrading) come back empty for both services;
   2. revert the traffic change;
   3. start compose on the bundled database, proxy included (step 7 stopped it, and `--abandon`
      starts only the data services, `api`, `web` and `backup`). `--abandon` checks the 9.1 guards
      (the tasks are stopped, so no session remains), starts the bundled `postgres` and `redis` first
      (step 8 may have stopped them), and removes the move marker:

      ```sh
      ./sheepit-move-to-managed --abandon --yes --target-env .env.managed
      docker compose --env-file .env -f compose.byoc.yml up -d proxy
      ```

      Re-arm the updater as in 9.1.

   To move again later, drop and recreate the managed database empty and start from step 3. The
   release file now holds a release, so `--mode first-install` refuses it: with the file still at
   `maintenance_stop = true`, use `--mode step-two` for a release that is not zero-downtime
   eligible, or `--mode single` (which also sets `maintenance_stop = false`) for one that is.

## 10. An install already on managed Postgres

If the compose install moved to managed Postgres earlier (a `--switch` move, so `.env` points at
RDS and the move exits 10), the module uses that same database, and there is no data to move:

- The bundled `pgdata` on that host is a stale copy from the earlier move. **Never roll back to
  it.** Neither 9.1 nor 9.2 option 3 applies. Before step 6 the undo is starting compose again on
  the managed database:

  ```sh
  docker compose --env-file .env -f compose.byoc.yml -f compose.managed.yml up -d api web backup
  ```

  After step 6, the last resort is restoring the step 5 snapshot (9.2 option 2).

- Its Redis is the `REDIS_URL` in `.env`, not the bundled `redis` service. Nothing is moved, so
  anything still on its streams or dead-letter queues when the ECS stack takes over is not
  processed by compose any more. `sheepit-cutover-check` (below) reads all three streams and their
  dead-letter queues from the `api` image with the app's own Redis client and the TLS settings the
  API uses, and refuses (exit 15) unless each is drained. For a dead-lettered entry it prints the
  `reconcile-ingest` commands the install README gives ("Reconciling an install that switched from
  `redis_stream`"); run them with the stack up, then stop the writers again.
- Skip step 1.1 (the database is the live one, not an empty one) and step 3 (nothing to move, so there
  is no marker). Run steps 1.2 to 1.5 and 2.1, then stop the writers yourself:

  ```sh
  docker compose --env-file .env -f compose.byoc.yml -f compose.managed.yml stop api web backup
  ./sheepit-cutover-check
  ```

  Without `--target-env` the check runs against `.env`, which already points at the managed
  services; it runs the writer, session and Redis checks of step 4 and needs no marker. Then steps 5,
  6, 7 and 8.
