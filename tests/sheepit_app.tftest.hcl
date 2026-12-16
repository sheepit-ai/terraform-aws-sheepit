# Contract tests for the sheepit-app module, run with a mocked AWS provider: no account, no
# credentials, no network beyond the provider download. scripts/check.sh runs this file under
# both OpenTofu and Terraform. The values below are placeholders (documentation account, .invalid
# hosts), never a real install's.

mock_provider "aws" {
  mock_data "aws_partition" {
    defaults = {
      partition  = "aws"
      dns_suffix = "amazonaws.com"
    }
  }
  mock_data "aws_caller_identity" {
    defaults = {
      account_id = "111122223333"
    }
  }
  mock_data "aws_lb_listener" {
    defaults = {
      load_balancer_arn = "arn:aws:elasticloadbalancing:us-east-1:111122223333:loadbalancer/app/platform/0123456789abcdef"
    }
  }
  mock_data "aws_lb" {
    defaults = {
      load_balancer_type         = "application"
      xff_header_processing_mode = "append"
    }
  }
  mock_data "aws_cloudwatch_log_group" {
    defaults = {
      arn = "arn:aws:logs:us-east-1:111122223333:log-group:platform-logs"
    }
  }
  mock_resource "aws_cloudwatch_log_group" {
    defaults = {
      arn = "arn:aws:logs:us-east-1:111122223333:log-group:/sheepit/sheepit"
    }
  }
  mock_resource "aws_iam_role" {
    defaults = {
      arn = "arn:aws:iam::111122223333:role/sheepit-mock"
    }
  }
  mock_resource "aws_lb_target_group" {
    defaults = {
      arn = "arn:aws:elasticloadbalancing:us-east-1:111122223333:targetgroup/sheepit-mock/0123456789abcdef"
    }
  }
  mock_resource "aws_ecs_task_definition" {
    defaults = {
      arn = "arn:aws:ecs:us-east-1:111122223333:task-definition/sheepit-mock:1"
    }
  }
}

variables {
  tags                   = { workload = "sheepit" }
  ecs_cluster            = "platform-ec2"
  capacity_provider_name = "platform-ec2-x86"
  vpc_id                 = "vpc-0123456789abcdef0"
  subnet_ids             = ["subnet-0123456789abcdef0", "subnet-0fedcba9876543210"]
  security_group_ids     = ["sg-0123456789abcdef0"]
  trusted_proxies        = ["10.20.30.0/27", "10.20.31.0/27"]

  cluster_instance_count   = 4
  cluster_blocks_task_imds = true

  dashboard_listener_arn  = "arn:aws:elasticloadbalancing:us-east-1:111122223333:listener/app/platform/0123456789abcdef/0123456789abcdef"
  dashboard_listener_rule = { priority = 100, host_headers = ["sheepit.example.invalid"] }
  sdk_listener_arn        = "arn:aws:elasticloadbalancing:us-east-1:111122223333:listener/app/platform/0123456789abcdef/fedcba9876543210"
  sdk_listener_rule       = { priority = 101, host_headers = ["sdk.sheepit.example.invalid"] }

  db_host          = "db.example.invalid"
  db_ca_bundle_pem = "-----BEGIN CERTIFICATE-----\nUExBQ0VIT0xERVI=\n-----END CERTIFICATE-----\n"

  secret_arns = {
    database_url            = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/database-url-AbCdEf"
    database_url_bypass_rls = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/database-url-owner-AbCdEf"
    postgres_app_password   = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/app-password-AbCdEf"
    redis_url               = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/redis-url-AbCdEf"
    jwt_access_secret       = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/jwt-AbCdEf"
    sdk_directory_hmac_key  = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/sdk-hmac-AbCdEf"
    api_key_encryption_key  = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/api-key-enc-AbCdEf"
    internal_service_token  = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/internal-AbCdEf"
    monitoring_scrape_token = "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/monitoring-scrape-token"
  }

  image_registry = "registry.example.invalid/mirror"
  image_version  = "0.6.0"
  public_url     = "https://sheepit.example.invalid"
}

# ── (2) image references, (3) worker singleton, (4) rollout shape, (5) secrets by ARN ─────────

