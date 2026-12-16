# Every plain environment variable the module sets, in one file. Each name must exist in the
# Compose runtime contract (compose.byoc.yml in the release bundle), the API's env schema or the
# image's own Dockerfile ENV; Sheepit's release CI enforces it. Two names are agreed interfaces
# not yet parsed by the images: SHEEPIT_RUNTIME (the update screen reads it) and
# SHEEPIT_MAINTENANCE_ACK (read by the migrate entrypoint's upgrade gate, which SHEEPIT_RUNTIME=ecs switches on: needed while a pending stage is not additive, a move spans more than one minor, or a release on the way is not zero-downtime). Unknown variables are ignored by
# the API's env schema, so setting them ahead of the parser is safe.

locals {
  # Shared by the api container on the edge task and the worker. Mirrors compose.byoc.yml's
  # `api` service; values the bundle derives from .env are derived here from inputs.
  uses_proxy = contains(keys(var.api_environment), "HTTPS_PROXY") || contains(keys(var.api_environment), "HTTP_PROXY")
  extra_ca   = var.extra_ca_bundle_pem == null ? {} : { NODE_EXTRA_CA_CERTS = "/etc/sheepit/extra-ca.pem" }

  # Node ignores HTTPS_PROXY unless NODE_USE_ENV_PROXY=1. NO_PROXY keeps the operator's list and
  # always adds loopback (the in-task web and proxy containers), as compose.byoc.yml does.
  proxy_derived = local.uses_proxy ? {
    NODE_USE_ENV_PROXY = "1"
    NO_PROXY           = join(",", compact([lookup(var.api_environment, "NO_PROXY", ""), "localhost,127.0.0.1,::1,169.254.169.254,169.254.170.2"]))
  } : {}

  # Crash symbol storage, derived from the symbol_storage_* inputs so the bucket and prefix the
  # api uses are the ones the task role's policy (iam.tf) grants. Absent bucket: no backend, and
  # every symbols request answers 501. Credentials always come from the task role.
  symbol_bucket_name = var.symbol_storage_bucket_arn == null ? null : split(":::", var.symbol_storage_bucket_arn)[1]
  symbol_region      = coalesce(var.symbol_storage_region, local.region)
  storage_derived = var.symbol_storage_bucket_arn == null ? {} : merge(
    {
      SHEEPIT_STORAGE_BACKEND = "s3"
      SHEEPIT_S3_BUCKET       = local.symbol_bucket_name
      SHEEPIT_S3_KEY_PREFIX   = var.symbol_storage_key_prefix
      SHEEPIT_S3_REGION       = local.symbol_region
    },
    var.symbol_storage_kms_key_arn == null ? {} : {
      SHEEPIT_S3_SSE            = "aws:kms"
      SHEEPIT_S3_SSE_KMS_KEY_ID = var.symbol_storage_kms_key_arn
    },
  )

  api_common_environment = merge(var.api_environment, local.extra_ca, local.proxy_derived, local.storage_derived, {
    SHEEPIT_DISTRIBUTION        = "byoc"
    SHEEPIT_RUNTIME             = "ecs"
    SHEEPIT_VERSION             = var.image_version
    INGEST_ACCEPTANCE           = "postgres"
    INGEST_STREAM_MAXLEN        = "100000"
    DLQ_MAXLEN                  = "10000"
    PAYMENT_PROVIDER            = "none"
    FRONTEND_URL                = var.public_url
    OAUTH_ENDUSER_CALLBACK_BASE = "${var.public_url}/api"
    # Derived from the dashboard load balancer's X-Forwarded-For mode (tg.tf). With `append`
    # the load balancer adds the client and the in-task proxy adds the load balancer, so two
    # hops, and only together with TRUSTED_PROXIES narrowed to trusted_proxies below: section 3
    # (a1) of the release bundle's README.md, where the two settings are one decision. Any other
    # mode is section 3's "no safe configuration": one hop, trust nothing.
    TRUST_PROXY_HOPS        = local.dashboard_appends ? "2" : "1"
    SHUTDOWN_DRAIN_DELAY_MS = tostring(var.shutdown_drain_delay_ms)
  })

  api_environment_edge   = merge(local.api_common_environment, { SHEEPIT_ROLE = "api" })
  api_environment_worker = merge(local.api_common_environment, { SHEEPIT_ROLE = "worker" })

  # Containers in one awsvpc task share a network namespace, so the upstreams are loopback.
  web_environment = {
    API_BACKEND_URL = "http://127.0.0.1:3001"
    # The web image sets this too (its Dockerfile). Next.js binds to HOSTNAME, and a
    # container runtime that fills it with the container's own hostname would stop the
    # server answering on 127.0.0.1; pinning it in the task removes the dependency.
    HOSTNAME = "0.0.0.0"
  }

  proxy_environment = {
    SITE_ADDRESS        = ":8080"
    SDK_SITE_ADDRESS    = ":8081"
    API_UPSTREAM        = "127.0.0.1:3001"
    WEB_UPSTREAM        = "127.0.0.1:3000"
    TRUSTED_PROXIES     = local.dashboard_appends ? join(" ", var.trusted_proxies) : ""
    SHEEPIT_SDK_FRONT   = local.sdk_appends ? "custom" : "none"
    SDK_TRUSTED_PROXIES = local.sdk_appends ? join(" ", var.trusted_proxies) : ""
  }

  # The one-off api-image task (ops.tf): what an api-image script needs besides the two database
  # secrets. The server cannot start in it (its config requires JWT_ACCESS_SECRET, which this
  # task does not hold), and SHEEPIT_ROLE=api keeps the schedulers off even if that changes: an
  # unset role means `all`, the API plus every scheduler.
  ops_api_environment = merge(local.extra_ca, {
    SHEEPIT_DISTRIBUTION = "byoc"
    SHEEPIT_RUNTIME      = "ecs"
    SHEEPIT_ROLE         = "api"
  })

  migrate_environment = merge(
    # SHEEPIT_RUNTIME=ecs switches on the migrate entrypoint's upgrade gate.
    { SHEEPIT_DISTRIBUTION = "byoc", SHEEPIT_RUNTIME = "ecs" },
    local.extra_ca,
    var.maintenance_ack_version == null ? {} : { SHEEPIT_MAINTENANCE_ACK = var.maintenance_ack_version },
  )
}
