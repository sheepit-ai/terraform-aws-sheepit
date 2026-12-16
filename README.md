# sheepit-app — Sheepit on ECS with EC2 capacity (Terraform / OpenTofu)

Runs Sheepit as two ECS services on a cluster you already operate. It provisions the application
only. The cluster, capacity provider, VPC, subnets, security groups, load balancer and listeners,
Postgres, Redis, secrets, KMS keys, WAF, VPC endpoints and backups are yours, and enter as inputs.

Requires Terraform or OpenTofu 1.6 or newer and the `hashicorp/aws` provider 5.x or 6.x. Both
binaries and both provider majors are checked in CI (`scripts/check.sh`).

> 🔴 **Not yet proven on a real AWS account.** Every check in this directory runs against a
> mocked provider. The first apply against a real cluster is the T-C rehearsal; until it has
> passed, treat this module as a preview.

## Using this module

The module is published on its own, with no other Sheepit source, at
[`sheepit-ai/terraform-aws-sheepit`](https://github.com/sheepit-ai/terraform-aws-sheepit), tagged
`v<version>` for every Sheepit release. Pin the tag of the release you run, the same version you
pass as `image_version`. A published tag is never moved or deleted.

```hcl
module "sheepit" {
  source = "git::https://github.com/sheepit-ai/terraform-aws-sheepit.git?ref=v0.10.0"
  # inputs below
}
```

## What it creates

```
            your ALB listener (dashboard host)       your ALB listener (SDK host, optional)
                     | rule -> TG <prefix>-dashboard            | rule -> TG <prefix>-sdk
                     v   HTTP 8080, health /api/health/serving   v   HTTP 8081, health /_sheepit/proxy-health
 ┌─ service <prefix>-edge ── desired 2, rolling 100/200 (max adjustable), circuit breaker ────┐
 │  task (awsvpc, one per instance, spread across AZs)                                        │
 │    postgres-ca ─> migrate ─> api[SHEEPIT_ROLE=api] ─┐                                      │
 │                                    web ─────────────┴─> proxy :8080 / :8081                │
 └────────────────────────────────────────────────────────────────────────────────────────────┘
 ┌─ service <prefix>-worker ── desired exactly 1, stop-then-start 0/100, circuit breaker ─────┐
 │    postgres-ca ─> migrate ─> api[SHEEPIT_ROLE=worker]                                      │
 └────────────────────────────────────────────────────────────────────────────────────────────┘
   + task definitions <prefix>-ops-migrate and <prefix>-ops-api, run by hand, never by a service
     (One-off operator tasks below)
   + log group /sheepit/<prefix> (unless you pass one)
   + execution role and an empty task role (unless you pass them)
```

- **`postgres-ca`** writes `db_ca_bundle_pem` to a task-scoped volume at
  `/etc/sheepit/postgres-ca.pem` and exits, so every connection can use `sslmode=verify-full`.
- **`migrate`** applies pending schema stages and exits. It is non-essential, and `api` starts only
  when it exits 0. A failed migration stops the task, the circuit breaker counts it, and ECS rolls
  the service back to the previous task definition. Concurrent migrators (two edge tasks and the
  worker start together) serialise on the schema chain's advisory lock; the later ones find nothing
  to do.
- **`api`** gets 35 seconds between SIGTERM and SIGKILL (`api_stop_timeout_seconds`); it drains
  within 25.
- **`proxy`** is the `sheepit-proxy` image: the bundle's Caddyfile, baked in. Its upstreams are
  `127.0.0.1`, because containers in one `awsvpc` task share a network namespace. Only the proxy
  publishes ports.
- **The worker runs the schedulers.** There is no input that raises it above one task. Every
  recurring job also holds a cross-instance lock, so the brief overlap of a stop-then-start or a
  rollback is safe.

The module never creates `aws_lb`, `aws_lb_listener`, a database, a cache, a VPC or any network
resource, a WAF, a KMS key, a VPC endpoint or a backup plan, and it has no data source that reads a
secret. A test enforces each of those.

## First deploy checklist

Do these in order on a new install. Each step needs the one before it.

1. **Create the database and its owner.** Connect as the RDS master user once, and create a
   dedicated owner role and a database it owns. The role takes exactly these attributes:
   `LOGIN CREATEROLE CREATEDB`, and not `SUPERUSER`, not `BYPASSRLS`. Its password is the one in
   the owner connection strings (`database_url_bypass_rls`, `migrate_database_url`). Never use the
   master user as the owner:
   - **`CREATEDB` is required.** The migration step re-asserts the app role with an `ALTER ROLE`
     that names `NOCREATEDB` (`byoc-app-role.ts` in the database bootstrap), and PostgreSQL
     requires the connecting role to hold the `CREATEDB` attribute to change that one. An owner
     without it fails the first migration at that statement.
   - **The master user is a poor owner.** It is a member of `rds_superuser`, which is far more
     than the install needs, so the owner credential would also be a near-superuser credential.
     And when RDS manages the master password in Secrets Manager, that password rotates on a
     schedule while ECS reads secrets only at task start: running tasks keep the old password and
     every new connection fails until the next deployment, which is an outage.

   A fresh install runs a read-only owner preflight before the migration touches anything, and it
   refuses an owner that cannot proceed (the bootstrap README, `bootstrap/README.md` in the
   Sheepit source, describes what it checks).

2. **Write the secrets.** Generate each value the [Secret contract](#secret-contract) table marks
   as generated (its Generate column gives the command), and write the ones you supply yourself
   (the connection strings, the Redis URL, the keyring, the CA bundle), or run the
   [init-secrets task](#init-secrets) for the random values.
   [Who writes the secrets](#who-writes-the-secrets) says who may do it. The Secret contract
   table says what each contract value must look like; `API_KEY_ENCRYPTION_KEY` and the other
   values outside it are in the table at the top of [Secrets](#secrets).
3. **`terraform apply`** (or `tofu apply`) with the secret ARNs in `secret_arns`. The first rollout
   runs the migration, then starts the api and worker.
4. **Grant the first install admin.** Sign in once with the account that should have it, then run
   the one-off task in [Grant the first install admin](#grant-the-first-install-admin). Until you do,
   nobody sees the Admin area.
5. **Set up Entra SSO and SCIM** from Admin, Connect guides, once the admin account exists.
   `SHEEPIT_SSO_SCIM_TOKEN` is optional and SCIM stays off while it is unset.

### Never change after the first deploy

These values are bound to data that already exists. Changing one is not a rotation, it is damage:

- **`SDK_DIRECTORY_HMAC_KEY`.** The API refuses to boot on a different key, and it would void
  every erasure tombstone.
- **`API_KEY_ENCRYPTION_KEY`.** Losing or changing it loses every stored API key.
- **Existing keys in the assignment-token keyring.** Append only: add a new key and make it
  active, and keep every old one, because offline configs have no expiry and a restore needs the
  original keyring.
- **The database owner's attributes** (`LOGIN CREATEROLE CREATEDB`, and the absence of
  `SUPERUSER` and `BYPASSRLS`). They decide which row-level-security variant the first migration
  freezes into `schema_version.owner_bypasses_rls`, and `db:deploy` refuses to run when a later
  probe disagrees with the recorded value.

### Row-level security variant

The migration probes whether the owner role bypasses RLS and applies one of two variants of the
same tenant isolation: `FORCE ROW LEVEL SECURITY` retained when the owner already bypasses RLS, or
`NO FORCE` when it does not (the usual managed-Postgres owner, stages
`24-owner-rls-force-retained` and `25-owner-rls-noforce-managed` and their later pairs, chosen by
`owner-rls-capability`). Staging installs run the NO FORCE variant. The reference production
install runs FORCE. Isolation is the same under both; do not try to make staging match production
by changing the owner's attributes, because of the last item above.

## Before you apply

1. **Images in your registry.** Mirror `sheepit-proxy`, `sheepit-web-byoc`, `sheepit-api` and
   `sheepit-migrate` at the release you run, under one prefix: `image_registry`. **Pin all four
   with `image_digests`** (the digests are in the release manifest): a tag can be moved, and these
   containers start holding every secret below. A private ECR mirror gets a pull grant scoped to
   those four repositories; any other registry gets no IAM from this module.
2. **Postgres 17** with TLS, a **dedicated owner role** created with `LOGIN CREATEROLE CREATEDB`
   (no superuser or `BYPASSRLS` needed), and the regional CA bundle for `db_ca_bundle_pem` (the
   regional one: the global bundle does not fit in a task definition). Do not use the RDS master
   user as the owner, and do not leave out `CREATEDB`: the reasons are in step 1 of
   [First deploy](#first-deploy-checklist).
3. **Redis** with TLS (`rediss://`), persistence, and `maxmemory-policy noeviction`. The API refuses
   to start on a BYOC install without it.
4. **Secrets**, as Secrets Manager secrets or SSM SecureString parameters, passed by full ARN.
   See [Secrets](#secrets).
5. **Security groups** on the tasks that admit each load balancer on the port its target group
   uses: the dashboard load balancer on TCP 8080, the SDK one on 8081 (each target group
   health-checks its own port, so a public SDK load balancer never needs 8080), and allow egress to Postgres, Redis, your SMTP relay and the
   registry (or the VPC endpoints that serve it).
6. **Capacity: `cluster_instance_count`.** `distinctInstance` puts each edge task on its own
   instance, and a rolling upgrade runs the new edge tasks beside the old ones (up to
   `edge_deployment_maximum_percent`, 200 by default), so the capacity provider must keep at least
   `floor(edge_desired_count × edge_deployment_maximum_percent / 100)` instances available (4 at the
   defaults; 3 with 150, which replaces one task at a time). The worker is a different task group and may share an instance. A shortfall does not
   fail the upgrade: the new tasks are never placed, the circuit breaker never sees a failure, and
   the deployment stalls. You declare the number; the plan refuses one that is too small. Each
   task also takes one ENI (`awsvpc`), so check the instance type's ENI limit or turn on ENI
   trunking.
7. **Block the instance metadata service from tasks: `cluster_blocks_task_imds`.** In `awsvpc`
   mode any container can read the instance role's credentials from the instance metadata service
   unless the ECS agent on that instance runs with `ECS_AWSVPC_BLOCK_IMDS=true` (its default is
   `false`). Add the line to `/etc/ecs/ecs.config` in your instances' launch template, restart the
   agent, then set `cluster_blocks_task_imds = true`. The module cannot reach your instances, so it
   refuses to plan until you have declared this.
8. **The load balancer's `X-Forwarded-For` mode.** The module reads
   `routing.http.xff_header_processing.mode` from the load balancer behind each listener. On
   `append` (the ALB default) the proxy believes the header only from `trusted_proxies` and the API
   peels two hops. On `preserve` or `remove` the client address cannot be recovered safely, so the
   proxy trusts nothing and every request resolves to the load balancer's own address: per-IP
   limits then apply to everyone at once (install runbook section 3). Only an Application Load
   Balancer is accepted. When the dashboard and SDK listeners sit on **different** load
   balancers, `trusted_proxies` must list both load balancers' subnets, and each listener then
   also trusts the other load balancer's addresses (one list serves both today).
9. **The apply identity** needs `ecs:RegisterTaskDefinition`, `ecs:CreateService`,
   `ecs:UpdateService`, `ecs:DescribeServices`, `elasticloadbalancing:*TargetGroup*` and
   `*Rule*` on your listeners, `elasticloadbalancing:DescribeListeners`,
   `DescribeLoadBalancers` and `DescribeLoadBalancerAttributes`, `logs:CreateLogGroup` and
   `logs:PutRetentionPolicy` (unless you pass a log group), `iam:CreateRole` / `iam:PutRolePolicy`
   (unless you pass both roles; a third role, for the init-secrets task, is always created when you
   set `init_secrets_image`, so it needs `iam:CreateRole` / `iam:PutRolePolicy` either way), and
   `iam:PassRole` on the two roles (and on the init-secrets role, at install time only, see
   [init-secrets](#init-secrets)), conditioned on `iam:PassedToService = ecs-tasks.amazonaws.com`. A created task role trusts
   `ecs-tasks.amazonaws.com` only under `aws:SourceAccount` and `aws:SourceArn`
   (`arn:<partition>:ecs:<region>:<account>:*`), as AWS documents for task roles; a created
   execution role only under `aws:SourceAccount`, because AWS documents no `aws:SourceArn` for
   execution-role assumption. To use a stricter execution-role trust, create the role yourself and
   pass it as `execution_role_arn`. `kms:Decrypt` is allowed only via Secrets Manager and
   Parameter Store. Every secret ARN must be in the install's region (the listener's region).

## Secrets

`secret_arns` takes ARNs only; ECS resolves each at task start, and no value ever passes through
Terraform state. A Secrets Manager ARN must be the full ARN (with its random suffix) and no
JSON-key suffix; the secret holds a plain string.

| Input key                  | Variable on the container          | Holds                                                                                             | Class |
| -------------------------- | ---------------------------------- | ------------------------------------------------------------------------------------------------- | ----- |
| `database_url`             | `DATABASE_URL` (api)               | app-role connection string, see `database_url_formats`                                            | C     |
| `database_url_bypass_rls`  | `DATABASE_URL_BYPASS_RLS`          | owner connection string                                                                           | C     |
| `migrate_database_url`     | `DATABASE_URL` (migrate)           | owner connection string; defaults to the one above                                                | C     |
| `assignment_token_keyring` | `SHEEPIT_ASSIGNMENT_TOKEN_KEYRING` | the assignment-token keyring (required from 0.7.0; or set under `optional_secret_arns`, not both) | C     |
| `postgres_app_password`    | `POSTGRES_APP_PASSWORD`            | the password migrate gives `goatech_app_login`                                                    | C     |
| `redis_url`                | `REDIS_URL`                        | `rediss://…` (it can carry an AUTH token)                                                         | B     |
| `jwt_access_secret`        | `JWT_ACCESS_SECRET`                | signing key; rotating it signs everyone out                                                       | B     |
| `sdk_directory_hmac_key`   | `SDK_DIRECTORY_HMAC_KEY`           | **never rotate, never lose**                                                                      | A     |
| `api_key_encryption_key`   | `API_KEY_ENCRYPTION_KEY`           | **never rotate, never lose**                                                                      | A     |
| `internal_service_token`   | `INTERNAL_SERVICE_TOKEN`           | internal diagnostics token                                                                        | B     |
| `monitoring_scrape_token`  | `MONITORING_SCRAPE_TOKEN`          | `/health/operability` and Prometheus scrape token                                                 | B     |

- **Class A** cannot be rotated: a changed `SDK_DIRECTORY_HMAC_KEY` voids every erasure tombstone
  (the API refuses to boot on a mismatch, which presents as a crash-looping service), and losing
  `API_KEY_ENCRYPTION_KEY` loses every stored API key. Turn automatic rotation off, protect the
  secret from deletion, and keep your own copy.
- **Class B** rotates by updating the secret and forcing a new deployment.
- **Class C** rotates the same way. ECS reads secrets only at task start, so a managed rotation of a
  database password is an outage until the next deployment. Do not enable one without testing.
- `kms_key_arn`: when your secrets use a customer-managed key, the created execution role gets
  `kms:Decrypt` on it, and the key policy must allow that role too. Without both, tasks fail to
  start with an error that does not mention KMS.

`optional_secret_arns` adds `SMTP_USER`, `SMTP_PASS`, `SHEEPIT_SSO_CLIENT_SECRET`,
`SHEEPIT_SSO_REFRESH_TOKEN_KEY`, `MFA_ENCRYPTION_KEY`, `SHEEPIT_ASSIGNMENT_TOKEN_KEYRING`, `SHEEPIT_ALERT_WEBHOOK_URL`,
`SHEEPIT_LICENCE`, `SHEEPIT_SSO_SCIM_TOKEN` or `SHEEPIT_SSO_SCIM_TOKEN_NEXT`. The two SCIM tokens are
optional and reach the api container only (the worker never reads them); SCIM stays off while they
are unset. `api_environment` takes the non-secret optional settings the install runbook
documents (SMTP host and sender, SSO issuer and client id, retention, alert sinks, signup policy,
`SHEEPIT_UPDATE_CHECK=off` to keep the install from ever contacting the vendor); anything else is
refused at plan time. `SHEEPIT_UPDATE_CHECK` accepts only `off` (or blank): the api treats any other
value as unset, so a value such as `false` is refused rather than silently ignored.

Four more optional keys, all blank-means-default:

- `SHEEPIT_IP_RATE_LIMIT_ANON_PER_MIN` (default 100) and `SHEEPIT_IP_RATE_LIMIT_AUTHED_PER_MIN`
  (default 1000) set the per-client-IP request ceilings per minute. Raise them when many devices
  share one public address (carrier NAT, an office egress), and only once the client address
  resolves correctly (`TRUST_PROXY_HOPS` / `TRUSTED_PROXIES`); otherwise every request counts
  against the load balancer's address. The module refuses a value outside 1 to 10000000.
- `INGEST_SERVER_ASSIGNMENT_STAMPING` (`true`, `false`, `1`, `0`; default off) credits server events
  to the user's experiment variant. Set it on only after every api and worker task runs a release
  that accepts `server_resolved`, that is, after the deployment that rolls out the new image has
  finished; an older task quarantines a stamped row.
- `BOOT_SCHEMA_LOCK_WAIT_MS` is how long a booting task waits for the schema lock, in milliseconds.
  The module refuses a value outside `30000` to `300000`: the ECS api health check gives a starting
  task about 400 seconds, so a longer wait would be replaced while it still holds the lock; each
  lock wait is ~5 s, so below 30 s a short blocker can make boot exit and ECS replace the task in
  a loop.
- **Upgrading from 0.8:** `api_boot_timeout_seconds` now accepts at most `400` (it accepted `900`).
  A tfvars value above 400 is refused at plan time; drop it or set 400 — a longer boot budget only
  waited for a container the health check had already killed. Its default also moved from `300`
  to `400`, so `health_check_grace_period_seconds` must now be at least `1120`
  (`migrate_timeout_seconds` + `api_boot_timeout_seconds` + 120): a 0.8 tfvars that pinned the grace
  period at `1020` fails the plan — raise it to `1120` or drop it to take the default.

Keep the assignment-token keyring in a protected, durable secret. Every api and worker
task needs the same value, and database restore requires the original keyring.
Change its active key ID only while retaining old decrypt keys; offline configs have
no expiry. The module passes its ARN to ECS and never creates or reads the secret value.
From 0.7.0 on it is required, and the plan refuses an `image_version` of 0.7.0 or later without it.
Set it as `secret_arns.assignment_token_keyring` (recommended) or, as before, under
`optional_secret_arns["SHEEPIT_ASSIGNMENT_TOKEN_KEYRING"]`; both locations stay valid with no sunset,
so an existing install changes nothing. Setting both is refused as ambiguous. Add its ARN before
applying `image_version = "0.7.0"`.
`SHEEPIT_UPDATE_MANIFEST_URL` must be an `https://` URL; the signed manifest's signature, not the
transport, is what the install trusts. Any other value does not stop the api from booting: the
update check reports `env_invalid`, the Updates section shows a warning, and no check runs until it
is fixed. Do not embed a credential in the mirror path (for example a token in a path segment): it
is unsupported, because the path is shown in the audit log.

Outbound proxy and private CA. `api_environment` also takes `HTTPS_PROXY`, `HTTP_PROXY` and
`NO_PROXY`; when either proxy is set the module adds `NODE_USE_ENV_PROXY=1` (Node ignores the
variables without it) and appends loopback to `NO_PROXY`. Only Node's `fetch` and `http(s)` use a
proxy: PostgreSQL, Valkey and SMTP connections never do. The proxy values land in plaintext in tfstate and the task definition, so use a proxy URL without credentials. `extra_ca_bundle_pem` is the matching
trust input for a private or TLS-inspecting CA: it is written to `/etc/sheepit/extra-ca.pem` in
each task and `NODE_EXTRA_CA_CERTS` points at it on api, worker and migrate. `NODE_EXTRA_CA_CERTS`
itself is not accepted in `api_environment`, because the module owns that path. The managed
database's CA is `db_ca_bundle_pem`, not this.

The two connection strings must take exactly the shape output `database_url_formats` prints:
`?sslmode=verify-full&sslrootcert=/etc/sheepit/postgres-ca.pem`, with the password
percent-encoded.

### Secret contract

Generated from the contract the API enforces at boot (`SECRET_CONTRACT`), so it cannot drift. Edit
the contract, then run `pnpm byoc:secrets-table` in the release source; do not edit the table.
These are the free-form secrets the API screens for placeholders. The connection strings, Redis URL
and keyring above are not in it.

<!-- prettier-ignore-start -->
<!-- secrets-table:begin generated from SECRET_CONTRACT (config-contract-secrets.ts); run `pnpm byoc:secrets-table` -->
| Variable                      | Tier                                          | What it is                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            | Format                                                                                                                                                                                                                                                            | Generate                                | Must match                                                                                                                           | Rotation                                                                                                                                                                                                                               | When missing                                                         | Where it is read                                                                                                                                                         |
| ----------------------------- | --------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------ | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `JWT_ACCESS_SECRET`           | REQUIRED                                      | Signing secret for access tokens. At least 32 characters. Generate with: openssl rand -hex 32                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                         | At least 32 characters. Refused on a first boot (a warning on an install that has already booted) if it contains changeme, change-me or change_me (any case), set-by, placeholder, replace-me, your-, example or xxxxx, or has fewer than 10 distinct characters. | `openssl rand -hex 32`                  | Every API and worker process of the install, the same value.                                                                         | Change it and restart every process. Access tokens signed with the old value stop verifying (they last 15 minutes) and every device's /v1/config validator changes once. Refresh tokens are stored in the database and are unaffected. | The API refuses to start.                                            | lib/jwt.ts signs and verifies with it; lib/config-subkeys.ts derives subkeys from it. Used as given, never stored.                                                       |
| `SDK_DIRECTORY_HMAC_KEY`      | REQUIRED                                      | Stable SDK directory suppression key, at least 32 characters. Generate once with openssl rand -hex 32 before upgrading to 0.5.0. Preserve across backup/restore and JWT rotation; changing this key requires a suppression migration.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                 | At least 32 characters. Refused on a first boot (a warning on an install that has already booted) if it contains changeme, change-me or change_me (any case), set-by, placeholder, replace-me, your-, example or xxxxx, or has fewer than 10 distinct characters. | `openssl rand -hex 32`                  | Every API and worker process, and every restore of this database: it must be the key that produced the stored SDK directory digests. | Do not rotate. A different key refuses to boot (the stored fingerprint no longer matches) and would void every suppression tombstone. Changing it needs a suppression migration.                                                       | The API refuses to start.                                            | lib/sdk-directory-identity.ts keys an HMAC with it, byte for byte (never trimmed). Only a fingerprint is stored (lib/sdk-directory-key-guard.ts); the key itself is not. |
| `INTERNAL_SERVICE_TOKEN`      | OPTIONAL_DECLARED_OFF                         | Shared secret, at least 32 characters. Absent ⇒ every /internal/\* request answers 401.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                               | At least 32 characters. Refused on a first boot (a warning on an install that has already booted) if it contains changeme, change-me or change_me (any case), set-by, placeholder, replace-me, your-, example or xxxxx, or has fewer than 10 distinct characters. | `openssl rand -hex 32`                  | Every caller of /internal/\*, which sends it as `Authorization: Bearer lp_internal_<value>`.                                         | Change it, restart the API, and update the callers in the same change; the old value is rejected at once.                                                                                                                              | Every /internal/\* request answers 401 (the endpoints are not open). | plugins/internal-auth.ts. The variable holds the bare secret and the lp_internal_ prefix is added on the wire, so the prefix is NOT stored in the variable.              |
| `MONITORING_SCRAPE_TOKEN`     | hosted: OPTIONAL_DECLARED_OFF; byoc: REQUIRED | Bearer token gating /health/operability and /health/prometheus (byoc only — deliberately separate from INTERNAL_SERVICE_TOKEN, which also opens /health/timing, /health/startup's config inventory, /health/metrics, /health/pipeline, /health/payments and /internal/echo-ip). REQUIRED under byoc: the install bundle generates and wires it exactly like INTERNAL_SERVICE_TOKEN, so an install that omits it fails to boot rather than serving scheduler cadences and Redis internals anonymously. Absent under hosted ⇒ unused; those two routes stay INTERNAL_SERVICE_TOKEN-gated there. Generation convention (not a wire-format requirement — plugins/monitoring-auth.ts compares the raw value) is an lp_mon_ prefix, so the token stays identifiable to a secret scanner or a human reading a pasted config. | At least 32 characters, conventionally lp_mon_ followed by 64 hex characters. The placeholder screen looks at what follows lp_mon_, so the prefix cannot make a weak value pass. Same refusal and warning rule as the other secrets.                              | `echo "lp_mon_$(openssl rand -hex 32)"` | The monitoring scraper's bearer credential, sent as given.                                                                           | Change it, restart the API, and update the scraper in the same change; the old value is rejected at once.                                                                                                                              | Under byoc the API refuses to start. Under hosted it is unused.      | plugins/monitoring-auth.ts compares the raw value. The lp_mon_ prefix is part of the stored value (unlike lp_internal_, which is added on the wire).                     |
| `SHEEPIT_SSO_SCIM_TOKEN`      | OPTIONAL_DECLARED_OFF                         | At least 32 characters; generate with `openssl rand -hex 32`. Entra's provisioning service presents it as a bearer token at `<your dashboard origin>/api/scim/v2` (Tenant URL), and SSO must be armed. Absent ⇒ SCIM is off and those routes answer 404. Once set, your directory owns SSO people: Revoke and Restore in Admin → People refuse for them (answer 409 DIRECTORY_MANAGED) and `active: false` from Entra suspends the person at once (sessions end, CLI/MCP keys pause, membership kept) until Entra sets it back to true. A boot with a token shorter than 32 characters refuses to start, naming this variable.                                                                                                                                                                                        | 32 to 512 characters. Same placeholder refusal and warning rule as the other secrets.                                                                                                                                                                             | `openssl rand -hex 32`                  | The Secret Token in the Entra provisioning app.                                                                                      | Set SHEEPIT_SSO_SCIM_TOKEN_NEXT to the new value, restart, paste it into Entra, then move it here, clear _NEXT and restart.                                                                                                            | SCIM is off and every /scim/v2 route answers 404.                    | lib/auth/sso/scim/config.ts; compared in constant time (plugins/scim-auth.ts). Never stored.                                                                             |
| `SHEEPIT_SSO_SCIM_TOKEN_NEXT` | OPTIONAL_DECLARED_OFF                         | At least 32 characters. Accepted alongside SHEEPIT_SSO_SCIM_TOKEN: set it to the new token, restart, paste the new token into Entra, then move it into SHEEPIT_SSO_SCIM_TOKEN, clear this one and restart. Has no effect without SHEEPIT_SSO_SCIM_TOKEN.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              | 32 to 512 characters. Same placeholder refusal and warning rule as the other secrets.                                                                                                                                                                             | `openssl rand -hex 32`                  | The Secret Token in the Entra provisioning app, once you have pasted the new value there.                                            | This is the rotation slot: promote it to SHEEPIT_SSO_SCIM_TOKEN, then clear it.                                                                                                                                                        | Nothing: only the current token is accepted.                         | lib/auth/sso/scim/config.ts accepts it alongside SHEEPIT_SSO_SCIM_TOKEN. Never stored.                                                                                   |
<!-- secrets-table:end -->
<!-- prettier-ignore-end -->

### Who writes the secrets

The module only reads secrets (ECS resolves the ARNs); a person or pipeline you control creates the
values. `examples/secrets-operator-policy.json` is a reference IAM policy for that operator:
`ssm:PutParameter` and tagging on `parameter/sheepit/*` only, with an explicit deny on parameter
policies (`ssm:Policies` = `"true"`, the flag AWS sets when a request carries a parameter policy), `ssm:PutResourcePolicy` and `ssm:DeleteParameter(s)`. Replace
`REGION` and `ACCOUNT_ID`, and widen the prefix if yours differs. The example hardcodes the `aws`
partition (`aws`); change the partition segment of each ARN for GovCloud or China.

Overwrite is a first-class blast radius, not only read: an operator who can `PutParameter` can
replace `jwt-access-secret`, the assignment-token keyring or `DATABASE_URL`, and the new value takes
effect at the next task start. Grant write only to people you would trust with those secrets.

The policy grants no read. Add the statement below only if the operator must read values back; with
the default `aws/ssm` key, `ssm:GetParameter(s)` on `/sheepit/*` decrypts every install secret
under that prefix.

```json
{
  "Sid": "ReadBackSheepitParameters",
  "Effect": "Allow",
  "Action": ["ssm:GetParameter", "ssm:GetParameters"],
  "Resource": "arn:PARTITION:ssm:REGION:ACCOUNT_ID:parameter/sheepit/*"
}
```

The policy covers SSM Parameter Store only. The module also accepts Secrets Manager ARNs; a policy
for an operator who writes those is out of scope here (scope `secretsmanager:CreateSecret` and
`PutSecretValue` to your prefix, and deny `DeleteSecret` and `PutResourcePolicy`).

No SSM condition key constrains the KMS key `PutParameter` uses, so an operator allowed to write a
parameter can re-encrypt a customer-managed-key (CMK) parameter under `aws/ssm`, and the install
will not notice. To detect it, alert on CloudTrail/EventBridge `PutParameter` events whose
`requestParameters.keyId` is not your install CMK, or list the exceptions with
`aws ssm describe-parameters --parameter-filters Key=KeyId,Option=Equals,Values=alias/aws/ssm`.
With a CMK, `PutParameter` also needs `kms:Encrypt` on that key (and the key policy must allow it).

IAM has no condition key for the parameter tier, so the policy cannot force Standard tier; it
denies the two Advanced-tier features that can be named. A Standard parameter holds 4 KB, which
covers every secret above. `scripts/check-operator-policy.sh` runs
`aws iam simulate-custom-policy` against the policy (it needs credentials with
`iam:SimulateCustomPolicy`, writes nothing) and fails if any of those decisions changes.

#### init-secrets

Set `init_secrets_image` to an image from your own registry that has the AWS CLI v2 and a POSIX
shell, and the module adds a one-off `<name_prefix>-init-secrets` task (output
`ops_run_task.init_secrets`) that creates the purely random secrets for you. Without the variable
nothing is created: no task definition, no role, no policy.

Order: `terraform apply` with `maintenance_stop = true` and `init_secrets_image` set (the services
stay at desired count 0), run the task, then `terraform apply` with `maintenance_stop = false`.

It generates, inside the container, each of these that you hold as an SSM parameter ARN of the
form `parameter/<path>/<name>`: `API_KEY_ENCRYPTION_KEY`, `SDK_DIRECTORY_HMAC_KEY`, the assignment-token
keyring (`{"active":"k1","keys":{"k1":"<64 hex>"}}`), `MFA_ENCRYPTION_KEY`,
`SHEEPIT_SSO_REFRESH_TOKEN_KEY`, `JWT_ACCESS_SECRET`, `INTERNAL_SERVICE_TOKEN`,
`MONITORING_SCRAPE_TOKEN` (`lp_mon_` plus 64 hex) and `POSTGRES_APP_PASSWORD`. When both
`postgres_app_password` and `database_url` are SSM parameters it also writes the app-role
`database_url`, in the shape `database_url_formats` prints, around that password. Secrets Manager
secrets, flat parameter names (`parameter/<name>`), the owner connection strings, `redis_url`, SMTP
and SSO client secrets are not random values this task can know, so they stay yours.

- **Create-only.** Every write is `aws ssm put-parameter` without the overwrite flag. A parameter
  that already exists is left untouched and the log says `skipped <NAME>`; that is success, so
  the task is safe to run again and can never replace a Class A key. The password and the URL
  that embeds it are created together or not at all.
- **No value in Terraform or the log.** The values are generated in the container and passed to the
  CLI through a mode-600 file. State, outputs and the task's environment hold only parameter names.
  Not even the log line names a value.
- **The pair is checked before anything is written.** `POSTGRES_APP_PASSWORD` and the
  `DATABASE_URL` that embeds it must exist together or not at all, and create-only writes cannot
  guarantee that alone. Before any write the task asks `ssm:DescribeParameters` whether each exists
  (metadata only, never a value). Both exist: both skipped. Neither: the password is written, then the
  URL. Exactly one: the task refuses, exits `1`, writes nothing, and names the one to delete. If the
  existence check itself fails the task exits `1` before any write. A write that answers "exists"
  after the check said absent (a concurrent run) fails the pair; it is never reported as skipped.
  If the URL write fails after the password was created, delete the `POSTGRES_APP_PASSWORD`
  parameter and rerun. If it fails because `DATABASE_URL` appeared meanwhile, delete both and rerun:
  a rerun before that sees both and skips them.
- **Its own role.** The task role holds `ssm:PutParameter` on exactly those parameters, plus
  `ssm:DescribeParameters` on `*` (IAM cannot scope it, so it can list the name and metadata of every parameter in the account,
  including other applications'; it never returns a value; it backs the existence check above) and `kms:Encrypt` on `kms_key_arn` through Parameter Store when you set one. No read, no delete, no
  tagging. Parameter policies are refused by an explicit Deny (`ssm:PutParameter` when
  `ssm:Policies` is `true`), as are `ssm:PutResourcePolicy`, `ssm:DeleteParameter` and
  `ssm:DeleteParameters`: the same two Denies as `examples/secrets-operator-policy.json`. The
  services' execution role gets no write permission. IAM cannot express "create-only", so anyone who
  may `ecs:RunTask` this definition and `iam:PassRole` its role can also start it with another
  command: grant those two rights as you would grant write to the secrets themselves.
- **Not an `ops-*` task.** The family is `<prefix>-init-secrets`, deliberately outside the
  `<prefix>-ops-*` grant under "One-off operator tasks", and it logs under its own stream prefix
  (`init-secrets/init-secrets/<task>`, not `ops/`). Its `command` can be overridden per run, so the
  grant is its own: `ecs:RunTask` on `task-definition/<prefix>-init-secrets:*` plus `iam:PassRole`
  on its role (the task role, name `<prefix>-init-secrets` under your `iam_role_path`). Give it
  to the identity that installs, for the install only, and revoke it afterwards. Never widen the
  `ops-*` grant to cover it: that would let every ops operator run arbitrary shell as the one role
  in this module that can write the secrets.
- **The image.** With a private ECR registry in the install's account the execution role may pull
  it (also when `image_registry` is somewhere else); any other registry needs no IAM from this
  module. The task ENI calls the SSM API itself, so the subnets in `network_configuration` need a
  route to it (NAT) or an `ssm` VPC endpoint, plus egress on 443 in the security groups.
- **What it could not generate.** A secret held as a Secrets Manager ARN or a flat SSM name
  (`parameter/<name>`) is not touched. The log says `not generated (not a hierarchical SSM
parameter): <names>` before the summary, and the same names are in
  `ops_run_task.init_secrets.not_generated`.

```sh
INIT=$(printf '%s' "$OPS" | jq -c .init_secrets)
TASK=$(aws ecs run-task \
  --cluster "$CLUSTER" \
  --task-definition "$(printf '%s' "$INIT" | jq -r .task_definition_arn)" \
  --capacity-provider-strategy capacityProvider="$CAPACITY_PROVIDER",weight=1 \
  --network-configuration "$NETWORK" \
  --started-by sheepit-init-secrets \
  --query 'tasks[0].taskArn' --output text)
aws ecs wait tasks-stopped --cluster "$CLUSTER" --tasks "$TASK"
aws ecs describe-tasks --cluster "$CLUSTER" --tasks "$TASK" \
  --query 'tasks[0].containers[0].exitCode' --output text
aws logs tail "$LOG_GROUP" --log-stream-name-prefix "init-secrets/init-secrets/${TASK##*/}" --since 1h
```

It worked when `describe-tasks` prints `0` and the log ends with
`created=<n> skipped=<n> failed=0`. Exit `1` means a write failed (the first line of the AWS
error is logged and the line names how to recover), or no usable random value could be made;
exit `2` means a bad input, checked before anything is written: an empty parameter list, a name
this script does not generate, `DATABASE_URL` listed without `POSTGRES_APP_PASSWORD`, or a
connection-string template without `<POSTGRES_APP_PASSWORD>`. Exactly one of `DATABASE_URL` and `POSTGRES_APP_PASSWORD` existing is also exit `1`, before any
write: delete the one that exists and run it again.
`$OPS` and the other shell variables are set up in "Setting up the shell" under "One-off operator
tasks".

## Getting the images into your registry

The module pulls the four images (`sheepit-api`, `sheepit-web-byoc`, `sheepit-migrate`,
`sheepit-proxy`) from `image_registry`, so they have to be in your registry first.

### From the release files (works today)

Each release is delivered as files: `sheepit-images-<version>.tar`, its `.manifest.json`,
`sheepit-byoc-<version>.tar.gz`, and the signed release manifest `<version>.jws`, which is also served at
`https://www.sheepit.ai/byoc/releases/<version>.jws`. The images tar is about 500 MB, is linux/amd64,
and also holds the postgres and redis images the compose install uses; this module does not use those
two. The manifest is signed with a key you pin; it carries the sha256 of the tar and the id of each
image. `scripts/push-release-tar.sh` checks all of that, pushes the four images, and writes a
`release.env` that `scripts/bump-tfvars.sh` turns into the change to your variables file.

Run it on a host with Docker (with the `docker manifest` command), `jq` and OpenSSL 3, from the
directory that holds this module's `scripts/`, your keys file and the downloaded files. macOS ships
LibreSSL, which cannot verify the signature: install OpenSSL 3 and run with `OPENSSL=/path/to/openssl`.
The host can be any architecture: the images are only loaded and pushed, never run.

1. Create the four ECR repositories once, with immutable tags and scan on push, in the region of
   `image_registry`:

   ```sh
   for r in sheepit-api sheepit-web-byoc sheepit-migrate sheepit-proxy; do
     aws ecr create-repository --region <region> --repository-name "sheepit/$r" \
       --image-tag-mutability IMMUTABLE --image-scanning-configuration scanOnPush=true
   done
   ```

   `image_registry` is then `<account>.dkr.ecr.<region>.amazonaws.com/sheepit`.

2. Pin the release keys in `release-keys.txt`, as described under
   [Automating upgrades, One-time setup](#one-time-setup) (step 2). The script trusts no other key.
3. Log Docker in to ECR, download the manifest, and run the script with the tar you were sent:

   ```sh
   aws ecr get-login-password --region <region> | docker login --username AWS --password-stdin <account>.dkr.ecr.<region>.amazonaws.com
   curl -fsSLO https://www.sheepit.ai/byoc/releases/<version>.jws
   sh scripts/push-release-tar.sh --manifest <version>.jws --keys release-keys.txt \
     --tar sheepit-images-<version>.tar --to <account>.dkr.ecr.<region>.amazonaws.com/sheepit \
     --out release.env --installed-version <the release you run now>
   ```

   `--installed-version` is required, so a forgotten value cannot skip the check that the release is newer
   and upgradable from yours. One rule for the module's first install (a fresh database, or compose moved
   to ECS): if you are putting on ECS **exactly the release compose runs**, or the database is new, pass
   `--no-installed-version`; if you are moving to a **newer** release than compose runs, pass
   `--installed-version <the compose release>`, which only accepts a release the new one lists in
   `fromSupported`. Never push a release lower than the one the database has migrated to (its schema is
   already ahead). See [First install](#first-install-on-ecs-including-a-moved-compose-install).

   It refuses, writing nothing, when the signature does not verify, the release cannot be upgraded to
   from the one you run, the tar is not the signed one, an image is missing or is not the signed image,
   or a tag in your registry already holds a different image. A release that is not newer than the one
   you run is not a refusal: it is "nothing to do" (exit 3). A tag
   that already holds the signed image is not pushed again, so a run that stopped half way can be
   repeated; "already holds the signed image" means the signed manifest digest, or the signed config
   and layers. **Caveat for a classic image store** (not the containerd store, the Docker 29 default): a
   classic push recompresses the layers, so a half-finished push cannot be resumed into an IMMUTABLE
   repository; the re-run refuses the tag it pushed. Delete the half-pushed `<version>` tag in each affected repository
   (`sheepit/sheepit-api`, `sheepit/sheepit-web-byoc`, `sheepit/sheepit-migrate`, `sheepit/sheepit-proxy`) with
   `aws ecr batch-delete-image --region <region> --repository-name <repo> --image-ids imageTag=<version>` and run
   again, or use a Docker with the containerd image store. Do this **only if no task definition uses that
   release yet**: the module pins images by digest (`ecs.tf`), and deleting the tag can delete the manifest
   a task pulls by that digest. This remedy has not been tested against a real IMMUTABLE repository. Each image is tagged from its verified local id, and after the push the registry digest is
   checked to be the signed image. When the release is not newer (exit 3) it pushes and writes nothing and
   leaves any `release.env` at `--out` as it is, so do not apply a `release.env` from an earlier run unless
   you know which release it is for. The "already exists" check uses
   `docker manifest inspect`, which talks TLS: against a plain HTTP registry it fails with a TLS
   handshake error (measured on Docker 29.8.1) and the script refuses, so use ECR or another TLS
   registry. The immutable repositories from step 1 are the guarantee that a tag is never overwritten; do
   not create them mutable.

4. Apply the release to your variables file, then commit the change in a pull request. **Keep
   `release.env` until the last step below**: a release that is not zero-downtime eligible needs it twice.
   **Before every `bump-tfvars.sh`, run `grep '^SHEEPIT_VERSION=' release.env` and confirm it is the version
   you meant.** A run that exits 3 or fails leaves the previous `release.env` in place, and re-running
   `push-release-tar.sh` overwrites `--out`.
   **Before applying to an existing database, take an RDS snapshot** (`sh scripts/snapshot-rds.sh --env
release.env --identifier <db> --kind instance` (`cluster` for Aurora); for a two-step release, before step two, which
   is the one that migrates). For a zero-downtime eligible release the script takes no snapshot and says so, unless you add `--always` (the compose cutover in [MOVING_FROM_COMPOSE.md](MOVING_FROM_COMPOSE.md) does). `release.env` states which flow applies, and the script prints it. The
   variables file is JSON, for example `envs/prod/sheepit.auto.tfvars.json`:
   - **Zero-downtime eligible:** one pull request:
     `sh scripts/bump-tfvars.sh --file envs/prod/sheepit.auto.tfvars.json --env release.env --mode single`.
   - **Not eligible:** two pull requests, then follow [Upgrading](#upgrading). First `--mode step-one`;
     apply it; wait until the two "no task" checks under Upgrading come back empty; then, with the same
     `release.env`, `--mode step-two`.
   - **The module's first install:** see below. It is its own mode, not one of these.

   Every release so far (0.6.0, 0.7.0 and 0.7.1) was **not** zero-downtime eligible, so for an existing
   install plan on the two-step flow.

### First install on ECS (including a moved compose install)

A file that does not yet have `image_version` cannot be applied: `image_version` is a required variable,
and `step-one` writes only `maintenance_stop`. For the first apply of the module:

- **A compose install whose database moved to RDS, on the SAME release compose runs:** run the push with
  `--no-installed-version` (an equal version exits 3 under `--installed-version`). Push exactly the
  release compose runs, never a lower one: the database schema is already at that release. Nothing
  checks this for you (`--no-installed-version` skips the newer-than and lineage checks), so read it first
  on the compose host: `grep '^SHEEPIT_VERSION=' .env`.
- **The same, moving to a NEWER release:** run the push with `--installed-version <the compose release>`,
  the same newer-than and `fromSupported` lineage check as an upgrade. (The installed version is used only
  for that check; it is not written to `release.env`.)
- **A genuinely fresh install** (a new, empty database): `--no-installed-version`.
- **A compose install below the upgrade lineage floor** (its version is not in `from.supported` of the
  target release's `upgrade-plan.json` (shipped with the release files), for 0.7.1 that is `["0.7.0"]`): either upgrade compose to a
  supported version first, or move on the version compose runs, with `--no-installed-version`. Never use
  that flag to jump a database from an older release to a newer one.

Do **not** create the file first: the mode creates it (or adds to one that holds only your other
variables) and writes `image_version`, all four `image_digests` and `maintenance_stop = false`. When the
release is not zero-downtime eligible it also writes `maintenance_ack_version` set to the same version,
which the plan requires to equal `image_version`. That acknowledgement suppresses the migrate image's
refusal on an existing database (exit 5; see Upgrading for when it is asked), so the first apply
migrates **without** a guard against old code still writing. The mode refuses a file that already holds a
release (`image_version`, `image_digests`, `maintenance_ack_version`, or `maintenance_stop = true`): from
then on use `single`, or `step-one` then `step-two`. That guard sees only the one `--file`: an
`image_version` pinned in your own `main.tf`, passed with `-var`, or set by a second `*.auto.tfvars.json`
in the same directory (it sets the same variables and is not checked) bypasses it. Keep one file.

**A moved compose install.** The first apply migrates the database with the old-code guard turned off
(above), and the ECS worker starts writing to it at once, so from that apply on nothing from the compose
install may write to that database, and it cannot simply be started again as a rollback. Move the database with `sheepit-move-to-managed` **without** `--switch`, ignore the steps it prints for bringing compose up on the managed database,
and leave compose's `api`, `web` and `backup` stopped.
Follow [MOVING_FROM_COMPOSE.md](MOVING_FROM_COMPOSE.md) before you run `--mode first-install` on a
database a compose install has used; it has not yet been rehearsed on a real cluster, so run it with
Sheepit the first time. The site is down from the compose stop
until the ECS tasks are healthy. Until then keep the compose host and its `pgdata` volume, and never
run `docker compose down -v` on it.

A **truly fresh install** (an empty database and nothing running) has no such downtime: run the
push, the `grep` check, `bump-tfvars.sh --mode first-install` and `terraform apply`. Take the snapshot only
when the database holds data.

`bump-tfvars.sh` does **not** set `optional_secret_arns`. From release 0.7.0 the keyring
(`SHEEPIT_ASSIGNMENT_TOKEN_KEYRING`) must be in it, so add its ARN before applying; see
[Secrets](#secrets).

### From Sheepit's registry

Copying straight from Sheepit's registry with `crane` is described under
[Automating upgrades](#automating-upgrades). It applies only once Sheepit publishes the signed
`stable.registry.jws` companion and grants registry read access to a machine user you create. Neither
has happened yet, so use the release files above.

### Moving an existing compose install

Moving from the Docker Compose install to this module keeps your data only if the secrets come
with it. Copy each value exactly as it is in the compose host's `.env` into Secrets Manager and pass
it to the module as described under [Secrets](#secrets). In particular:

- `SHEEPIT_ASSIGNMENT_TOKEN_KEYRING` must be the exact value from that `.env`, passed through
  `optional_secret_arns`: offline SDK configs already in the field carry tokens signed with it, and
  restoring your database needs the original keyring.
- `MFA_ENCRYPTION_KEY` likewise: enrolled MFA secrets in the restored database are encrypted with it.
- The Class A secrets (`SDK_DIRECTORY_HMAC_KEY`, `API_KEY_ENCRYPTION_KEY`) must be carried over unchanged.

The first apply of the module on such a database follows [First install](#first-install-on-ecs-including-a-moved-compose-install), step by step in [MOVING_FROM_COMPOSE.md](MOVING_FROM_COMPOSE.md).

## Upgrading

Every release states whether it is **zero-downtime eligible** (`upgrade-plan.json`, and the
release notes). The flow differs.

**An eligible release is one change:** bump `image_version` (and `image_digests`, if you pin) in
one pull request to your infrastructure repository. On apply, ECS starts new edge tasks beside the
old ones; each runs its migration and boots, joins the target groups once healthy, and only then
are old tasks drained and stopped. The worker stops, then starts on the new version. A failure
rolls back on its own.

**A release that is not eligible is two changes, with downtime between them:**

1. Set `maintenance_stop = true`. Both services scale to 0, and the apply waits for both to reach
   a steady state. That is not yet "no task": a task that is still deactivating or stopping no
   longer counts as running but still holds database connections. **Do not merge step two until
   both checks below come back empty for both services** (`<prefix>-edge` and `<prefix>-worker`):

   ```sh
   # No task that ECS still wants running.
   aws ecs list-tasks --cluster <cluster> --service-name <service> --desired-status RUNNING
   # No stopped-or-stopping task that has not actually reached STOPPED.
   aws ecs describe-tasks --cluster <cluster> --tasks $(aws ecs list-tasks --cluster <cluster> \
     --service-name <service> --desired-status STOPPED --query 'taskArns[]' --output text) \
     --query "tasks[?lastStatus!='STOPPED'].[taskArn,lastStatus]" --output text
   ```

   (Skip the second command when the inner `list-tasks` prints nothing; `describe-tasks` takes at
   most 100 tasks at a time.)

2. Set `image_version` to the new release, set `maintenance_ack_version` to the same value, and
   set `maintenance_stop = false`. The new tasks migrate with no old version running, then serve.

`maintenance_ack_version` reaches the migrate container as `SHEEPIT_MAINTENANCE_ACK`. It must equal
`image_version` (the plan refuses a stale one). It is your attestation that the install was stopped;
nothing checks that. Clear it when you move to the next release.

The migrate image decides from the database, not from the release's own flag. On ECS, before it
applies anything to an existing database, it works out the installed release from the completed
stage ledger and the stages still pending up to `image_version`. The acknowledgement is required when
a pending stage is not additive (0.8 -> 0.9 is one: stage 75, `alert-incidents-one-active-per-rule`),
when the move spans more than one minor (0.8 -> 0.10, even if every stage is additive: tasks of the
two releases must never run side by side), or when a release on the way is not zero-downtime. It is
not asked once nothing is pending (except when the target release itself is not zero-downtime), so a
task relaunched after the upgrade (scale-out, a replaced instance) migrates nothing and needs none. The task fails before any migration runs, and the circuit
breaker rolls the deployment back, with:

- exit 4: the gate cannot decide (unreadable plan, a stage with no compatibility declaration, a
  ledger it cannot place, a plan that names another release than the image). Nothing was migrated.
- exit 5: the acknowledgement is needed. For a release the plan calls zero-downtime, the reference
  pipeline's `bump-tfvars.sh` modes `step-one` and `step-two` take `--needs-ack`.
- exit 6: the install is older than the last four minors of `image_version`, or older than 0.6.0.
  The message names the release to step through.

A database provably one release AHEAD of the image (an ECS rollback after an upgrade) is not migrated
and the task starts: rollback is one hop. "Provably" means a newer release this image knows, or the API's
recorded version being exactly the next minor; anything else (a database behind the image, a stranded
stage, an unreadable record) exits 4 and names the restore. A fresh database needs no acknowledgement.
The rollback checks the stage ledger only: a contract stage of the newer release is not detected, so the
release notes' rollback method governs.

## Automating upgrades

You can let your GitLab pipeline find each new Sheepit release, check that it is genuine, copy the
images into your own registry, and open a merge request that bumps the module. Nothing here is
required: the manual flow above works without it. You own and run the pipeline; Sheepit sends nothing.

What each release publishes, and what the pipeline trusts:

- `stable.jws` is the signed release manifest: version, whether the release is zero-downtime
  eligible, and the image ids. `stable.registry.jws` is its companion (**planned: Sheepit does not
  publish it yet**, see [From Sheepit's registry](#from-sheepits-registry)): the registry digest of each image, bound to that
  exact manifest. Both are signed with an Ed25519 key. They carry digests,
  never a registry host, so the same files serve a pull from our registry and a copy in yours.
- The pipeline trusts only the public keys **you pin** in a file in your repository (below), never
  a key that arrives with a download. An unknown key, a bad signature, a companion that does not
  belong to the manifest, a version that is not newer than the one you run, or a version your
  current release cannot upgrade from are all refusals.
- Images are copied **by digest** with [crane](https://github.com/google/go-containerregistry), and
  the script checks that every image is the signed image. A tag is never trusted, so a re-pushed tag
  changes nothing.

### One-time setup

1. Copy `scripts/verify-release.sh`, `scripts/copy-images.sh`, `scripts/bump-tfvars.sh` and
   `scripts/snapshot-rds.sh` from this
   repository, at the tag you pin, into `ci/sheepit/` in your infrastructure repository, and review
   them. **Use `verify-release.sh` from 0.11.0 or later** (it knows `--seal`), and re-copy it when a
   release note says so. They need `sh`, `jq`, `curl`, `git`, OpenSSL 3 (for Ed25519), `crane`, and the `aws` CLI (snapshots only).
2. Create `ci/sheepit/release-keys.txt` with the published release keys, one `<kid> <key>` per line:

   ```text
   rm_2026a ETLKH7rWU8YfXkF58ZAhyJXoZ4MsHvMFJahpMOVu2Nw
   rm_2026b kC5M69iNZq_xVjFjPy9bV2-VhLazZeGjJ0Lqs9YklRs
   ```

   `rm_2026a` signs releases; `rm_2026b` is a cold standby that signs only if `rm_2026a` is lost.
   These are the same public keys the images trust. When Sheepit rotates a key, a release note says
   so and you add the new line; never replace a line from a download.

   A line may carry a third column, the word `restricted` (`<kid> <key> restricted`): a manifest
   signed under that kid is refused when its `major` flag (the "operator action needed" marker, not
   a semver major) is set or its `operatorActions` is not empty; nothing else is narrowed (image
   ids, asset hashes, `schemaChange`). No published key is restricted today: add such a line only
   when a release note says so. Any other third column, a trailing `\r` or an inline `#` comment
   refuses ("malformed line for kid"); a kid listed twice is restricted if any line says so.
   **Re-copy `verify-release.sh` and `push-release-tar.sh` from the release that announces the
   restricted kid BEFORE you add a 3-column line:** an older copy refuses it ("signed under kid ...,
   which is not in <keys file>") and installs nothing.

3. Keep each environment's release variables in one JSON file for an install that already runs a release, which you create as `{"image_version": "<the release it runs now>"}` (the module's first install does not: `bump-tfvars.sh --mode first-install` creates its file, and refuses one that already holds a release, see [First install](#first-install-on-ecs-including-a-moved-compose-install)), for example
   `envs/staging/sheepit.auto.tfvars.json` and `envs/prod/sheepit.auto.tfvars.json`. Terraform loads
   `*.auto.tfvars.json` on its own; the pipeline only edits `image_version`, `image_digests`,
   `maintenance_ack_version` and `maintenance_stop` in them, so do not set those elsewhere.
4. Create the four image repositories in your registry (`sheepit-api`, `sheepit-web-byoc`,
   `sheepit-migrate`, `sheepit-proxy`) and set `image_registry` to your registry path.
5. Give the pipeline read access to Sheepit's registry (we grant it to a machine user you create) and
   write access to yours, plus `rds:CreateDBSnapshot` and `rds:DescribeDBSnapshots` (or the
   `DBCluster` forms) on your database, and set the CI/CD variables used below. `ci/sheepit/ecr-login.sh` is yours:
   it must leave `crane` logged in to both registries.
6. Add a scheduled pipeline (daily is plenty) with `SHEEPIT_UPGRADE_SCHEDULE=1`.

### The pipeline

Reference only: adapt names, runners and your own `terraform` jobs. The jobs shown are the ones that
matter for the order of events: **staging is proposed automatically, production only when a person
starts it**, and a release that is not zero-downtime is **two merge requests**.

```yaml
stages: [discover, copy, snapshot, propose, apply]

variables:
  SHEEPIT_RELEASE_URL: "" # set in CI/CD settings: the folder that serves stable.jws
  SHEEPIT_SOURCE_REGISTRY: "" # set in CI/CD settings: Sheepit's registry path, <host>/<org>
  SHEEPIT_TARGET_REGISTRY: "" # set in CI/CD settings: your registry path (= image_registry)
  SHEEPIT_TOOLS_IMAGE: "" # an image with sh, jq, curl, git, OpenSSL 3 and crane
  SHEEPIT_STAGING_FILE: envs/staging/sheepit.auto.tfvars.json
  SHEEPIT_PROD_FILE: envs/prod/sheepit.auto.tfvars.json
  SHEEPIT_STAGING_RDS_ID: "" # set in CI/CD settings: the staging DB instance (or cluster) identifier
  SHEEPIT_PROD_RDS_ID: "" # set in CI/CD settings: the production DB instance (or cluster) identifier
  SHEEPIT_RDS_KIND: instance # instance | cluster

.sheepit:
  image: $SHEEPIT_TOOLS_IMAGE
  rules:
    - if: '$CI_PIPELINE_SOURCE == "schedule" && $SHEEPIT_UPGRADE_SCHEDULE == "1" && $CI_COMMIT_BRANCH == $CI_DEFAULT_BRANCH && $CI_COMMIT_REF_PROTECTED == "true"'

sheepit_discover:
  extends: .sheepit
  stage: discover
  script:
    - curl -fsS --proto '=https' --tlsv1.2 --max-time 60 --max-filesize 1048576 -o stable.jws "$SHEEPIT_RELEASE_URL/stable.jws"
    - curl -fsS --proto '=https' --tlsv1.2 --max-time 60 --max-filesize 1048576 -o stable.registry.jws "$SHEEPIT_RELEASE_URL/stable.registry.jws"
    - code=$(curl -sS --proto '=https' --tlsv1.2 --max-time 60 --max-filesize 1048576 -o stable.seal -w '%{http_code}' "$SHEEPIT_RELEASE_URL/stable.seal")
    - '[ "$code" = 200 ] || { rm -f stable.seal; [ "$code" = 404 ] || exit 1; }' # 404: none
    - seal=; [ ! -f stable.seal ] || seal="--seal stable.seal"
    - rc=0
    - sh ci/sheepit/verify-release.sh --manifest stable.jws --companion stable.registry.jws --keys ci/sheepit/release-keys.txt --out release.env --installed-file "$SHEEPIT_STAGING_FILE" $seal || rc=$?
    - '[ "$rc" -eq 0 ] || [ "$rc" -eq 3 ] || exit "$rc"' # 3 = nothing newer: end green
  artifacts:
    paths: [stable.jws, stable.registry.jws, stable.seal]

sheepit_copy_images:
  extends: .sheepit
  stage: copy
  needs: [sheepit_discover]
  script:
    # No installed-version gate here: staging being current says nothing about production, and the
    # copy is by digest and idempotent. Each environment's own gate runs in its propose job.
    - sh ci/sheepit/verify-release.sh --manifest stable.jws --companion stable.registry.jws --keys ci/sheepit/release-keys.txt --out release.env
    - sh ci/sheepit/ecr-login.sh
    - sh ci/sheepit/copy-images.sh --env release.env --from "$SHEEPIT_SOURCE_REGISTRY" --to "$SHEEPIT_TARGET_REGISTRY"
  artifacts:
    paths: [stable.jws, stable.registry.jws, stable.seal]

# A release that is not zero-downtime takes an RDS snapshot before it is applied; for a
# zero-downtime release this job does nothing. The proposal jobs below need it, so a merge request
# that would run the migration cannot be opened first.
.sheepit_snapshot:
  extends: .sheepit
  stage: snapshot
  needs: [sheepit_copy_images]
  variables:
    SHEEPIT_ENV_FILE: ""
    SHEEPIT_RDS_ID: ""
  script:
    - seal=; [ ! -f stable.seal ] || seal="--seal stable.seal"
    - rc=0
    - sh ci/sheepit/verify-release.sh --manifest stable.jws --companion stable.registry.jws --keys ci/sheepit/release-keys.txt --out release.env --installed-file "$SHEEPIT_ENV_FILE" $seal || rc=$?
    - '[ "$rc" -ne 3 ] || { echo "nothing to snapshot for"; exit 0; }'
    - '[ "$rc" -eq 0 ] || exit "$rc"'
    - sh ci/sheepit/snapshot-rds.sh --env release.env --identifier "$SHEEPIT_RDS_ID" --kind "$SHEEPIT_RDS_KIND" --out snapshot.env
  artifacts:
    paths: [snapshot.env]
    when: on_success

sheepit_snapshot_staging:
  extends: .sheepit_snapshot
  variables:
    { SHEEPIT_ENV_FILE: "$SHEEPIT_STAGING_FILE", SHEEPIT_RDS_ID: "$SHEEPIT_STAGING_RDS_ID" }

# Production's snapshot is a click, like everything else that touches production.
# allow_failure: false matters: an optional manual job that was never run counts as skipped and
# would satisfy the `needs` of the production jobs below. A blocking manual job does not.
sheepit_snapshot_prod:
  extends: .sheepit_snapshot
  rules:
    - if: '$CI_PIPELINE_SOURCE == "schedule" && $SHEEPIT_UPGRADE_SCHEDULE == "1" && $CI_COMMIT_BRANCH == $CI_DEFAULT_BRANCH && $CI_COMMIT_REF_PROTECTED == "true"'
      when: manual
      allow_failure: false
  variables: { SHEEPIT_ENV_FILE: "$SHEEPIT_PROD_FILE", SHEEPIT_RDS_ID: "$SHEEPIT_PROD_RDS_ID" }

.sheepit_propose:
  extends: .sheepit
  stage: propose
  needs: [sheepit_copy_images]
  variables:
    SHEEPIT_ENV_FILE: ""
    SHEEPIT_ENV_NAME: ""
    SHEEPIT_RDS_ID: ""
    SHEEPIT_MODE: auto # auto | step-two
  script:
    - rm -f snapshot.env # never republish an artifact inherited through needs
    - seal=; [ ! -f stable.seal ] || seal="--seal stable.seal"
    - rc=0
    - sh ci/sheepit/verify-release.sh --manifest stable.jws --companion stable.registry.jws --keys ci/sheepit/release-keys.txt --out release.env --installed-file "$SHEEPIT_ENV_FILE" $seal || rc=$?
    - '[ "$rc" -ne 3 ] || { echo "$SHEEPIT_ENV_NAME is not behind this release"; exit 0; }'
    - '[ "$rc" -eq 0 ] || exit "$rc"'
    - version=$(sed -n 's/^SHEEPIT_VERSION=//p' release.env | head -n 1)
    - zd=$(sed -n 's/^SHEEPIT_ZERO_DOWNTIME=//p' release.env | head -n 1)
    - mode=$SHEEPIT_MODE
    - if [ "$mode" = auto ]; then if [ "$zd" = true ]; then mode=single; else mode=step-one; fi; fi
    - 'if [ "$mode" = step-one ] && jq -e ".maintenance_stop == true" "$SHEEPIT_ENV_FILE" >/dev/null 2>&1; then echo "step one is already applied for $SHEEPIT_ENV_NAME; start step two"; exit 0; fi'
    - branch="sheepit/$SHEEPIT_ENV_NAME-$version-$mode"
    - auth=$(printf 'oauth2:%s' "$SHEEPIT_BOT_TOKEN" | base64 | tr -d '\n')
    # One open proposal per environment, version and mode: a daily run does nothing while it waits.
    # Fail closed: any ls-remote error stops the job, and the branch is matched EXACTLY on the
    # listed ref name (ls-remote patterns tail-match, so a "wip/..." branch must not count).
    - rc=0
    - 'remote=$(git -c "http.extraHeader=Authorization: Basic $auth" ls-remote --heads "https://$CI_SERVER_HOST/$CI_PROJECT_PATH.git" "refs/heads/$branch") || rc=$?'
    - '[ "$rc" -eq 0 ] || { echo "cannot tell whether $branch exists (ls-remote exit $rc)" >&2; exit 1; }'
    - 'if printf "%s\n" "$remote" | awk -v r="refs/heads/$branch" "\$2 == r { f = 1 } END { exit !f }"; then echo "$branch is already proposed"; exit 0; fi'
    - git checkout -b "$branch"
    - sh ci/sheepit/bump-tfvars.sh --file "$SHEEPIT_ENV_FILE" --env release.env --mode "$mode"
    # Step two takes its own snapshot now, after the install was stopped, so it holds every write.
    - if [ "$mode" = step-two ]; then sh ci/sheepit/snapshot-rds.sh --env release.env --identifier "$SHEEPIT_RDS_ID" --kind "$SHEEPIT_RDS_KIND" --out snapshot.env; fi
    - git add -- "$SHEEPIT_ENV_FILE"
    - git -c user.name="sheepit-upgrade" -c user.email="sheepit-upgrade@localhost" commit -m "sheepit $version ($SHEEPIT_ENV_NAME, $mode)" -- "$SHEEPIT_ENV_FILE"
    - 'git -c "http.extraHeader=Authorization: Basic $auth" push -o merge_request.create -o merge_request.remove_source_branch -o merge_request.target="$CI_DEFAULT_BRANCH" -o merge_request.title="Sheepit $version on $SHEEPIT_ENV_NAME ($mode)" "https://$CI_SERVER_HOST/$CI_PROJECT_PATH.git" "$branch"'

sheepit_propose_staging:
  extends: .sheepit_propose
  needs: [sheepit_copy_images, sheepit_snapshot_staging]
  variables:
    {
      SHEEPIT_ENV_FILE: "$SHEEPIT_STAGING_FILE",
      SHEEPIT_ENV_NAME: staging,
      SHEEPIT_RDS_ID: "$SHEEPIT_STAGING_RDS_ID",
    }

sheepit_propose_prod:
  extends: .sheepit_propose
  needs: [sheepit_copy_images, sheepit_snapshot_prod]
  rules:
    - if: '$CI_PIPELINE_SOURCE == "schedule" && $SHEEPIT_UPGRADE_SCHEDULE == "1" && $CI_COMMIT_BRANCH == $CI_DEFAULT_BRANCH && $CI_COMMIT_REF_PROTECTED == "true"'
      when: manual
      allow_failure: false
  variables:
    {
      SHEEPIT_ENV_FILE: "$SHEEPIT_PROD_FILE",
      SHEEPIT_ENV_NAME: prod,
      SHEEPIT_RDS_ID: "$SHEEPIT_PROD_RDS_ID",
    }

# These manual jobs are blocking on purpose (allow_failure: false): a refusal must show as a red job,
# never a warning on a green pipeline.
# Only for a release that is not zero-downtime. Start it after the step-one change is applied and
# the "no tasks left" checks in "Upgrading" above came back empty.
sheepit_step_two_staging:
  extends: .sheepit_propose
  artifacts:
    paths: [snapshot.env]
    when: always
  needs: [sheepit_copy_images, sheepit_snapshot_staging]
  rules:
    - if: '$CI_PIPELINE_SOURCE == "schedule" && $SHEEPIT_UPGRADE_SCHEDULE == "1" && $CI_COMMIT_BRANCH == $CI_DEFAULT_BRANCH && $CI_COMMIT_REF_PROTECTED == "true"'
      when: manual
      allow_failure: false
  variables:
    {
      SHEEPIT_ENV_FILE: "$SHEEPIT_STAGING_FILE",
      SHEEPIT_ENV_NAME: staging,
      SHEEPIT_RDS_ID: "$SHEEPIT_STAGING_RDS_ID",
      SHEEPIT_MODE: step-two,
    }

sheepit_step_two_prod:
  extends: .sheepit_propose
  artifacts:
    paths: [snapshot.env]
    when: always
  needs: [sheepit_copy_images, sheepit_snapshot_prod]
  rules:
    - if: '$CI_PIPELINE_SOURCE == "schedule" && $SHEEPIT_UPGRADE_SCHEDULE == "1" && $CI_COMMIT_BRANCH == $CI_DEFAULT_BRANCH && $CI_COMMIT_REF_PROTECTED == "true"'
      when: manual
      allow_failure: false
  variables:
    {
      SHEEPIT_ENV_FILE: "$SHEEPIT_PROD_FILE",
      SHEEPIT_ENV_NAME: prod,
      SHEEPIT_RDS_ID: "$SHEEPIT_PROD_RDS_ID",
      SHEEPIT_MODE: step-two,
    }

# Your own jobs, shown only to fix the order. Staging applies when its file changes on the default
# branch; production waits for a person every time.
terraform_staging:
  stage: apply
  rules:
    - if: '$CI_PIPELINE_SOURCE == "push" && $CI_COMMIT_BRANCH == $CI_DEFAULT_BRANCH && $CI_COMMIT_REF_PROTECTED == "true"'
      changes: ["envs/staging/sheepit.auto.tfvars.json"]
  script: ["./ci/terraform-apply.sh staging"]

terraform_prod:
  stage: apply
  rules:
    - if: '$CI_PIPELINE_SOURCE == "push" && $CI_COMMIT_BRANCH == $CI_DEFAULT_BRANCH && $CI_COMMIT_REF_PROTECTED == "true"'
      changes: ["envs/prod/sheepit.auto.tfvars.json"]
      when: manual
  script: ["./ci/terraform-apply.sh prod"]
```

What it does, in order:

1. `sheepit_discover` fetches both files, verifies them against your pinned keys, and refuses unless
   the release is newer than the `image_version` in your staging file and lists it as a supported
   source (or, with the signed `stable.seal` of 0.11.0+, crosses no required stop). It ends green
   with nothing to do when there is no newer release.
2. `sheepit_copy_images` verifies the signed files again (a file carried between jobs is never
   trusted, only the signature is) and copies the four images by digest into your registry,
   checking each one. A release that does not pin all four images by digest is refused: a missing
   digest would leave the module pulling that image by tag.
3. For a release that is **not** zero-downtime, `sheepit_snapshot_<env>` takes an RDS snapshot
   (`aws rds create-db-snapshot`, or `create-db-cluster-snapshot` when `SHEEPIT_RDS_KIND` is
   `cluster`) named `sheepit-pre-<db identifier>-<version>-<UTC timestamp>` and waits until it is `available`; the
   job fails on any other outcome. The proposal jobs `need` it, so no merge request that would run
   the migration is opened first. It refuses an existing snapshot name and a malformed identifier,
   and does nothing for a zero-downtime release. Production's snapshot is a blocking manual job: start it
   before `sheepit_propose_prod`; the production proposals stay blocked until it succeeds. Staging's runs on its own.
4. Every propose job verifies once more against the `image_version` of **its own environment**
   (production is not assumed to be where staging is), and does nothing when that environment is
   not behind the release. `sheepit_propose_staging` opens a merge request that edits only your staging variables. When
   the release is zero-downtime eligible that is one merge request (`image_version` and
   `image_digests`); merging it applies staging. Production is a manual job, `sheepit_propose_prod`,
   which opens the same change for `envs/prod` once staging looks right, and your apply job there is
   manual too.
5. A release that is **not** zero-downtime is two merge requests per environment. The first only sets
   `maintenance_stop = true`. After you merge and apply it and confirm no task is left (see
   Upgrading), start `sheepit_step_two_<env>`: it sets `image_version`, `image_digests`,
   `maintenance_ack_version` to the new version, and `maintenance_stop = false` (for a release whose plan
   says zero-downtime but whose upgrade the migrate gate still wants acknowledged, such as 0.8 -> 0.9
   or a multi-minor skip, pass `--needs-ack` to both steps). The bump refuses
   step two unless the file already has `maintenance_stop = true` (step one merged), but that is the
   file, not the running tasks: confirm no task is left before you start it. The step-two job also
   takes its own snapshot at that moment (after the stop), so the restore point holds every write;
   the one from the start of the pipeline only gates the proposals. The migrate step also
   refuses an upgrade that needs the acknowledgement (pending contract stage, multi-minor skip,
   non-zero-downtime release on the way) when it arrives without `maintenance_ack_version`, which
   stops an unattended single-step bump, not a deliberate step two.
6. Step two cannot run in the same pipeline that proposed step one: that pipeline checked out the
   file as it was before you merged, and the bump refuses it. Start step two from the next scheduled
   pipeline (or a new pipeline on the default branch) after step one is merged and applied.
7. A release marked major (an operator action in its release notes) is never proposed: the bump
   refuses, and you read the notes and change the variables by hand.

Limits to know. The pipeline is a reference: its four scripts were exercised against test
fixtures and the YAML was checked for structure, but it has not been run against a GitLab instance. It trusts the runner it runs on and the bot token
you give it, so scope that token to this project's merge requests, protect the default branch, and
mark the token and the registry and AWS credentials as masked and protected. Protected variables are
exposed to **every** protected branch and tag, not only the default branch, so the default branch
must be the only protected ref you trust with them: scope the variables to the `prod` and
`staging` environments, use a protected environment with approvals for production, and give no one
push access to another protected ref. The jobs also run only on the protected default branch, so a
schedule elsewhere cannot run its own copy of the scripts. `OPENSSL` and `SHEEPIT_TOOLS_IMAGE` are
variables too: never set `OPENSSL` in CI (it performs the signature check), and pin the tools image
by digest. A daily pipeline shows as `blocked` while a blocking manual job waits; that is expected.
`maintenance_ack_version` is your statement that the install was stopped; nothing checks that. The
snapshot job proves a snapshot reached `available`, not that it restores: rehearse a restore in staging.

## Rolling back an upgrade

Roll back **forward whenever you can**: in your tfvars file set `image_version` and `image_digests`
back to the previous release (the previous values are in your repository history), merge, and
apply. If the new release did not change the database in a way the old version cannot read, that is
the whole rollback. After a two-step release, **do not simply revert the step-two merge request**:
its base state is the stopped install (`maintenance_stop = true`), so a plain revert scales both
services to zero. Instead edit the file by hand: previous `image_version` and `image_digests`,
`maintenance_stop = false`, and remove `maintenance_ack_version` (or set it to the previous
release's value). **Do not rotate `POSTGRES_APP_PASSWORD` during a rollback**: the
rollback task applies nothing, so it does not re-run the application-role setup that would carry a
new password into the database.

**Restore from the snapshot only for a migration that cannot be reversed forward.** The snapshot is
the one the step-two job took after the stop (or, failing that, `sheepit_snapshot_<env>`'s) (`sheepit-pre-<db identifier>-<version>-<timestamp>`; its name is in the job
log and in `snapshot.env`). A restore creates a **new** DB instance or cluster; it does not rewind the
old one. Restore it (`aws rds restore-db-instance-from-db-snapshot`, or
`restore-db-cluster-from-snapshot` and then an instance in the cluster), point the module's database
settings at the new endpoint in your infrastructure repository, and run the previous release
against it. **Data written after the snapshot is lost**, the same as restoring the backup in the
Compose rollback: events and changes accepted between the snapshot and the restore are not in it,
which is why the step-two job takes its own snapshot once the install is stopped.

Snapshots are manual and nothing deletes them. A release left unapplied makes the staging job take
a new one on every scheduled run, and AWS caps manual snapshots per region (100 by default), so
delete old `sheepit-pre-*` snapshots once a release is settled, or schedule that clean-up yourself.

A zero-downtime release takes no snapshot (nothing stops, and the migration is designed to be
readable by the old version). Take one yourself first if you want a restore point.

## ECS-specific notes

- **One task per service, or more?** Many platforms run every long-lived service at one task. This
  module runs the edge service at two (`edge_desired_count`), which is what keeps the install up
  through a host loss and a rolling upgrade. One works and is supported; it gives up both.
- **WAF.** Allow, on the SDK and dashboard hostnames: `POST /v1/ingest` bodies up to **1 MiB**
  (a default 8 KB body inspection limit blocks real batches), `/v1/config`,
  `/v1/devices/register`, `/v1/devices/*/identify`, `/v1/crashes/report`,
  `/v1/performance/ingest`, `/v1/feedback/sdk` (multipart, up to **3300 KiB** with screenshots), and `/api/auth/*` on the dashboard host (sign-in posts credentials
  and tokens a managed rule set can flag).
  A WAF with the AWS-managed `SizeRestrictions_BODY` rule (8 KB) or any other body-size rule
  will block `POST /v1/feedback/sdk`, whose body reaches about 3.2 MB; give that one route an
  exception.
- **Internal load balancer by default.** People reach the dashboard over your VPN. Expose only the
  SDK hostname publicly, if your apps need it, through its own listener rule.
- **Load balancer timeouts** must be at least 120 seconds (the proxy's upstream budget).
- **X-Forwarded-For.** `trusted_proxies` must be your load balancer's subnet CIDRs and nothing
  wider. On an `append` load balancer the module sets `TRUST_PROXY_HOPS=2` (load balancer, then
  proxy); on `preserve` or `remove` it sets one hop and trusts nothing (item 8 above).
  Both listeners are covered by that one value: the public SDK listener (`:8081`) hands the API a
  single normalised entry, so it resolves the same client at any hop count of 1 or more. Executed
  against the real proxy in the release test suite, with one
  appending proxy standing in for the ALB (an ALB cannot run locally). Confirm once on the real ALB
  with `GET /api/internal/diagnostics/echo-ip` through it. The value is fixed at plan time from the
  ALB's `xff_header_processing.mode`: changing that mode in the console afterwards without
  re-applying leaves the proxy trusting a header the ALB no longer appends. `$client_ip_resolution`
  (only where dogfood is configured) shows `hops_exceeded` on honest traffic when the value is too high;
  `spoof_ignored` is not a reason to raise it.
- **How a task stops.** ECS first deregisters the task from the target groups and waits for the
  load balancer to finish draining it (`deregistration_delay_seconds`). Then the containers stop
  in reverse dependency order: `proxy` depends on `api` and `web`, so `proxy` gets SIGTERM first
  and finishes its in-flight requests (30 seconds before SIGKILL), and only then do `api` and
  `web` get SIGTERM. `api` flips `/health/serving` to 503, waits `shutdown_drain_delay_ms`, and
  drains its jobs and connections within 25 seconds (`api_stop_timeout_seconds`, 35, before
  SIGKILL). The plan refuses a deregistration delay shorter than the drain delay plus 5 seconds.
- **How a task starts.** `postgres-ca`, then `migrate` (`api` waits up to
  `migrate_timeout_seconds` for it to exit 0), then `api` and `web`, then `proxy` (which waits up
  to `migrate_timeout_seconds + api_boot_timeout_seconds` for both to be healthy). In ECS a
  container's `startTimeout` bounds how long the containers depending on it wait, so the module
  sets it on `migrate`, `api` and `web`.
- **First install.** The first tasks build the schema from nothing. `migrate_timeout_seconds` and
  `health_check_grace_period_seconds` (at least `migrate_timeout_seconds + api_boot_timeout_seconds + 120`)
  are sized for that and for slow upgrades; for a large database raise `migrate_timeout_seconds`
  and the grace period together. `api_boot_timeout_seconds` cannot go above 400: the api health
  check kills a container that is not serving ~400 s after it starts.
- **Logs** go to one log group: `edge/<container>/<task>`, `worker/<container>/<task>` and, for
  the one-off tasks, `ops/<container>/<task>`.
- **No backup sidecar.** Use your platform's database backups.
- **Crash symbol storage** is off until you set `symbol_storage_bucket_arn`; see
  [Crash symbol storage](#crash-symbol-storage).
- **Nothing calls home.** No container needs outbound access to Sheepit.

## One-off operator tasks

Some operator commands run once against the database: granting the first install administrator,
and the crash-regroup dry run. On Compose they are `docker compose run --rm migrate ...` and
`docker compose exec api ...`. On ECS the module registers two task definitions for them (a third, `<prefix>-init-secrets`, is
a different kind of task: see below). No
service runs them; you start one with `aws ecs run-task`, it does its job and stops.

| Task definition        | Image             | Container | Default command (no override)                        |
| ---------------------- | ----------------- | --------- | ---------------------------------------------------- |
| `<prefix>-ops-migrate` | `sheepit-migrate` | `migrate` | `install-admin --help`                               |
| `<prefix>-ops-api`     | `sheepit-api`     | `script`  | `node apps/api/dist/scripts/crash-regroup.js --help` |

The optional `<prefix>-init-secrets` task ([init-secrets](#init-secrets), set `init_secrets_image`)
is the one ops-style task that does have a task role, and that role can write the SSM parameters it
may create. Its default command writes (create-only), it is not covered by the `<prefix>-ops-*`
grant, and its own grant is install-time only.

Each of the two also runs `postgres-ca` first, which writes `db_ca_bundle_pem` for `sslmode=verify-full`, the
same init container as the services. Neither has an `api`, `web` or `proxy` container, a port
mapping, a load balancer or a health check. Started without an override, each prints its usage and
exits, so a mistaken run of these two changes nothing.

Do not use the `edge` or `worker` task definition for this. Their essential container is the API
server: a one-off run of the worker definition without a command override starts a second
scheduler process beside the worker service.

**Least privilege.** Both use the module's execution role, which already reads every secret they
hold. Neither of these two has a task role, so no AWS credentials reach the containers
(`cluster_blocks_task_imds` keeps the instance role out). `ops-migrate` gets exactly what the
services' `migrate` container gets: the owner connection string, `POSTGRES_APP_PASSWORD`,
`SHEEPIT_DISTRIBUTION=byoc`, `SHEEPIT_RUNTIME=ecs`, and the extra CA and maintenance
acknowledgement when you set them. `ops-api` gets only `DATABASE_URL` and
`DATABASE_URL_BYPASS_RLS`, the two values the API's scripts read, plus `SHEEPIT_ROLE=api`. It
holds no `JWT_ACCESS_SECRET`, so the API server refuses to start in it, and the role keeps the
schedulers off regardless (an unset role means `all`: the API and every scheduler).

🔴 **Running either one-off task is database-owner access, and access to every install
secret.** Treat `ecs:RunTask` on `<prefix>-ops-*` like the owner's password:

- `ops-migrate`'s command override can name any `sheepit-migrate` script, not only
  `install-admin`: `deploy`, `bootstrap` and `move-to-managed` among them. An explicit script
  also skips the maintenance acknowledgement that stops the services' `migrate` container from
  migrating an ineligible release under live tasks. That is the operator support path, the same
  as `docker compose run --rm migrate <script>` on Compose.
- `ops-api` holds the owner connection string (`DATABASE_URL_BYPASS_RLS`), and its command
  override can run any code in the api image. An environment override can also turn the
  irreversible `crash-regroup.js --apply` on.
- `run-task` can override the task's role (`taskRoleArn`), and IAM cannot tell which slot a passed
  role fills. So `iam:PassRole` on the execution role lets the caller run a task **as** that role
  and read every secret it reads, not only the ones these tasks hold.

Grant these permissions only to people who already hold the database owner credential and the
install's secrets, and take a snapshot before running anything other than `install-admin` or the
dry run.

**What the operator needs.** Run the commands below wherever your platform lets that identity
use the AWS CLI v2 (`aws logs tail` is v2 only): a workstation, a bastion, or a pipeline job when
the account is changed through infrastructure code alone. The identity needs `ecs:RunTask` on
`arn:<partition>:ecs:<region>:<account>:task-definition/<prefix>-ops-*:*` (conditioned on
`ecs:cluster` if you like), `iam:PassRole` on exactly the execution role (`execution_role_arn`
output) and no other role, conditioned on `iam:PassedToService = ecs-tasks.amazonaws.com`,
`ecs:DescribeTasks`, and read access to the log group (`logs:FilterLogEvents`, which
`aws logs tail` uses). If a policy grants instances or roles log access by stream prefix, add
`ops/`. `--propagate-tags TASK_DEFINITION` below copies the module's `tags` onto the task, which
AWS authorizes as tagging on creation: add `ecs:TagResource` conditioned on
`ecs:CreateAction = RunTask`, or drop the flag if your platform does not require tags on tasks. A
tag policy that checks the request's own tags (`aws:RequestTag`) may not see propagated tags; pass
those tags with `--tags key=<k>,value=<v>` instead. The tasks reach Postgres from the services'
subnets and security groups, so they need no new network rule.

**Capacity.** A one-off task needs room on an instance for its containers (`container_sizes.migrate`
for `ops-migrate`, `container_sizes.worker` for `ops-api`, plus 64 MiB for `postgres-ca`). The
commands below place it with your capacity provider (`--capacity-provider-strategy`), as the
services do. AWS documents that a cluster using cluster auto scaling must be given a capacity
provider strategy and not a launch type; `--launch-type EC2` would also skip managed scale-out. If
the call returns a `failures` entry such as `RESOURCE:MEMORY` or `RESOURCE:ENI` (each `awsvpc`
task takes an elastic network interface; see ENI trunking) instead of a task, there was no room:
wait for a rollout to finish, or add an instance. With managed scaling a task can instead wait in
`PROVISIONING` while an instance starts.

### Setting up the shell

The values come from the module's `ops_run_task` output. With
[`examples/complete`](examples/complete/main.tf), which exports the whole module as the
output `sheepit` (use `terraform` in place of `tofu` if that is your binary):

```sh
OPS=$(tofu output -json sheepit | jq -c .ops_run_task)
CLUSTER=$(printf '%s' "$OPS" | jq -r .cluster)
CAPACITY_PROVIDER=$(printf '%s' "$OPS" | jq -r .capacity_provider_name)
NETWORK=$(printf '%s' "$OPS" | jq -r .network_configuration)
LOG_GROUP=$(printf '%s' "$OPS" | jq -r .log_group_name)
OPS_MIGRATE=$(printf '%s' "$OPS" | jq -r .migrate.task_definition_arn)
OPS_API=$(printf '%s' "$OPS" | jq -r .api.task_definition_arn)
```

If your root module does not re-export the module, add an output for `module.<name>.ops_run_task`,
or copy the values from `tofu output`. The task definition ARNs name a revision: run this block
again after every apply, so a one-off task runs the release you just deployed. `network_configuration` is already the JSON that
`--network-configuration` takes: the services' subnets and security groups.

### Grant the first install admin

A fresh install has no install administrator, so nobody sees the Admin area (People, Updates,
Connect guides). Sign in once with the account that should get it (through SSO when the install
has it), so the account exists. Then:

```sh
TASK=$(aws ecs run-task \
  --cluster "$CLUSTER" \
  --task-definition "$OPS_MIGRATE" \
  --capacity-provider-strategy capacityProvider="$CAPACITY_PROVIDER",weight=1 \
  --network-configuration "$NETWORK" \
  --propagate-tags TASK_DEFINITION \
  --started-by sheepit-install-admin \
  --overrides '{"containerOverrides":[{"name":"migrate","command":["install-admin","grant","admin@example.com"]}]}' \
  --query 'tasks[0].taskArn' --output text)
echo "$TASK"
```

`echo` printing `None` (or nothing) means ECS did not place the task: run the same command without `--query`
and `--output` to see the `failures` list. Then wait for it to stop, read the exit codes, and read
its log:

```sh
aws ecs wait tasks-stopped --cluster "$CLUSTER" --tasks "$TASK"
aws ecs describe-tasks --cluster "$CLUSTER" --tasks "$TASK" \
  --query 'tasks[0].{stoppedReason:stoppedReason,containers:containers[].{name:name,exitCode:exitCode,reason:reason}}'
aws logs tail "$LOG_GROUP" --log-stream-name-prefix "ops/migrate/${TASK##*/}" --since 1h
```

It worked when `migrate` exited `0` and the log ends with `outcome=granted` (or
`outcome=already_granted`) and an `audit_log id=`. Reload the dashboard as that account (sign
in again if it was already open): the Admin area appears.
The other exit codes come from the command itself:

- `1`, refused: `outcome=refused_unknown_user` (the account has not signed in yet),
  `refused_deleted_user`, or `refused_ambiguous_email` (two accounts differ only by letter case).
- `2`, usage or environment: `outcome=refused_missing_table` (the services have not migrated the
  database yet: wait for the first rollout), `refused_connection_error` (the code is printed, the
  connection string never is), `refused_missing_database_url` or `refused_not_byoc` (a task
  definition that is not this module's), `refused_write_error` (the grant was not written), or a
  typo in the command.
- `postgres-ca` not `0`, or no exit code with a `stoppedReason`: the task did not start the
  command. The reason names it (image pull, a secret the execution role cannot read).

`aws ecs wait tasks-stopped` polls every 6 seconds and gives up with exit code 255 after 100
checks; run it again if a slow start outlasts it.

The email is in the task's overrides and in its log, so anyone who can describe the task or read
the log group sees it.

**List and revoke.** The same command with a different override:

```sh
--overrides '{"containerOverrides":[{"name":"migrate","command":["install-admin","list"]}]}'
--overrides '{"containerOverrides":[{"name":"migrate","command":["install-admin","revoke","admin@example.com"]}]}'
```

`list` prints every account holding install-admin (email, when, how, SSO-managed, verified,
active or deleted) and ends `outcome=listed count=<n>`. `revoke` ends `outcome=revoked` or
`outcome=not_granted`. Both exit `0` on success. Every grant and revoke writes an audit log row.
Grant install-admin to as few accounts as the install needs, and never staff `ADMIN` instead: the
release bundle's install runbook, section 5, "The first account is not an install administrator".

### Crash regroup dry run

The dry run reads every crash group and prints, per project, how many groups would be renamed,
split or merged. It writes nothing. Run it from `ops-api`:

```sh
TASK=$(aws ecs run-task \
  --cluster "$CLUSTER" \
  --task-definition "$OPS_API" \
  --capacity-provider-strategy capacityProvider="$CAPACITY_PROVIDER",weight=1 \
  --network-configuration "$NETWORK" \
  --propagate-tags TASK_DEFINITION \
  --started-by sheepit-crash-regroup \
  --overrides '{"containerOverrides":[{"name":"script","command":["node","apps/api/dist/scripts/crash-regroup.js"]}]}' \
  --query 'tasks[0].taskArn' --output text)
echo "$TASK"
aws logs tail "$LOG_GROUP" --log-stream-name-prefix "ops/script/${TASK##*/}" --follow
```

If `echo` printed `None`, the task was not placed (see above) and there is nothing to follow.
Stop following with Ctrl-C once the report is printed, then check `script` exited `0` with the
`describe-tasks` command above. If it reports `0 group(s) examined` while the dashboard lists crash groups recorded before
this release, it read nothing: check that `DATABASE_URL_BYPASS_RLS` is the owner's connection
string. A large install can take many minutes (the dry run's own budget
is 30). Applying the regroup is the sweeper's job, which runs on the worker once
`SHEEPIT_CRASH_REGROUP_ENABLED = "1"` is in `api_environment`; read the dry run first, because it
cannot be undone.

### Running your own task definitions

If your platform does not run this module and writes its own ECS task definitions, register one
for these jobs on the same terms:

- **Image:** `<your registry>/sheepit-migrate@<digest>` of the release you run (the digest from
  the release manifest), the same image your migrate step uses. Keep the image's entrypoint
  (`/usr/local/bin/sheepit-migrate`); it passes the command's arguments to the script runner, so
  the command is `["install-admin", "grant", "<email>"]`, `["install-admin", "list"]` or
  `["install-admin", "revoke", "<email>"]`.
- **Environment:** `SHEEPIT_DISTRIBUTION=byoc`. Without it the command refuses (exit 2,
  `outcome=refused_not_byoc`).
- **Secret:** `DATABASE_URL` set to the database owner's connection string, the one your migrate
  step uses. `install-admin` needs nothing else. Its `sslrootcert` must name a file that exists in
  the container: this module writes the CA bundle into a task volume with an init container
  (`postgres-ca`) before the job starts, and yours needs the same, or a path your image provides.
- **No** port mappings, load balancer, health check or task role. Put it on the subnets and
  security groups your services use, so it can reach Postgres.
- **One job per task.** Do not reuse a task definition whose essential container is the API: run
  without its override, it starts a second API or scheduler.

For the crash-regroup dry run the image is `sheepit-api@<digest>`, the command
`["node", "apps/api/dist/scripts/crash-regroup.js"]`, and the secrets `DATABASE_URL` (the app
login's connection string) and `DATABASE_URL_BYPASS_RLS` (the owner's), with the same CA file. Set
`SHEEPIT_ROLE=api`, give it no other API secret, and never let it run the image's default command,
which starts the API server.

## Crash symbol storage

`sheepit symbols upload` stores symbol files in object storage, and the API symbolicates crash
reports with them. Without a bucket every symbols request answers `501 STORAGE_NOT_CONFIGURED`.
On ECS the only backend is your own S3 bucket, reached through the **task role**: the module
never takes an access key (`api_environment` refuses `SHEEPIT_S3_ACCESS_KEY_ID` and the
backend selector), and the filesystem backend is not offered, because task storage is lost with
the task and each edge task has its own.

```hcl
symbol_storage_bucket_arn  = "arn:<partition>:s3:::example-sheepit-symbols"
symbol_storage_key_prefix  = "sheepit/"                                  # the default
symbol_storage_kms_key_arn = "arn:<partition>:kms:<region>:<account>:key/<id>"   # only for SSE-KMS
```

The module gives the api and worker containers `SHEEPIT_STORAGE_BACKEND=s3`, the bucket name,
the prefix and the region, and with a KMS key `SHEEPIT_S3_SSE=aws:kms` plus the key. The bucket,
prefix and region come from the same inputs as the policy below, so they cannot disagree. The
region is the install's unless you set `symbol_storage_region`, and it must be the bucket's real
region: a wrong one fails every upload (and, with SSE-KMS, can never match the KMS condition). Use
a bucket for Sheepit alone, or one whose other keys are not secret by name (see `s3:ListBucket`
below). Keep Block Public Access on; nothing here needs a public object.

**The task role's policy.** A created task role gets exactly this; a role you supply in
`task_role_arn` needs it attached by you. The `task_role_policy_json` output renders it with your
values:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "SymbolObjects",
      "Effect": "Allow",
      "Action": ["s3:PutObject", "s3:GetObject", "s3:DeleteObject", "s3:AbortMultipartUpload"],
      "Resource": ["arn:<partition>:s3:::<bucket>/<prefix>*"]
    },
    {
      "Sid": "SymbolBucketList",
      "Effect": "Allow",
      "Action": ["s3:ListBucket"],
      "Resource": ["arn:<partition>:s3:::<bucket>"]
    },
    {
      "Sid": "SymbolKmsViaS3",
      "Effect": "Allow",
      "Action": ["kms:GenerateDataKey", "kms:Decrypt"],
      "Resource": ["arn:<partition>:kms:<region>:<account>:key/<id>"],
      "Condition": { "StringEquals": { "kms:ViaService": "s3.<bucket region>.amazonaws.com" } }
    }
  ]
}
```

Leave out the third statement unless the bucket uses SSE-KMS with a customer-managed key. `s3:ListBucket` is deliberately not narrowed with
an `s3:prefix` condition: S3 answers a request for a missing key with 404 only to a caller that
may list the bucket, and 403 otherwise, and the API must see a missing file as missing (to
accept a re-upload of a lost file, for one). The role can therefore list key names elsewhere in
the bucket, but read and write only under the prefix. An `s3:prefix` condition is your call on
your own role; if missing files then come back as 403, uploads of a lost file fail with a
storage error instead of healing.

**What your platform team adds outside this module.** The role policy is half of the grant when
the bucket or the key is not plain same-account:

- **A bucket in another account** needs a bucket policy allowing the task role's ARN
  (`task_role_arn` output) the same object actions on `<bucket>/<prefix>*` and `s3:ListBucket` on
  the bucket. Without it every upload fails as a storage denial, after a green apply.
- **A customer-managed KMS key** in the bucket's region. In the same account, its key policy
  must either delegate to IAM (the default key policy's account-root statement) or name the task
  role for `kms:GenerateDataKey` and `kms:Decrypt`. A key in **another account** always needs a
  key-policy statement naming the task role's ARN, in addition to the role policy. The CI
  runner's presigned uploads are signed as the task role, so they need nothing more.
- **A permissions boundary or SCP** must allow every action above. One that denies
  `s3:PutObject`, `s3:GetObject` or the KMS actions fails uploads as a storage denial; one that
  denies only `s3:ListBucket` turns every missing file into a 403, so a lost file cannot be
  replaced by uploading it again.

To check the wiring end to end, upload one symbol file from CI (`sheepit symbols upload`) and
look for `processed` or `already_uploaded`; a storage error names the refused operation.

**Uploads from CI.** By default (`SHEEPIT_STORAGE_PRESIGN` absent, meaning `put`) the API hands
the CLI a signed URL valid for minutes and the CLI uploads straight to S3, signed with the task
role's credentials. So your CI runner must reach the bucket's S3 endpoint. The CLI is not a
browser, so the bucket needs **no CORS rule**. If your bucket policy admits only your VPC
endpoint (`aws:SourceVpce`), or the runner cannot reach S3, set
`api_environment = { SHEEPIT_STORAGE_PRESIGN = "off" }`: uploads then pass through the API as
`PUT /v1/symbols/uploads/<id>/content` bodies of up to **8 MiB**, so give that route a WAF
body-size exception like the ones under ECS-specific notes. The tasks reach S3 over your NAT or
a gateway VPC endpoint; SSE-KMS also needs KMS, which a gateway endpoint does not serve: NAT,
or a KMS interface endpoint with private DNS on and the tasks' security group allowed on
TCP 443. With `HTTPS_PROXY` set, add the S3 and KMS hosts to `NO_PROXY` to keep
that traffic off the proxy.

**Regrouping existing crashes.** Symbolication changes how crashes are grouped; the sweeper that
moves older groups is off until `SHEEPIT_CRASH_REGROUP_ENABLED = "1"` in `api_environment`. It
cannot be undone: read its dry run first. The command is in the release bundle's install runbook
(section 6, "Crash symbol storage"). On ECS, run the dry run as a one-off task: see
[Crash regroup dry run](#crash-regroup-dry-run). This module does not turn on ECS Exec.

## Inputs

| Name                                | Required | Default   | Description                                                                    |
| ----------------------------------- | -------- | --------- | ------------------------------------------------------------------------------ |
| `tags`                              | yes      |           | Tags on every resource, propagated to tasks.                                   |
| `ecs_cluster`                       | yes      |           | Cluster ARN or name.                                                           |
| `capacity_provider_name`            | yes      |           | The cluster's EC2 capacity provider.                                           |
| `vpc_id`                            | yes      |           | VPC of the subnets and the load balancer.                                      |
| `subnet_ids`                        | yes      |           | Private subnets for the tasks, in two or more AZs.                             |
| `security_group_ids`                | yes      |           | Task security groups.                                                          |
| `trusted_proxies`                   | yes      |           | The load balancer's subnet CIDRs.                                              |
| `dashboard_listener_arn`            | yes      |           | Listener for the dashboard hostname.                                           |
| `dashboard_listener_rule`           | yes      |           | `{ priority, host_headers, path_patterns, http_headers }`.                     |
| `sdk_listener_arn`                  | no       | `null`    | Listener for the SDK hostname.                                                 |
| `sdk_listener_rule`                 | no       | `null`    | Required with `sdk_listener_arn`.                                              |
| `db_host`                           | yes      |           | Postgres hostname (for `database_url_formats`).                                |
| `db_port`                           | no       | `5432`    |                                                                                |
| `db_name`                           | no       | `sheepit` |                                                                                |
| `db_ca_bundle_pem`                  | yes      |           | CA bundle for `sslmode=verify-full`.                                           |
| `secret_arns`                       | yes      |           | See [Secrets](#secrets).                                                       |
| `optional_secret_arns`              | no       | `{}`      | Optional secrets by variable name.                                             |
| `api_environment`                   | no       | `{}`      | Optional documented settings.                                                  |
| `extra_ca_bundle_pem`               | no       | `null`    | Extra roots the API trusts for outbound HTTPS; sets `NODE_EXTRA_CA_CERTS`.     |
| `kms_key_arn`                       | no       | `null`    | Key the execution role may decrypt with.                                       |
| `execution_role_arn`                | no       | `null`    | Bring your own; it needs `execution_role_policy_json`.                         |
| `task_role_arn`                     | no       | `null`    | Bring your own; with a symbol bucket it needs `task_role_policy_json`.         |
| `permissions_boundary_arn`          | no       | `null`    | Boundary on created roles.                                                     |
| `role_name_prefix`                  | no       | `""`      | Prefix for created role names.                                                 |
| `iam_role_path`                     | no       | `/`       | Path for created roles.                                                        |
| `log_group_name`                    | no       | `null`    | Existing log group; otherwise `/sheepit/<prefix>` is created.                  |
| `log_retention_days`                | no       | `30`      | For a created log group.                                                       |
| `image_registry`                    | yes      |           | Registry host and path prefix of your mirror.                                  |
| `image_version`                     | yes      |           | Release to run.                                                                |
| `image_digests`                     | no       | `{}`      | All four of `proxy`, `web`, `api`, `migrate` → `sha256:…`, or none.            |
| `symbol_storage_bucket_arn`         | no       | `null`    | S3 bucket for crash symbol files; null leaves symbol upload off.               |
| `symbol_storage_key_prefix`         | no       | see file  | `sheepit/` by default; the policy and the API share it.                        |
| `symbol_storage_region`             | no       | `null`    | The bucket's region; null means the install's.                                 |
| `symbol_storage_kms_key_arn`        | no       | `null`    | KMS key for an SSE-KMS bucket; needs the bucket.                               |
| `cpu_architecture`                  | no       | `X86_64`  | `X86_64` or `ARM64`.                                                           |
| `public_url`                        | yes      |           | `https://` dashboard origin.                                                   |
| `name_prefix`                       | no       | `sheepit` | Prefix for every name.                                                         |
| `edge_desired_count`                | no       | `2`       | Edge tasks, at least 1.                                                        |
| `edge_deployment_maximum_percent`   | no       | `200`     | 101–200; must leave room for one new task (ECS rounds down).                   |
| `maintenance_stop`                  | no       | `false`   | Scale both services to 0 (step 1 of an ineligible release).                    |
| `maintenance_ack_version`           | no       | `null`    | Step 2 when the migrate gate asks (see Upgrading); must equal `image_version`. |
| `container_sizes`                   | no       | see file  | `cpu` and `memory` per container.                                              |
| `shutdown_drain_delay_ms`           | no       | `6000`    | 0–10000.                                                                       |
| `deregistration_delay_seconds`      | no       | `30`      | At least the drain delay plus 5 s.                                             |
| `api_stop_timeout_seconds`          | no       | `35`      | 35–120.                                                                        |
| `migrate_timeout_seconds`           | no       | `600`     | How long `api` waits for `migrate`.                                            |
| `api_boot_timeout_seconds`          | no       | `400`     | API boot after migration; with the row above, how long `proxy` waits.          |
| `health_check_grace_period_seconds` | no       | `1120`    | At least `migrate_timeout_seconds` + `api_boot_timeout_seconds` + 120.         |
| `cluster_instance_count`            | yes      |           | Instances available; at least the rollout's edge task count (4).               |
| `cluster_blocks_task_imds`          | yes      |           | Must be `true`: every agent runs with `ECS_AWSVPC_BLOCK_IMDS=true`.            |

## Outputs

| Name                                                     | Description                                                                                                |
| -------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------- |
| `edge_service_name`, `worker_service_name`               | The two services.                                                                                          |
| `edge_task_definition_arn`, `worker_task_definition_arn` | The revisions this apply registered.                                                                       |
| `dashboard_target_group_arn`, `sdk_target_group_arn`     | The target groups (SDK is null without a listener).                                                        |
| `log_group_name`                                         | Where every container logs.                                                                                |
| `execution_role_arn`, `task_role_arn`                    | The roles in use.                                                                                          |
| `execution_role_policy_json`                             | What a supplied execution role must grant.                                                                 |
| `task_role_policy_json`                                  | What a supplied task role must grant (null: nothing).                                                      |
| `database_url_formats`                                   | The exact shape of the two connection-string secrets.                                                      |
| `ops_task_definition_arn`, `ops_api_task_definition_arn` | The one-off task definitions this apply registered.                                                        |
| `ops_run_task`                                           | What `aws ecs run-task` needs for them. It gains `init_secrets` (null unless `init_secrets_image` is set). |

A complete caller is in [`examples/complete`](examples/complete/main.tf).