run "defaults" {
  command = apply

  assert {
    condition = {
      for c in jsondecode(aws_ecs_task_definition.edge.container_definitions) : c.name => c.image
      } == {
      "postgres-ca" = "registry.example.invalid/mirror/sheepit-migrate:0.6.0"
      "migrate"     = "registry.example.invalid/mirror/sheepit-migrate:0.6.0"
      "api"         = "registry.example.invalid/mirror/sheepit-api:0.6.0"
      "web"         = "registry.example.invalid/mirror/sheepit-web-byoc:0.6.0"
      "proxy"       = "registry.example.invalid/mirror/sheepit-proxy:0.6.0"
    }
    error_message = "edge images must be exactly <image_registry>/<repository>:<image_version>"
  }

  assert {
    condition = {
      for c in jsondecode(aws_ecs_task_definition.worker.container_definitions) : c.name => c.image
      } == {
      "postgres-ca" = "registry.example.invalid/mirror/sheepit-migrate:0.6.0"
      "migrate"     = "registry.example.invalid/mirror/sheepit-migrate:0.6.0"
      "api"         = "registry.example.invalid/mirror/sheepit-api:0.6.0"
    }
    error_message = "worker images must be exactly <image_registry>/<repository>:<image_version>"
  }

  assert {
    condition     = aws_ecs_service.worker.desired_count == 1 && aws_ecs_service.worker.deployment_minimum_healthy_percent == 0 && aws_ecs_service.worker.deployment_maximum_percent == 100
    error_message = "worker must be exactly one task, stop-then-start (0/100)"
  }

  assert {
    condition     = aws_ecs_service.edge.desired_count == 2 && aws_ecs_service.edge.deployment_minimum_healthy_percent == 100 && aws_ecs_service.edge.deployment_maximum_percent == 200
    error_message = "edge must default to 2 tasks rolling at 100/200"
  }

  assert {
    condition     = aws_ecs_service.edge.deployment_circuit_breaker[0].enable && aws_ecs_service.edge.deployment_circuit_breaker[0].rollback && aws_ecs_service.worker.deployment_circuit_breaker[0].enable && aws_ecs_service.worker.deployment_circuit_breaker[0].rollback
    error_message = "both services need the deployment circuit breaker with rollback"
  }

  assert {
    condition     = [for p in aws_ecs_service.edge.placement_constraints : p.type] == ["distinctInstance"] && [for s in aws_ecs_service.edge.ordered_placement_strategy : "${s.type}:${s.field}"] == ["spread:attribute:ecs.availability-zone"]
    error_message = "edge must spread across AZs with one task per instance"
  }

  assert {
    condition = alltrue([
      for c in jsondecode(aws_ecs_task_definition.edge.container_definitions) :
      c.essential == contains(["api", "web", "proxy"], c.name)
    ])
    error_message = "only api, web and proxy are essential; postgres-ca and migrate run to completion"
  }

  assert {
    condition = alltrue([
      for c in jsondecode(aws_ecs_task_definition.edge.container_definitions) :
      c.name != "api" || (c.stopTimeout >= 35 && c.dependsOn == [{ containerName = "migrate", condition = "SUCCESS" }])
    ])
    error_message = "api must wait for migrate to succeed and get at least 35 s to drain"
  }

  assert {
    condition = {
      for c in jsondecode(aws_ecs_task_definition.edge.container_definitions) : c.name => {
        for s in try(c.secrets, []) : s.name => s.valueFrom
      } if c.name == "migrate"
      }["migrate"] == {
      DATABASE_URL          = var.secret_arns.database_url_bypass_rls
      POSTGRES_APP_PASSWORD = var.secret_arns.postgres_app_password
    }
    error_message = "migrate runs as the owner and receives the app role's password, both by ARN"
  }

  assert {
    condition = {
      for c in jsondecode(aws_ecs_task_definition.edge.container_definitions) : c.name => {
        for s in try(c.secrets, []) : s.name => s.valueFrom
      } if c.name == "api"
      }["api"] == {
      DATABASE_URL            = var.secret_arns.database_url
      DATABASE_URL_BYPASS_RLS = var.secret_arns.database_url_bypass_rls
      REDIS_URL               = var.secret_arns.redis_url
      JWT_ACCESS_SECRET       = var.secret_arns.jwt_access_secret
      SDK_DIRECTORY_HMAC_KEY  = var.secret_arns.sdk_directory_hmac_key
      API_KEY_ENCRYPTION_KEY  = var.secret_arns.api_key_encryption_key
      INTERNAL_SERVICE_TOKEN  = var.secret_arns.internal_service_token
      MONITORING_SCRAPE_TOKEN = var.secret_arns.monitoring_scrape_token
    }
    error_message = "api secrets must be exactly the supplied ARNs"
  }

  assert {
    condition = alltrue(flatten([
      for td in [aws_ecs_task_definition.edge, aws_ecs_task_definition.worker] : [
        for c in jsondecode(td.container_definitions) : [
          for e in try(c.environment, []) : !can(regex("(SECRET|PASSWORD|PASS|TOKEN|_KEY|DATABASE_URL|REDIS_URL)", e.name))
        ]
      ]
    ]))
    error_message = "no secret-bearing variable may be passed as a plain environment value"
  }

  assert {
    condition = {
      for c in jsondecode(aws_ecs_task_definition.edge.container_definitions) : c.name => {
        for e in try(c.environment, []) : e.name => e.value
      } if c.name == "api"
    }["api"]["SHEEPIT_ROLE"] == "api"
    error_message = "the edge api container runs SHEEPIT_ROLE=api"
  }

  assert {
    condition = {
      for c in jsondecode(aws_ecs_task_definition.worker.container_definitions) : c.name => {
        for e in try(c.environment, []) : e.name => e.value
      } if c.name == "api"
    }["api"]["SHEEPIT_ROLE"] == "worker"
    error_message = "the worker container runs SHEEPIT_ROLE=worker"
  }

  assert {
    condition = {
      for c in jsondecode(aws_ecs_task_definition.edge.container_definitions) : c.name => {
        for e in try(c.environment, []) : e.name => e.value
      } if c.name == "api"
    }["api"]["SHEEPIT_RUNTIME"] == "ecs"
    error_message = "api must carry SHEEPIT_RUNTIME=ecs"
  }

  assert {
    condition = [
      for c in jsondecode(aws_ecs_task_definition.edge.container_definitions) : { for e in try(c.environment, []) : e.name => e.value } if c.name == "migrate"
    ][0]["SHEEPIT_RUNTIME"] == "ecs"
    error_message = "migrate must carry SHEEPIT_RUNTIME=ecs, which switches on its ineligible-release refusal"
  }

  assert {
    condition = !contains(flatten([
      for c in jsondecode(aws_ecs_task_definition.edge.container_definitions) : [for e in try(c.environment, []) : e.name]
    ]), "SHEEPIT_MAINTENANCE_ACK")
    error_message = "no maintenance ack unless one is given"
  }

  assert {
    condition     = aws_lb_target_group.dashboard.health_check[0].path == "/api/health/serving" && aws_lb_target_group.dashboard.health_check[0].port == "8080" && aws_lb_target_group.dashboard.port == 8080
    error_message = "dashboard target group: proxy 8080, health /api/health/serving"
  }

  assert {
    condition     = aws_lb_target_group.sdk[0].health_check[0].path == "/_sheepit/proxy-health" && aws_lb_target_group.sdk[0].health_check[0].port == "8081" && aws_lb_target_group.sdk[0].port == 8081
    error_message = "SDK target group: proxy 8081, health /_sheepit/proxy-health on 8081 itself (a public SDK load balancer must never need 8080)"
  }

  assert {
    condition     = aws_lb_target_group.dashboard.deregistration_delay >= 11
    error_message = "deregistration must outlast the 6 s drain delay plus margin"
  }

  assert {
    condition     = length(aws_iam_role.execution) == 1 && length(aws_iam_role.task) == 1 && length(aws_iam_role_policy.execution) == 1
    error_message = "roles are created when none are supplied"
  }

  # Substring, not element equality: "secret:*" or "parameter/sheepit/*" must fail too. The
  # one wildcard a non-ECR install may hold is the log-stream suffix of its own log group.
  assert {
    condition = alltrue(flatten([
      for s in jsondecode(aws_iam_role_policy.execution[0].policy).Statement : [
        for r in s.Resource : !strcontains(r, "*") && !strcontains(r, "?") || (s.Sid == "WriteContainerLogs" && endswith(r, ":log-stream:*") && length(regexall("[*?]", r)) == 1)
      ]
    ]))
    error_message = "a non-ECR registry needs no wildcard grant beyond its own log streams"
  }

  assert {
    condition = jsondecode(aws_iam_role.task[0].assume_role_policy).Statement[0].Condition == {
      ArnLike      = { "aws:SourceArn" = "arn:aws:ecs:us-east-1:111122223333:*" }
      StringEquals = { "aws:SourceAccount" = "111122223333" }
    }
    error_message = "the task role carries the task-role page's SourceArn + SourceAccount conditions"
  }

  assert {
    condition = jsondecode(aws_iam_role.execution[0].assume_role_policy).Statement[0].Condition == {
      StringEquals = { "aws:SourceAccount" = "111122223333" }
    }
    error_message = "the execution role carries SourceAccount only (no documented SourceArn for execution-role assumption)"
  }

  assert {
    condition     = aws_ecs_service.edge.health_check_grace_period_seconds == 1120
    error_message = "the default grace covers migrate (600) + api boot (400) + 120"
  }

  assert {
    condition = {
      for c in jsondecode(aws_ecs_task_definition.edge.container_definitions) : c.name => [try(c.startTimeout, null), try(c.stopTimeout, null)]
      } == {
      "postgres-ca" = [60, null]
      "migrate"     = [600, 120]
      "api"         = [1000, 35]
      "web"         = [1000, null]
      "proxy"       = [null, 30]
    }
    error_message = "startTimeout sits on each waited-for container (migrate 600 for api; api and web 1000 for proxy); proxy stops in 30 s, api in 35"
  }

  assert {
    condition = {
      for c in jsondecode(aws_ecs_task_definition.worker.container_definitions) : c.name => try(c.startTimeout, null)
    } == { "postgres-ca" = 60, "migrate" = 600, "api" = 1000 }
    error_message = "the worker task gets the same start timeouts"
  }

  assert {
    condition = [
      for c in jsondecode(aws_ecs_task_definition.edge.container_definitions) : c.dependsOn if c.name == "proxy"
    ][0] == [{ containerName = "api", condition = "HEALTHY" }, { containerName = "web", condition = "HEALTHY" }]
    error_message = "proxy depends on api and web, so ECS stops proxy first and api last"
  }

  assert {
    condition = [
      for c in jsondecode(aws_ecs_task_definition.edge.container_definitions) : { for e in c.environment : e.name => e.value }["TRUST_PROXY_HOPS"] if c.name == "api"
    ] == ["2"]
    error_message = "an appending ALB gets two hops"
  }

  assert {
    condition = [
      for c in jsondecode(aws_ecs_task_definition.edge.container_definitions) : [
        for k in ["TRUSTED_PROXIES", "SHEEPIT_SDK_FRONT", "SDK_TRUSTED_PROXIES"] : { for e in c.environment : e.name => e.value }[k]
      ] if c.name == "proxy"
    ][0] == ["10.20.30.0/27 10.20.31.0/27", "custom", "10.20.30.0/27 10.20.31.0/27"]
    error_message = "an appending ALB gets trust narrowed to trusted_proxies on both listeners"
  }

  assert {
    condition     = !aws_ecs_service.edge.wait_for_steady_state && !aws_ecs_service.worker.wait_for_steady_state
    error_message = "an ordinary apply does not block on steady state"
  }

  assert {
    condition = sort(flatten([
      for s in jsondecode(aws_iam_role_policy.execution[0].policy).Statement : s.Resource if contains(s.Action, "secretsmanager:GetSecretValue") || contains(s.Action, "ssm:GetParameters")
    ])) == sort(distinct([for k, v in var.secret_arns : v if v != null]))
    error_message = "the execution role reads exactly the listed secrets"
  }
}

run "digests_pin_images" {
  command = apply

  variables {
    image_digests = {
      api     = "sha256:1111111111111111111111111111111111111111111111111111111111111111"
      proxy   = "sha256:2222222222222222222222222222222222222222222222222222222222222222"
      web     = "sha256:3333333333333333333333333333333333333333333333333333333333333333"
      migrate = "sha256:4444444444444444444444444444444444444444444444444444444444444444"
    }
  }

  assert {
    condition = {
      for c in jsondecode(aws_ecs_task_definition.edge.container_definitions) : c.name => c.image
      } == {
      "postgres-ca" = "registry.example.invalid/mirror/sheepit-migrate@sha256:4444444444444444444444444444444444444444444444444444444444444444"
      "migrate"     = "registry.example.invalid/mirror/sheepit-migrate@sha256:4444444444444444444444444444444444444444444444444444444444444444"
      "api"         = "registry.example.invalid/mirror/sheepit-api@sha256:1111111111111111111111111111111111111111111111111111111111111111"
      "web"         = "registry.example.invalid/mirror/sheepit-web-byoc@sha256:3333333333333333333333333333333333333333333333333333333333333333"
      "proxy"       = "registry.example.invalid/mirror/sheepit-proxy@sha256:2222222222222222222222222222222222222222222222222222222222222222"
    }
    error_message = "each digest replaces the tag for its own image"
  }

  assert {
    condition = {
      for k, td in aws_ecs_task_definition.ops : k => { for c in jsondecode(td.container_definitions) : c.name => c.image }
      } == {
      migrate = {
        "postgres-ca" = "registry.example.invalid/mirror/sheepit-migrate@sha256:4444444444444444444444444444444444444444444444444444444444444444"
        "migrate"     = "registry.example.invalid/mirror/sheepit-migrate@sha256:4444444444444444444444444444444444444444444444444444444444444444"
      }
      api = {
        "postgres-ca" = "registry.example.invalid/mirror/sheepit-migrate@sha256:4444444444444444444444444444444444444444444444444444444444444444"
        "script"      = "registry.example.invalid/mirror/sheepit-api@sha256:1111111111111111111111111111111111111111111111111111111111111111"
      }
    }
    error_message = "the one-off task definitions pin their images by digest too"
  }
}

# Security review S-1: a partial map would run the missing images by a movable tag.
run "partial_digests_are_refused" {
  command = plan

  variables {
    image_digests = {
      api   = "sha256:1111111111111111111111111111111111111111111111111111111111111111"
      proxy = "sha256:2222222222222222222222222222222222222222222222222222222222222222"
    }
  }

  expect_failures = [var.image_digests]
}

# ── Crash symbol storage ──────────────────────────────────────────────────────────────────────

run "no_symbol_bucket_means_no_storage_and_no_task_policy" {
  command = apply

  assert {
    condition     = length(aws_iam_role_policy.task_symbol_storage) == 0 && output.task_role_policy_json == null
    error_message = "without a symbol bucket the task role gets no policy"
  }

  assert {
    condition = alltrue([
      for c in jsondecode(aws_ecs_task_definition.worker.container_definitions) :
      length([for e in try(c.environment, []) : e if startswith(e.name, "SHEEPIT_S3_") || e.name == "SHEEPIT_STORAGE_BACKEND"]) == 0
    ])
    error_message = "without a symbol bucket no storage variable reaches a container"
  }
}

run "symbol_bucket_wires_env_and_a_prefix_scoped_policy" {
  command = apply

  variables {
    symbol_storage_bucket_arn  = "arn:aws:s3:::example-sheepit-symbols"
    symbol_storage_key_prefix  = "crash/symbols/"
    symbol_storage_kms_key_arn = "arn:aws:kms:us-east-1:111122223333:key/00000000-0000-0000-0000-000000000000"
    api_environment            = { SHEEPIT_STORAGE_PRESIGN = "off", SHEEPIT_CRASH_REGROUP_ENABLED = "1" }
  }

  assert {
    condition = alltrue([
      for td in [aws_ecs_task_definition.edge, aws_ecs_task_definition.worker] : {
        for e in one([for c in jsondecode(td.container_definitions) : c.environment if c.name == "api"]) : e.name => e.value
        if startswith(e.name, "SHEEPIT_S3_") || startswith(e.name, "SHEEPIT_STORAGE_") || e.name == "SHEEPIT_CRASH_REGROUP_ENABLED"
        } == {
        SHEEPIT_STORAGE_BACKEND       = "s3"
        SHEEPIT_STORAGE_PRESIGN       = "off"
        SHEEPIT_S3_BUCKET             = "example-sheepit-symbols"
        SHEEPIT_S3_KEY_PREFIX         = "crash/symbols/"
        SHEEPIT_S3_REGION             = "us-east-1"
        SHEEPIT_S3_SSE                = "aws:kms"
        SHEEPIT_S3_SSE_KMS_KEY_ID     = "arn:aws:kms:us-east-1:111122223333:key/00000000-0000-0000-0000-000000000000"
        SHEEPIT_CRASH_REGROUP_ENABLED = "1"
      }
    ])
    error_message = "the api container on both services gets the bucket, the prefix, the region and the KMS key, and no credential"
  }

  assert {
    condition = jsondecode(aws_iam_role_policy.task_symbol_storage[0].policy).Statement == [
      {
        Sid      = "SymbolObjects"
        Effect   = "Allow"
        Action   = ["s3:PutObject", "s3:GetObject", "s3:DeleteObject", "s3:AbortMultipartUpload"]
        Resource = ["arn:aws:s3:::example-sheepit-symbols/crash/symbols/*"]
      },
      {
        Sid      = "SymbolBucketList"
        Effect   = "Allow"
        Action   = ["s3:ListBucket"]
        Resource = ["arn:aws:s3:::example-sheepit-symbols"]
      },
      {
        Sid       = "SymbolKmsViaS3"
        Effect    = "Allow"
        Action    = ["kms:GenerateDataKey", "kms:Decrypt"]
        Resource  = ["arn:aws:kms:us-east-1:111122223333:key/00000000-0000-0000-0000-000000000000"]
        Condition = { StringEquals = { "kms:ViaService" = "s3.us-east-1.amazonaws.com" } }
      },
    ]
    error_message = "the task policy grants objects under the prefix only, lists the bucket, and uses the key only through S3"
  }

  assert {
    condition     = output.task_role_policy_json == aws_iam_role_policy.task_symbol_storage[0].policy
    error_message = "the output a supplied role copies is the policy a created role gets"
  }
}

run "symbol_bucket_in_another_region" {
  command = apply

  variables {
    symbol_storage_bucket_arn  = "arn:aws:s3:::example-sheepit-symbols"
    symbol_storage_kms_key_arn = "arn:aws:kms:eu-west-1:111122223333:key/00000000-0000-0000-0000-000000000000"
    symbol_storage_region      = "eu-west-1"
  }

  assert {
    condition = [
      for s in jsondecode(aws_iam_role_policy.task_symbol_storage[0].policy).Statement : s.Condition if s.Sid == "SymbolKmsViaS3"
    ] == [{ StringEquals = { "kms:ViaService" = "s3.eu-west-1.amazonaws.com" } }]
    error_message = "the KMS condition names the bucket's region, not the install's"
  }

  assert {
    condition     = one([for e in one([for c in jsondecode(aws_ecs_task_definition.worker.container_definitions) : c.environment if c.name == "api"]) : e.value if e.name == "SHEEPIT_S3_REGION"]) == "eu-west-1"
    error_message = "symbol_storage_region is the region the api uses"
  }
}

run "supplied_task_role_gets_no_policy_but_the_output" {
  command = apply

  variables {
    task_role_arn             = "arn:aws:iam::111122223333:role/platform-sheepit-task"
    symbol_storage_bucket_arn = "arn:aws:s3:::example-sheepit-symbols"
  }

  assert {
    condition     = length(aws_iam_role_policy.task_symbol_storage) == 0 && length(jsondecode(output.task_role_policy_json).Statement) == 2
    error_message = "a supplied role is never modified; the output carries what it must grant (no KMS statement without a key)"
  }
}

run "symbol_region_typo_is_refused" {
  command = plan

  variables {
    symbol_storage_bucket_arn = "arn:aws:s3:::example-sheepit-symbols"
    symbol_storage_region     = "us-east"
  }

  expect_failures = [var.symbol_storage_region]
}

run "symbol_region_override_is_not_an_api_environment_key" {
  command = plan

  variables {
    api_environment = { SHEEPIT_S3_REGION = "eu-west-1" }
  }

  expect_failures = [var.api_environment]
}

run "symbol_kms_key_in_another_region_is_refused" {
  command = plan

  variables {
    symbol_storage_bucket_arn  = "arn:aws:s3:::example-sheepit-symbols"
    symbol_storage_kms_key_arn = "arn:aws:kms:eu-west-1:111122223333:key/00000000-0000-0000-0000-000000000000"
  }

  expect_failures = [aws_ecs_service.edge]
}

run "static_s3_keys_are_refused" {
  command = plan

  variables {
    api_environment = { SHEEPIT_S3_ACCESS_KEY_ID = "placeholder" }
  }

  expect_failures = [var.api_environment]
}

run "backend_selector_is_refused" {
  command = plan

  variables {
    api_environment = { SHEEPIT_STORAGE_BACKEND = "filesystem" }
  }

  expect_failures = [var.api_environment]
}

run "regroup_false_is_refused" {
  command = plan

  variables {
    api_environment = { SHEEPIT_CRASH_REGROUP_ENABLED = "false" }
  }

  expect_failures = [var.api_environment]
}

run "presign_typo_is_refused" {
  command = plan

  variables {
    api_environment = { SHEEPIT_STORAGE_PRESIGN = "PUT" }
  }

  expect_failures = [var.api_environment]
}

run "symbol_prefix_must_end_in_a_slash" {
  command = plan

  variables {
    symbol_storage_bucket_arn = "arn:aws:s3:::example-sheepit-symbols"
    symbol_storage_key_prefix = "sheepit"
  }

  expect_failures = [var.symbol_storage_key_prefix]
}

run "symbol_bucket_must_be_a_bucket_arn" {
  command = plan

  variables {
    symbol_storage_bucket_arn = "arn:aws:s3:::example-sheepit-symbols/*"
  }

  expect_failures = [var.symbol_storage_bucket_arn]
}

run "symbol_kms_needs_the_bucket" {
  command = plan

  variables {
    symbol_storage_kms_key_arn = "arn:aws:kms:us-east-1:111122223333:key/00000000-0000-0000-0000-000000000000"
  }

  expect_failures = [aws_ecs_service.edge]
}

run "ecr_mirror_scopes_pull" {
  command = apply

  variables {
    image_registry = "111122223333.dkr.ecr.us-east-1.amazonaws.com/mirror"
  }

  assert {
    condition = sort(one([
      for s in jsondecode(aws_iam_role_policy.execution[0].policy).Statement : s.Resource if s.Sid == "EcrPullSheepitImages"
      ])) == sort([
      for r in ["sheepit-api", "sheepit-migrate", "sheepit-proxy", "sheepit-web-byoc"] :
      "arn:aws:ecr:us-east-1:111122223333:repository/mirror/${r}"
    ])
    error_message = "an ECR mirror is pulled from exactly the four Sheepit repositories"
  }

  # trivy cannot evaluate this policy (it holds values known only after apply), so the
  # no-wildcard rule is asserted here: the one "*" is GetAuthorizationToken, which IAM
  # accepts with no narrower resource.
  assert {
    condition = sort(flatten([
      for s in jsondecode(aws_iam_role_policy.execution[0].policy).Statement : [for r in s.Resource : "${s.Sid}=${r}" if strcontains(r, "*") || strcontains(r, "?")]
      ])) == sort([
      "EcrAuthorizationToken=*",
      "WriteContainerLogs=arn:aws:logs:us-east-1:111122223333:log-group:/sheepit/sheepit:log-stream:*",
    ])
    error_message = "the only wildcards are ecr:GetAuthorizationToken (which accepts nothing narrower) and the module's own log streams"
  }
}

run "maintenance_release_step_one" {
  command = apply

  variables {
    maintenance_stop = true
  }

  assert {
    condition     = aws_ecs_service.edge.desired_count == 0 && aws_ecs_service.worker.desired_count == 0
    error_message = "maintenance_stop scales both services to zero"
  }

  assert {
    condition     = aws_ecs_service.edge.wait_for_steady_state && aws_ecs_service.worker.wait_for_steady_state
    error_message = "the stop apply waits until no task is running"
  }
}

run "maintenance_release_step_two" {
  command = apply

  variables {
    image_version           = "0.7.0"
    maintenance_ack_version = "0.7.0"
    optional_secret_arns = {
      SHEEPIT_ASSIGNMENT_TOKEN_KEYRING = "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/assignment-keys"
    }
  }

  assert {
    condition = alltrue([
      for td in [aws_ecs_task_definition.edge, aws_ecs_task_definition.worker] :
      [for c in jsondecode(td.container_definitions) : { for e in try(c.environment, []) : e.name => e.value } if c.name == "migrate"][0]["SHEEPIT_MAINTENANCE_ACK"] == "0.7.0"
    ])
    error_message = "the migrate container carries the acknowledgement"
  }

  assert {
    condition     = aws_ecs_service.edge.desired_count == 2 && aws_ecs_service.worker.desired_count == 1
    error_message = "step two restores the services"
  }
}

# The keyring precondition compares parsed numbers, never strings: 0.10 sorts after 0.7.
run "keyring_not_required_before_0_7" {
  command = plan

  variables {
    image_version = "0.6.0"
  }
}

run "keyring_required_at_0_7" {
  command = plan

  variables {
    image_version = "0.7.0"
  }

  expect_failures = [aws_ecs_service.edge]
}

run "keyring_required_at_0_10" {
  command = plan

  variables {
    image_version = "0.10.0"
  }

  expect_failures = [aws_ecs_service.edge]
}

run "keyring_required_for_0_7_prerelease" {
  command = plan

  variables {
    image_version = "0.7.0-rc.1"
  }

  expect_failures = [aws_ecs_service.edge]
}

run "keyring_accepted_at_0_7" {
  command = plan

  variables {
    image_version = "0.7.0"
    optional_secret_arns = {
      SHEEPIT_ASSIGNMENT_TOKEN_KEYRING = "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/assignment-keys"
    }
  }
}

# The keyring may sit in secret_arns (recommended) or optional_secret_arns (still accepted, no
# sunset). Either place produces the same container secret on api and worker; both is ambiguous.
run "keyring_in_secret_arns_only" {
  command = plan

  variables {
    image_version = "0.7.0"
    secret_arns = {
      database_url             = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/database-url-AbCdEf"
      database_url_bypass_rls  = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/database-url-owner-AbCdEf"
      postgres_app_password    = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/app-password-AbCdEf"
      redis_url                = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/redis-url-AbCdEf"
      jwt_access_secret        = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/jwt-AbCdEf"
      sdk_directory_hmac_key   = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/sdk-hmac-AbCdEf"
      api_key_encryption_key   = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/api-key-enc-AbCdEf"
      internal_service_token   = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/internal-AbCdEf"
      monitoring_scrape_token  = "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/monitoring-scrape-token"
      assignment_token_keyring = "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/assignment-keys"
    }
  }

  assert {
    condition = alltrue([
      for td in [aws_ecs_task_definition.edge, aws_ecs_task_definition.worker] : length([for c in jsondecode(td.container_definitions) : c if c.name == "api"]) == 1
    ])
    error_message = "each task definition has exactly one api container, so the assertion below is not vacuous"
  }

  assert {
    condition = alltrue([
      for td in [aws_ecs_task_definition.edge, aws_ecs_task_definition.worker] : alltrue([
        for c in jsondecode(td.container_definitions) : contains([for s in c.secrets : "${s.name}=${s.valueFrom}"], "SHEEPIT_ASSIGNMENT_TOKEN_KEYRING=arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/assignment-keys")
        if c.name == "api"
      ])
    ])
    error_message = "the keyring from secret_arns reaches the api container on the edge and the worker"
  }
}

run "keyring_in_optional_secret_arns_only_is_unchanged" {
  command = plan

  variables {
    image_version = "0.7.0"
    optional_secret_arns = {
      SHEEPIT_ASSIGNMENT_TOKEN_KEYRING = "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/assignment-keys"
    }
  }

  assert {
    condition = alltrue([
      for td in [aws_ecs_task_definition.edge, aws_ecs_task_definition.worker] : length([for c in jsondecode(td.container_definitions) : c if c.name == "api"]) == 1
    ])
    error_message = "each task definition has exactly one api container, so the assertion below is not vacuous"
  }

  assert {
    condition = alltrue([
      for td in [aws_ecs_task_definition.edge, aws_ecs_task_definition.worker] : alltrue([
        for c in jsondecode(td.container_definitions) : contains([for s in c.secrets : "${s.name}=${s.valueFrom}"], "SHEEPIT_ASSIGNMENT_TOKEN_KEYRING=arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/assignment-keys")
        if c.name == "api"
      ])
    ])
    error_message = "the keyring from optional_secret_arns still reaches the api container on the edge and the worker"
  }
}

run "keyring_in_both_places_is_refused" {
  command = plan

  variables {
    image_version = "0.7.0"
    secret_arns = {
      database_url             = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/database-url-AbCdEf"
      database_url_bypass_rls  = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/database-url-owner-AbCdEf"
      postgres_app_password    = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/app-password-AbCdEf"
      redis_url                = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/redis-url-AbCdEf"
      jwt_access_secret        = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/jwt-AbCdEf"
      sdk_directory_hmac_key   = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/sdk-hmac-AbCdEf"
      api_key_encryption_key   = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/api-key-enc-AbCdEf"
      internal_service_token   = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/internal-AbCdEf"
      monitoring_scrape_token  = "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/monitoring-scrape-token"
      assignment_token_keyring = "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/assignment-keys"
    }
    optional_secret_arns = {
      SHEEPIT_ASSIGNMENT_TOKEN_KEYRING = "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/assignment-keys"
    }
  }

  expect_failures = [aws_ecs_service.edge]
}

# Same inputs as the refusal below with the optional entry removed: this one plans, so only the
# both-set precondition can explain the refusal.
run "keyring_in_secret_arns_with_optional_entry_removed_plans" {
  command = plan

  variables {
    image_version = "0.7.0"
    secret_arns = {
      database_url             = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/database-url-AbCdEf"
      database_url_bypass_rls  = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/database-url-owner-AbCdEf"
      postgres_app_password    = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/app-password-AbCdEf"
      redis_url                = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/redis-url-AbCdEf"
      jwt_access_secret        = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/jwt-AbCdEf"
      sdk_directory_hmac_key   = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/sdk-hmac-AbCdEf"
      api_key_encryption_key   = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/api-key-enc-AbCdEf"
      internal_service_token   = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/internal-AbCdEf"
      monitoring_scrape_token  = "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/monitoring-scrape-token"
      assignment_token_keyring = "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/assignment-keys"
    }
  }

  assert {
    condition = length([
      for c in jsondecode(aws_ecs_task_definition.edge.container_definitions) : c
      if c.name == "api" && length([for s in try(c.secrets, []) : s if s.name == "SHEEPIT_ASSIGNMENT_TOKEN_KEYRING"]) == 1
    ]) == 1
    error_message = "one keyring source plans cleanly: the keyring secret is on the api container exactly once"
  }
}

# Different ARNs in the two places are just as ambiguous as the same ARN.
run "keyring_in_both_places_with_different_arns_is_refused" {
  command = plan

  variables {
    image_version = "0.7.0"
    secret_arns = {
      database_url             = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/database-url-AbCdEf"
      database_url_bypass_rls  = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/database-url-owner-AbCdEf"
      postgres_app_password    = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/app-password-AbCdEf"
      redis_url                = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/redis-url-AbCdEf"
      jwt_access_secret        = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/jwt-AbCdEf"
      sdk_directory_hmac_key   = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/sdk-hmac-AbCdEf"
      api_key_encryption_key   = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/api-key-enc-AbCdEf"
      internal_service_token   = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/internal-AbCdEf"
      monitoring_scrape_token  = "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/monitoring-scrape-token"
      assignment_token_keyring = "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/assignment-keys"
    }
    optional_secret_arns = {
      SHEEPIT_ASSIGNMENT_TOKEN_KEYRING = "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/other-keys"
    }
  }

  expect_failures = [aws_ecs_service.edge]
}

run "keyring_malformed_arn_is_refused" {
  command = plan

  variables {
    image_version = "0.7.0"
    secret_arns = {
      database_url             = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/database-url-AbCdEf"
      database_url_bypass_rls  = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/database-url-owner-AbCdEf"
      postgres_app_password    = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/app-password-AbCdEf"
      redis_url                = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/redis-url-AbCdEf"
      jwt_access_secret        = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/jwt-AbCdEf"
      sdk_directory_hmac_key   = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/sdk-hmac-AbCdEf"
      api_key_encryption_key   = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/api-key-enc-AbCdEf"
      internal_service_token   = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/internal-AbCdEf"
      monitoring_scrape_token  = "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/monitoring-scrape-token"
      assignment_token_keyring = "not-an-arn"
    }
  }

  expect_failures = [var.secret_arns]
}

# Optional SCIM tokens: accepted, api container only, absent by default (SCIM off).
run "scim_tokens_reach_api_not_worker" {
  command = plan

  variables {
    optional_secret_arns = {
      SHEEPIT_SSO_SCIM_TOKEN      = "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/scim-token"
      SHEEPIT_SSO_SCIM_TOKEN_NEXT = "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/scim-token-next"
    }
  }

  assert {
    condition = alltrue([
      for td in [aws_ecs_task_definition.edge, aws_ecs_task_definition.worker] : length([for c in jsondecode(td.container_definitions) : c if c.name == "api"]) == 1
    ])
    error_message = "each task definition has exactly one api container, so the SCIM assertions are not vacuous"
  }

  assert {
    condition = alltrue([
      for c in jsondecode(aws_ecs_task_definition.edge.container_definitions) :
      contains([for s in c.secrets : s.name], "SHEEPIT_SSO_SCIM_TOKEN") && contains([for s in c.secrets : s.name], "SHEEPIT_SSO_SCIM_TOKEN_NEXT")
      if c.name == "api"
    ])
    error_message = "both SCIM tokens reach the edge api container"
  }

  assert {
    condition = alltrue([
      for c in jsondecode(aws_ecs_task_definition.worker.container_definitions) :
      !contains([for s in c.secrets : s.name], "SHEEPIT_SSO_SCIM_TOKEN") && !contains([for s in c.secrets : s.name], "SHEEPIT_SSO_SCIM_TOKEN_NEXT")
      if c.name == "api"
    ])
    error_message = "the worker never reads the SCIM tokens, so it does not receive them"
  }

  assert {
    condition = alltrue([
      for k in ["arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/scim-token", "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/scim-token-next"] :
      contains(flatten([for st in jsondecode(aws_iam_role_policy.execution[0].policy).Statement : st.Resource]), k)
    ])
    error_message = "the execution role can read both SCIM parameters"
  }
}

run "stale_ack_is_refused" {
  command = plan

  variables {
    image_version           = "0.8.0"
    maintenance_ack_version = "0.7.0"
    optional_secret_arns = {
      SHEEPIT_ASSIGNMENT_TOKEN_KEYRING = "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/assignment-keys"
    }
  }

  expect_failures = [aws_ecs_service.edge]
}

run "supplied_roles_are_not_created" {
  command = apply

  variables {
    execution_role_arn = "arn:aws:iam::111122223333:role/platform-ecs-execution"
    task_role_arn      = "arn:aws:iam::111122223333:role/platform-sheepit-task"
  }

  assert {
    condition     = length(aws_iam_role.execution) == 0 && length(aws_iam_role.task) == 0 && aws_ecs_task_definition.edge.execution_role_arn == var.execution_role_arn
    error_message = "a supplied role is used, never created"
  }
}

run "no_sdk_listener" {
  command = apply

  variables {
    sdk_listener_arn  = null
    sdk_listener_rule = null
  }

  assert {
    condition     = length(aws_lb_target_group.sdk) == 0 && length(aws_ecs_service.edge.load_balancer) == 1
    error_message = "without an SDK listener there is no SDK target group"
  }
}

run "edge_count_cannot_be_zero" {
  command = plan

  variables {
    edge_desired_count = 0
  }

  expect_failures = [var.edge_desired_count]
}

run "world_is_not_a_trusted_proxy" {
  command = plan

  variables {
    trusted_proxies = ["0.0.0.0/0"]
  }

  expect_failures = [var.trusted_proxies]
}

run "secret_must_be_an_arn" {
  command = plan

  variables {
    secret_arns = {
      database_url            = "sheepit/database-url"
      database_url_bypass_rls = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/database-url-owner-AbCdEf"
      postgres_app_password   = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/app-password-AbCdEf"
      redis_url               = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/redis-url-AbCdEf"
      jwt_access_secret       = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/jwt-AbCdEf"
      sdk_directory_hmac_key  = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/sdk-hmac-AbCdEf"
      api_key_encryption_key  = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/api-key-enc-AbCdEf"
      internal_service_token  = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/internal-AbCdEf"
      monitoring_scrape_token = "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/monitoring-scrape-token"
    }
  }

  expect_failures = [var.secret_arns]
}

run "short_deregistration_is_refused" {
  command = plan

  variables {
    shutdown_drain_delay_ms      = 10000
    deregistration_delay_seconds = 10
  }

  expect_failures = [aws_lb_target_group.dashboard]
}

# ── X-Forwarded-For handling follows the load balancer's mode (the release bundle's README.md §3) ─

run "xff_preserve_trusts_nothing" {
  command = apply

  override_data {
    target = data.aws_lb.dashboard
    values = { load_balancer_type = "application", xff_header_processing_mode = "preserve" }
  }

  assert {
    condition = [
      for c in jsondecode(aws_ecs_task_definition.edge.container_definitions) : { for e in c.environment : e.name => e.value }["TRUST_PROXY_HOPS"] if c.name == "api"
    ] == ["1"]
    error_message = "preserve: one hop"
  }

  assert {
    condition = [
      for c in jsondecode(aws_ecs_task_definition.edge.container_definitions) : { for e in c.environment : e.name => e.value }["TRUSTED_PROXIES"] if c.name == "proxy"
    ] == [""]
    error_message = "preserve: the proxy trusts no X-Forwarded-For on the dashboard listener"
  }

  assert {
    condition = [
      for c in jsondecode(aws_ecs_task_definition.edge.container_definitions) : { for e in c.environment : e.name => e.value }["SHEEPIT_SDK_FRONT"] if c.name == "proxy"
    ] == ["custom"]
    error_message = "the SDK listener follows its own (appending) load balancer"
  }
}

run "xff_remove_on_both_trusts_nothing" {
  command = apply

  override_data {
    target = data.aws_lb.dashboard
    values = { load_balancer_type = "application", xff_header_processing_mode = "remove" }
  }

  override_data {
    target = data.aws_lb.sdk
    values = { load_balancer_type = "application", xff_header_processing_mode = "remove" }
  }

  assert {
    condition = [
      for c in jsondecode(aws_ecs_task_definition.edge.container_definitions) : [
        for k in ["TRUSTED_PROXIES", "SHEEPIT_SDK_FRONT", "SDK_TRUSTED_PROXIES"] : { for e in c.environment : e.name => e.value }[k]
      ] if c.name == "proxy"
    ][0] == ["", "none", ""]
    error_message = "remove on both: trust nothing on either listener"
  }

  assert {
    condition = [
      for c in jsondecode(aws_ecs_task_definition.worker.container_definitions) : { for e in c.environment : e.name => e.value }["TRUST_PROXY_HOPS"] if c.name == "api"
    ] == ["1"]
    error_message = "remove: one hop on the worker too"
  }
}

run "network_load_balancer_is_refused" {
  command = plan

  override_data {
    target = data.aws_lb.dashboard
    values = { load_balancer_type = "network", xff_header_processing_mode = null }
  }

  expect_failures = [aws_lb_listener_rule.dashboard]
}

# ── Platform preconditions the module cannot apply itself ────────────────────────────────────

run "imds_must_be_blocked" {
  command = plan

  variables {
    cluster_blocks_task_imds = false
  }

  expect_failures = [var.cluster_blocks_task_imds]
}

run "too_few_instances_for_a_rolling_upgrade" {
  command = plan

  variables {
    cluster_instance_count = 3
  }

  expect_failures = [aws_ecs_service.edge]
}

run "one_at_a_time_rollout_fits_three_instances" {
  command = plan

  variables {
    edge_deployment_maximum_percent = 150
    cluster_instance_count          = 3
  }

  assert {
    condition     = aws_ecs_service.edge.deployment_minimum_healthy_percent == 100 && aws_ecs_service.edge.deployment_maximum_percent == 150
    error_message = "edge rolls at 100/150 when asked"
  }
}

run "one_at_a_time_rollout_needs_three_instances" {
  command = plan

  variables {
    edge_deployment_maximum_percent = 150
    cluster_instance_count          = 2
  }

  expect_failures = [aws_ecs_service.edge]
}

run "maximum_that_rounds_to_desired_is_refused" {
  command = plan

  variables {
    edge_desired_count              = 1
    edge_deployment_maximum_percent = 150 # floor(1 x 1.5) = 1: no room to start a new task
  }

  expect_failures = [aws_ecs_service.edge]
}

# Positive control for the run above: the same single task passes with a maximum that leaves room
# (and one spare instance), so the refusal above comes from the rounding precondition alone, not
# from the placement one (expect_failures names only the resource).
run "single_edge_task_with_room_is_accepted" {
  command = plan

  variables {
    edge_desired_count              = 1
    edge_deployment_maximum_percent = 200
    cluster_instance_count          = 2
  }

  assert {
    condition     = aws_ecs_service.edge.deployment_maximum_percent == 200
    error_message = "a single edge task rolls at 100/200"
  }
}

run "update_check_value_other_than_off_is_refused" {
  command = plan

  variables {
    api_environment = { SHEEPIT_UPDATE_CHECK = "false" }
  }

  expect_failures = [var.api_environment]
}

run "update_check_off_with_case_and_spaces_is_accepted" {
  command = plan

  variables {
    api_environment = { SHEEPIT_UPDATE_CHECK = " OFF " }
  }
}

run "http_update_manifest_url_is_refused" {
  command = plan

  variables {
    api_environment = { SHEEPIT_UPDATE_MANIFEST_URL = "http://updates.example.invalid/manifest.json" }
  }

  expect_failures = [var.api_environment]
}

run "blank_update_values_are_accepted" {
  command = plan

  variables {
    api_environment = { SHEEPIT_UPDATE_MANIFEST_URL = "", SHEEPIT_UPDATE_CHECK = "" }
  }
}

run "manifest_url_without_host_or_with_userinfo_is_refused" {
  command = plan

  variables {
    api_environment = { SHEEPIT_UPDATE_MANIFEST_URL = "https://real@evil.example.invalid/m.json" }
  }

  expect_failures = [var.api_environment]
}

run "absent_update_keys_are_accepted" {
  command = plan

  variables {
    api_environment = { LOG_LEVEL = "info" }
  }
}

run "maximum_at_or_below_100_is_refused" {
  command = plan

  variables {
    edge_deployment_maximum_percent = 100
  }

  expect_failures = [var.edge_deployment_maximum_percent]
}

run "update_check_and_licence_are_accepted" {
  command = plan

  variables {
    api_environment = { SHEEPIT_UPDATE_CHECK = "off", SHEEPIT_UPDATE_MANIFEST_URL = "https://updates.example.invalid/manifest.json" }
    optional_secret_arns = {
      SHEEPIT_LICENCE                  = "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/licence"
      SHEEPIT_ASSIGNMENT_TOKEN_KEYRING = "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/assignment-keys"
    }
  }

  assert {
    condition = {
      for c in jsondecode(aws_ecs_task_definition.edge.container_definitions) : c.name => { for e in c.environment : e.name => e.value } if c.name == "api"
    }["api"]["SHEEPIT_UPDATE_CHECK"] == "off"
    error_message = "SHEEPIT_UPDATE_CHECK reaches the api container"
  }

  assert {
    condition = contains([
      for x in [for c in jsondecode(aws_ecs_task_definition.edge.container_definitions) : c if c.name == "api"][0].secrets : x.name
    ], "SHEEPIT_LICENCE")
    error_message = "SHEEPIT_LICENCE reaches the api container as a secret"
  }

  assert {
    condition = alltrue(flatten([
      for td in [aws_ecs_task_definition.edge, aws_ecs_task_definition.worker] : [
        for c in jsondecode(td.container_definitions) :
        { for x in c.secrets : x.name => x.valueFrom }["SHEEPIT_ASSIGNMENT_TOKEN_KEYRING"] == var.optional_secret_arns.SHEEPIT_ASSIGNMENT_TOKEN_KEYRING
        if c.name == "api"
      ]
    ]))
    error_message = "The same assignment keyring ARN must reach both api and worker as a secret."
  }
}

run "assignment_keyring_is_not_plaintext_environment" {
  command = plan

  variables {
    api_environment = { SHEEPIT_ASSIGNMENT_TOKEN_KEYRING = "must-use-optional-secret-arns" }
  }

  expect_failures = [var.api_environment]
}

run "grace_without_margin_is_refused" {
  command = plan

  variables {
    health_check_grace_period_seconds = 1000 # exactly migrate + api boot: no room for proxy start and ALB checks
  }

  expect_failures = [aws_ecs_service.edge]
}

run "secret_in_another_region_is_refused" {
  command = plan

  variables {
    optional_secret_arns = {
      SMTP_PASS = "arn:aws:secretsmanager:eu-west-1:111122223333:secret:sheepit/smtp-pass-AbCdEf"
    }
  }

  expect_failures = [aws_ecs_service.edge]
}

# ── Input hardening ──────────────────────────────────────────────────────────────────────────

run "wildcard_secret_is_refused" {
  command = plan

  variables {
    optional_secret_arns = {
      SMTP_PASS = "arn:aws:secretsmanager:us-east-1:111122223333:secret:*"
    }
  }

  expect_failures = [var.optional_secret_arns]
}

run "wildcard_parameter_is_refused" {
  command = plan

  variables {
    optional_secret_arns = {
      SMTP_PASS = "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/*"
    }
  }

  expect_failures = [var.optional_secret_arns]
}

run "ca_without_end_marker_is_refused" {
  command = plan

  variables {
    db_ca_bundle_pem = "-----BEGIN CERTIFICATE-----\nUExBQ0VIT0xERVI=\n"
  }

  expect_failures = [var.db_ca_bundle_pem]
}

run "task_role_must_be_a_role_arn" {
  command = plan

  variables {
    task_role_arn = "platform-sheepit-task"
  }

  expect_failures = [var.task_role_arn]
}

run "kms_decrypt_only_via_secret_services" {
  command = apply

  variables {
    kms_key_arn = "arn:aws:kms:us-east-1:111122223333:key/00000000-0000-0000-0000-000000000000"
  }

  assert {
    condition = [
      for s in jsondecode(aws_iam_role_policy.execution[0].policy).Statement : s.Condition if s.Sid == "DecryptListedSecrets"
    ] == [{ StringEquals = { "kms:ViaService" = ["secretsmanager.us-east-1.amazonaws.com", "ssm.us-east-1.amazonaws.com"] } }]
    error_message = "kms:Decrypt is limited to Secrets Manager and Parameter Store"
  }
}

run "private_ca_and_proxy_reach_the_containers" {
  command = apply

  variables {
    extra_ca_bundle_pem = "-----BEGIN CERTIFICATE-----\nTEST\n-----END CERTIFICATE-----"
    api_environment = {
      HTTPS_PROXY = "http://proxy.example.invalid:3128"
      NO_PROXY    = ".corp.example.invalid"
    }
  }

  assert {
    condition = alltrue([
      for t in [aws_ecs_task_definition.edge, aws_ecs_task_definition.worker] : alltrue([
        for c in jsondecode(t.container_definitions) : (
          { for e in c.environment : e.name => e.value }["NODE_EXTRA_CA_CERTS"] == "/etc/sheepit/extra-ca.pem"
          && { for e in c.environment : e.name => e.value }["NODE_USE_ENV_PROXY"] == "1"
          && { for e in c.environment : e.name => e.value }["HTTPS_PROXY"] == "http://proxy.example.invalid:3128"
          && { for e in c.environment : e.name => e.value }["NO_PROXY"] == ".corp.example.invalid,localhost,127.0.0.1,::1,169.254.169.254,169.254.170.2"
        ) if c.name == "api"
      ])
    ])
    error_message = "api on the edge task and the worker gets the CA path, the proxy and the derived NO_PROXY"
  }

  assert {
    condition = alltrue([
      for c in jsondecode(aws_ecs_task_definition.edge.container_definitions) :
      { for e in c.environment : e.name => e.value }["NODE_EXTRA_CA_CERTS"] == "/etc/sheepit/extra-ca.pem" if c.name == "migrate"
    ])
    error_message = "migrate trusts the extra CA too"
  }

  assert {
    condition = alltrue([
      for c in jsondecode(aws_ecs_task_definition.edge.container_definitions) :
      strcontains(c.command[0], "/etc/sheepit/extra-ca.pem") if c.name == "postgres-ca"
    ])
    error_message = "the init container writes the extra CA file"
  }
}

run "no_proxy_or_ca_by_default" {
  command = apply

  assert {
    condition = alltrue([
      for c in jsondecode(aws_ecs_task_definition.edge.container_definitions) :
      length(setintersection(toset([for e in c.environment : e.name]), toset(["NODE_EXTRA_CA_CERTS", "NODE_USE_ENV_PROXY", "NO_PROXY", "HTTPS_PROXY"]))) == 0 if contains(["api", "migrate"], c.name)
    ])
    error_message = "without the inputs nothing is set"
  }
}

run "extra_ca_must_be_pem" {
  command = plan

  variables {
    extra_ca_bundle_pem = "not a certificate"
  }

  expect_failures = [var.extra_ca_bundle_pem]
}

# ── One-off operator tasks (ops.tf) ──────────────────────────────────────────────────────────

run "ops_task_definitions" {
  command = apply

  assert {
    condition = {
      for k, td in aws_ecs_task_definition.ops : k => [for c in jsondecode(td.container_definitions) : c.name]
    } == { migrate = ["postgres-ca", "migrate"], api = ["postgres-ca", "script"] }
    error_message = "ops-migrate runs postgres-ca then migrate; ops-api runs postgres-ca then script: neither has an api, web or proxy container"
  }

  assert {
    condition = [for c in jsondecode(aws_ecs_task_definition.ops["migrate"].container_definitions) : c.image] == [
      "registry.example.invalid/mirror/sheepit-migrate:0.6.0",
      "registry.example.invalid/mirror/sheepit-migrate:0.6.0",
    ]
    error_message = "the migrate one-off task runs the migrate image only"
  }

  assert {
    condition = alltrue(flatten([
      for td in aws_ecs_task_definition.ops : [
        for c in jsondecode(td.container_definitions) :
        length(try(c.portMappings, [])) == 0 && try(c.healthCheck, null) == null
      ]
    ]))
    error_message = "no one-off container publishes a port or has a health check: nothing in them serves"
  }

  assert {
    condition = alltrue([
      for td in aws_ecs_task_definition.ops : (
        td.family != aws_ecs_task_definition.edge.family && td.family != aws_ecs_task_definition.worker.family
        && td.network_mode == "awsvpc" && toset(td.requires_compatibilities) == toset(["EC2"])
        && td.execution_role_arn == aws_ecs_task_definition.edge.execution_role_arn
        && [for p in td.placement_constraints : p.expression] == ["attribute:ecs.cpu-architecture == x86_64"]
      )
    ])
    error_message = "one-off tasks are their own families, awsvpc on EC2, on the services' architecture, with the same execution role"
  }

  assert {
    condition = alltrue([
      for td in aws_ecs_task_definition.ops : try(td.task_role_arn, null) == null || td.task_role_arn == ""
    ])
    error_message = "one-off tasks get no task role: no AWS credentials reach their containers"
  }

  assert {
    condition = alltrue(flatten([
      for td in aws_ecs_task_definition.ops : [
        for c in jsondecode(td.container_definitions) : c.essential == (c.name != "postgres-ca")
      ]
    ]))
    error_message = "the job container is essential (its exit ends the task); postgres-ca runs to completion"
  }

  assert {
    condition = alltrue([
      for k, td in aws_ecs_task_definition.ops : [
        for c in jsondecode(td.container_definitions) : c.dependsOn if c.name != "postgres-ca"
      ][0] == [{ containerName = "postgres-ca", condition = "SUCCESS" }]
    ])
    error_message = "the job waits for the CA bundle to be written"
  }

  # The env and secrets match the migrate container of the service tasks exactly.
  assert {
    condition = [
      for c in jsondecode(aws_ecs_task_definition.ops["migrate"].container_definitions) : [c.environment, c.secrets, c.mountPoints] if c.name == "migrate"
      ] == [
      for c in jsondecode(aws_ecs_task_definition.worker.container_definitions) : [c.environment, c.secrets, c.mountPoints] if c.name == "migrate"
    ]
    error_message = "the one-off migrate container gets exactly the services' migrate environment, secrets and CA mount"
  }

  assert {
    condition = [
      for c in jsondecode(aws_ecs_task_definition.ops["migrate"].container_definitions) : c.command if c.name == "postgres-ca"
      ] == [
      for c in jsondecode(aws_ecs_task_definition.worker.container_definitions) : c.command if c.name == "postgres-ca"
    ]
    error_message = "the one-off tasks write the same CA bundle"
  }

  assert {
    condition = {
      for k, td in aws_ecs_task_definition.ops : k => [
        for c in jsondecode(td.container_definitions) : c.command if c.name != "postgres-ca"
      ][0]
      } == {
      migrate = ["install-admin", "--help"]
      api     = ["node", "apps/api/dist/scripts/crash-regroup.js", "--help"]
    }
    error_message = "run without an override, each one-off task only prints usage: it never migrates and never starts the server"
  }

  assert {
    condition = [
      for c in jsondecode(aws_ecs_task_definition.ops["api"].container_definitions) : {
        env     = { for e in c.environment : e.name => e.value }
        secrets = { for s in c.secrets : s.name => s.valueFrom }
      } if c.name == "script"
      ] == [{
        env = { SHEEPIT_DISTRIBUTION = "byoc", SHEEPIT_ROLE = "api", SHEEPIT_RUNTIME = "ecs" }
        secrets = {
          DATABASE_URL            = var.secret_arns.database_url
          DATABASE_URL_BYPASS_RLS = var.secret_arns.database_url_bypass_rls
        }
    }]
    error_message = "the api one-off task holds the two connection strings and nothing else (no JWT secret, so the server cannot start) and SHEEPIT_ROLE=api, so never a scheduler"
  }

  assert {
    condition = alltrue(flatten([
      for td in aws_ecs_task_definition.ops : [
        for c in jsondecode(td.container_definitions) : [
          c.logConfiguration.options["awslogs-stream-prefix"] == "ops",
          c.logConfiguration.options["awslogs-group"] == "/sheepit/sheepit",
        ]
      ]
    ]))
    error_message = "one-off tasks log to the install's log group under the ops/ stream prefix"
  }

  assert {
    condition = jsondecode(output.ops_run_task.network_configuration) == {
      awsvpcConfiguration = {
        subnets        = ["subnet-0123456789abcdef0", "subnet-0fedcba9876543210"]
        securityGroups = ["sg-0123456789abcdef0"]
      }
    }
    error_message = "the run-task network configuration is the services' subnets and security groups"
  }

  assert {
    condition = (
      output.ops_run_task.cluster == "platform-ec2" && output.ops_run_task.capacity_provider_name == "platform-ec2-x86"
      && output.ops_run_task.migrate.family == "sheepit-ops-migrate" && output.ops_run_task.migrate.container == "migrate"
      && output.ops_run_task.api.family == "sheepit-ops-api" && output.ops_run_task.api.container == "script"
      && output.ops_run_task.log_group_name == "/sheepit/sheepit"
      && output.ops_task_definition_arn == aws_ecs_task_definition.ops["migrate"].arn
      && output.ops_api_task_definition_arn == aws_ecs_task_definition.ops["api"].arn
    )
    error_message = "ops_run_task names the cluster, capacity provider, families, containers and log group"
  }
}

run "ops_tasks_follow_the_ca_and_maintenance_inputs" {
  command = apply

  variables {
    extra_ca_bundle_pem     = "-----BEGIN CERTIFICATE-----\nTEST\n-----END CERTIFICATE-----"
    maintenance_ack_version = "0.6.0"
  }

  assert {
    condition = [
      for c in jsondecode(aws_ecs_task_definition.ops["migrate"].container_definitions) : c.environment if c.name == "migrate"
      ] == [
      for c in jsondecode(aws_ecs_task_definition.edge.container_definitions) : c.environment if c.name == "migrate"
    ]
    error_message = "the one-off migrate environment tracks the services' (extra CA, maintenance ack)"
  }

  assert {
    condition = alltrue([
      for c in jsondecode(aws_ecs_task_definition.ops["api"].container_definitions) :
      { for e in c.environment : e.name => e.value }["NODE_EXTRA_CA_CERTS"] == "/etc/sheepit/extra-ca.pem" if c.name == "script"
    ])
    error_message = "the api one-off task trusts the extra CA"
  }

  assert {
    condition = alltrue([
      for c in jsondecode(aws_ecs_task_definition.ops["api"].container_definitions) :
      strcontains(c.command[0], "/etc/sheepit/extra-ca.pem") if c.name == "postgres-ca"
    ])
    error_message = "the one-off init container writes the extra CA file"
  }
}

# ── init-secrets one-off task: create-only secret generation, its own write-only role ─────────

run "init_secrets_is_off_by_default" {
  command = apply

  assert {
    condition     = length(aws_ecs_task_definition.init_secrets) == 0 && length(aws_iam_role.init_secrets) == 0 && output.ops_run_task.init_secrets == null
    error_message = "without init_secrets_image there is no task definition, no role and a null output"
  }
}

run "init_secrets_without_ssm_targets_is_refused" {
  command = plan

  variables {
    init_secrets_image = "registry.example.invalid/mirror/aws-cli:2"
    secret_arns = {
      database_url            = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/database-url-AbCdEf"
      database_url_bypass_rls = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/database-url-owner-AbCdEf"
      postgres_app_password   = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/app-password-AbCdEf"
      redis_url               = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/redis-url-AbCdEf"
      jwt_access_secret       = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/jwt-AbCdEf"
      sdk_directory_hmac_key  = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/sdk-hmac-AbCdEf"
      api_key_encryption_key  = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/api-key-enc-AbCdEf"
      internal_service_token  = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/internal-AbCdEf"
      monitoring_scrape_token = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/monitoring-AbCdEf"
    }
  }

  expect_failures = [aws_ecs_task_definition.init_secrets]
}

run "init_secrets_task_and_iam_scoping" {
  command = apply

  # Every mocked aws_iam_role shares one ARN, so without a distinct one "its own role" proves nothing.
  override_resource {
    target = aws_iam_role.init_secrets[0]
    values = { arn = "arn:aws:iam::111122223333:role/sheepit-init-secrets-distinct" }
  }

  variables {
    init_secrets_image = "registry.example.invalid/mirror/aws-cli:2"
    kms_key_arn        = "arn:aws:kms:us-east-1:111122223333:key/00000000-0000-0000-0000-000000000000"
    secret_arns = {
      database_url            = "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/prod/database-url"
      database_url_bypass_rls = "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/prod/database-url-owner"
      postgres_app_password   = "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/prod/postgres-app-password"
      redis_url               = "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/prod/redis-url"
      jwt_access_secret       = "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/prod/jwt-access-secret"
      sdk_directory_hmac_key  = "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/prod/sdk-directory-hmac-key"
      api_key_encryption_key  = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/api-key-enc-AbCdEf"
      internal_service_token  = "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/prod/internal-service-token"
      monitoring_scrape_token = "arn:aws:ssm:us-east-1:111122223333:parameter/flat-name"
    }
    optional_secret_arns = {
      MFA_ENCRYPTION_KEY = "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/prod/mfa-encryption-key"
      SMTP_PASS          = "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/prod/smtp-pass"
    }
  }

  assert {
    condition = {
      for l in split("\n", { for e in jsondecode(aws_ecs_task_definition.init_secrets[0].container_definitions)[0].environment : e.name => e.value }["INIT_SECRETS_PARAMETERS"]) :
      split("=", l)[0] => split("=", l)[1]
      } == {
      DATABASE_URL           = "/sheepit/prod/database-url"
      INTERNAL_SERVICE_TOKEN = "/sheepit/prod/internal-service-token"
      JWT_ACCESS_SECRET      = "/sheepit/prod/jwt-access-secret"
      MFA_ENCRYPTION_KEY     = "/sheepit/prod/mfa-encryption-key"
      POSTGRES_APP_PASSWORD  = "/sheepit/prod/postgres-app-password"
      SDK_DIRECTORY_HMAC_KEY = "/sheepit/prod/sdk-directory-hmac-key"
    }
    error_message = "only random secrets held as hierarchical SSM parameters are generated: not Secrets Manager ones, flat names, the owner URL, redis, or SMTP"
  }

  assert {
    condition = jsondecode(aws_iam_role_policy.init_secrets[0].policy).Statement == [
      {
        Sid    = "CreateInstallParameters"
        Effect = "Allow"
        Action = ["ssm:PutParameter"]
        Resource = [
          "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/prod/database-url",
          "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/prod/internal-service-token",
          "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/prod/jwt-access-secret",
          "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/prod/mfa-encryption-key",
          "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/prod/postgres-app-password",
          "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/prod/sdk-directory-hmac-key",
        ]
      },
      {
        Sid      = "CheckParametersExist"
        Effect   = "Allow"
        Action   = ["ssm:DescribeParameters"]
        Resource = "*"
      },
      {
        Sid       = "NoParameterPolicies"
        Effect    = "Deny"
        Action    = "ssm:PutParameter"
        Resource  = "*"
        Condition = { StringEquals = { "ssm:Policies" = ["true"] } }
      },
      {
        Sid      = "NoResourcePoliciesNoDeletes"
        Effect   = "Deny"
        Action   = ["ssm:PutResourcePolicy", "ssm:DeleteParameter", "ssm:DeleteParameters"]
        Resource = "*"
      },
      {
        Sid       = "EncryptViaParameterStore"
        Effect    = "Allow"
        Action    = ["kms:Encrypt"]
        Resource  = ["arn:aws:kms:us-east-1:111122223333:key/00000000-0000-0000-0000-000000000000"]
        Condition = { StringEquals = { "kms:ViaService" = "ssm.us-east-1.amazonaws.com" } }
      },
    ]
    error_message = "the task role holds PutParameter on exactly the generated parameters and kms:Encrypt through Parameter Store, plus the metadata-only DescribeParameters read and the two explicit Denies of secrets-operator-policy.json (no parameter policies, no resource policies, no deletes), nothing else"
  }

  assert {
    condition     = !strcontains(aws_iam_role_policy.execution[0].policy, "PutParameter") && !strcontains(aws_iam_role_policy.execution[0].policy, "DescribeParameters") && !strcontains(aws_iam_role_policy.execution[0].policy, "ssm:Delete")
    error_message = "the execution role never holds an ssm write (or the metadata read the init-secrets role gets)"
  }

  assert {
    condition = alltrue(flatten([
      for c in jsondecode(aws_ecs_task_definition.init_secrets[0].container_definitions) : [
        c.image == "registry.example.invalid/mirror/aws-cli:2",
        !strcontains(join(" ", c.command), "--overwrite"),
        strcontains(join(" ", c.command), "ssm put-parameter"),
        !contains(keys(c), "secrets"),
        { for e in c.environment : e.name => e.value }["INIT_SECRETS_DATABASE_URL_TEMPLATE"] == output.database_url_formats.database_url,
      ]
    ]))
    error_message = "the container runs the create-only script (no --overwrite), injects no secret, and builds DATABASE_URL in the database_url_formats shape"
  }

  assert {
    condition     = aws_ecs_task_definition.init_secrets[0].task_role_arn == "arn:aws:iam::111122223333:role/sheepit-init-secrets-distinct" && aws_ecs_task_definition.init_secrets[0].task_role_arn != aws_iam_role.execution[0].arn && aws_iam_role.init_secrets[0].name == "sheepit-init-secrets" && aws_iam_role_policy.init_secrets[0].role == aws_iam_role.init_secrets[0].id
    error_message = "the task runs as its own role, never the services' task role"
  }

  assert {
    condition     = output.ops_run_task.init_secrets.family == "sheepit-init-secrets" && output.ops_run_task.init_secrets.container == "init-secrets" && output.ops_run_task.init_secrets.log_stream_prefix == "init-secrets/init-secrets/"
    error_message = "ops_run_task names the init-secrets family, container and its own log prefix"
  }

  assert {
    condition     = !startswith(aws_ecs_task_definition.init_secrets[0].family, "sheepit-ops-") && !startswith(output.ops_run_task.init_secrets.log_stream_prefix, "ops/")
    error_message = "the init-secrets family and log prefix stay outside the <prefix>-ops-* and ops/ patterns an ops operator is granted: RunTask there would run arbitrary shell as the write-capable role"
  }

  assert {
    condition     = jsondecode(aws_ecs_task_definition.init_secrets[0].container_definitions)[0].logConfiguration.options["awslogs-stream-prefix"] == "init-secrets"
    error_message = "the container logs under its own stream prefix"
  }

  assert {
    condition     = join(" ", output.ops_run_task.init_secrets.not_generated) == "API_KEY_ENCRYPTION_KEY MONITORING_SCRAPE_TOKEN" && { for e in jsondecode(aws_ecs_task_definition.init_secrets[0].container_definitions)[0].environment : e.name => e.value }["INIT_SECRETS_NOT_GENERATED"] == "API_KEY_ENCRYPTION_KEY MONITORING_SCRAPE_TOKEN"
    error_message = "secrets the module points a service at but cannot generate (Secrets Manager or flat SSM ARNs) are named, not silently dropped, in the output and the task environment"
  }
}

run "init_secrets_image_in_private_ecr_joins_the_pull_grant" {
  command = apply

  variables {
    image_registry     = "111122223333.dkr.ecr.us-east-1.amazonaws.com/sheepit"
    init_secrets_image = "111122223333.dkr.ecr.us-east-1.amazonaws.com/tools/aws-cli:2"
    secret_arns = {
      database_url            = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/database-url-AbCdEf"
      database_url_bypass_rls = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/database-url-owner-AbCdEf"
      postgres_app_password   = "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/prod/postgres-app-password"
      redis_url               = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/redis-url-AbCdEf"
      jwt_access_secret       = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/jwt-AbCdEf"
      sdk_directory_hmac_key  = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/sdk-hmac-AbCdEf"
      api_key_encryption_key  = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/api-key-enc-AbCdEf"
      internal_service_token  = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/internal-AbCdEf"
      monitoring_scrape_token = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/monitoring-AbCdEf"
    }
  }

  assert {
    condition     = contains(flatten([for st in jsondecode(aws_iam_role_policy.execution[0].policy).Statement : st.Sid == "EcrPullSheepitImages" ? st.Resource : []]), "arn:aws:ecr:us-east-1:111122223333:repository/tools/aws-cli")
    error_message = "an init-secrets image in the install's private ECR is pullable by the execution role"
  }

  assert {
    condition     = { for e in jsondecode(aws_ecs_task_definition.init_secrets[0].container_definitions)[0].environment : e.name => e.value }["INIT_SECRETS_PARAMETERS"] == "POSTGRES_APP_PASSWORD=/sheepit/prod/postgres-app-password"
    error_message = "without an SSM database_url only the password is generated, never a URL"
  }
}

run "init_secrets_image_in_ecr_with_a_non_ecr_mirror_still_gets_a_pull_grant" {
  command = apply

  variables {
    image_registry     = "registry.example.invalid/mirror"
    init_secrets_image = "111122223333.dkr.ecr.us-east-1.amazonaws.com/tools/aws-cli:2"
    secret_arns = {
      database_url            = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/database-url-AbCdEf"
      database_url_bypass_rls = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/database-url-owner-AbCdEf"
      postgres_app_password   = "arn:aws:ssm:us-east-1:111122223333:parameter/sheepit/prod/postgres-app-password"
      redis_url               = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/redis-url-AbCdEf"
      jwt_access_secret       = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/jwt-AbCdEf"
      sdk_directory_hmac_key  = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/sdk-hmac-AbCdEf"
      api_key_encryption_key  = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/api-key-enc-AbCdEf"
      internal_service_token  = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/internal-AbCdEf"
      monitoring_scrape_token = "arn:aws:secretsmanager:us-east-1:111122223333:secret:sheepit/monitoring-AbCdEf"
    }
  }

  assert {
    condition = [for st in jsondecode(aws_iam_role_policy.execution[0].policy).Statement : st if st.Sid == "EcrPullSheepitImages"][0].Resource == [
      "arn:aws:ecr:us-east-1:111122223333:repository/tools/aws-cli",
    ]
    error_message = "a non-ECR image_registry with an ECR init-secrets image grants the pull of exactly that repository"
  }

  assert {
    condition     = length([for st in jsondecode(aws_iam_role_policy.execution[0].policy).Statement : st if st.Sid == "EcrAuthorizationToken"]) == 1
    error_message = "the registry-wide token statement accompanies the pull grant"
  }
}

# The api health check kills a container ~400 s after it starts (startPeriod 300, the ECS
# maximum, + 10 retries x 10 s); a longer boot budget would wait for a container already dead.
run "api_boot_timeout_above_the_health_check_ceiling_is_refused" {
  command = plan

  variables {
    api_boot_timeout_seconds          = 401
    health_check_grace_period_seconds = 1200
  }

  expect_failures = [var.api_boot_timeout_seconds]
}

run "api_boot_timeout_at_the_health_check_ceiling_is_accepted" {
  command = plan

  variables {
    api_boot_timeout_seconds = 400
  }

  assert {
    condition     = one([for c in jsondecode(aws_ecs_task_definition.edge.container_definitions) : c.startTimeout if c.name == "api"]) == 1000
    error_message = "at the 400 s ceiling the api startTimeout is migrate (600) + boot (400)"
  }
}

run "lock_wait_below_the_floor_is_refused" {
  command = plan

  variables {
    api_environment = { BOOT_SCHEMA_LOCK_WAIT_MS = "0" }
  }

  expect_failures = [var.api_environment]
}

run "lock_wait_above_the_ecs_ceiling_is_refused" {
  command = plan

  variables {
    api_environment = { BOOT_SCHEMA_LOCK_WAIT_MS = "300001" }
  }

  expect_failures = [var.api_environment]
}

run "ip_rate_limit_out_of_range_is_refused" {
  command = plan

  variables {
    api_environment = { SHEEPIT_IP_RATE_LIMIT_ANON_PER_MIN = "0" }
  }

  expect_failures = [var.api_environment]
}

run "new_optional_api_keys_pass_through_to_the_api_container" {
  command = plan

  variables {
    api_environment = {
      SHEEPIT_IP_RATE_LIMIT_ANON_PER_MIN   = "500"
      SHEEPIT_IP_RATE_LIMIT_AUTHED_PER_MIN = "5000"
      INGEST_SERVER_ASSIGNMENT_STAMPING    = "true"
      BOOT_SCHEMA_LOCK_WAIT_MS             = "120000"
    }
  }

  assert {
    condition = {
      for k, v in one([for c in jsondecode(aws_ecs_task_definition.edge.container_definitions) : { for e in c.environment : e.name => e.value } if c.name == "api"]) : k => v
      if contains(["SHEEPIT_IP_RATE_LIMIT_ANON_PER_MIN", "SHEEPIT_IP_RATE_LIMIT_AUTHED_PER_MIN", "INGEST_SERVER_ASSIGNMENT_STAMPING", "BOOT_SCHEMA_LOCK_WAIT_MS"], k)
      } == {
      SHEEPIT_IP_RATE_LIMIT_ANON_PER_MIN   = "500"
      SHEEPIT_IP_RATE_LIMIT_AUTHED_PER_MIN = "5000"
      INGEST_SERVER_ASSIGNMENT_STAMPING    = "true"
      BOOT_SCHEMA_LOCK_WAIT_MS             = "120000"
    }
    error_message = "each new optional api key reaches the api container's environment unchanged"
  }
}
