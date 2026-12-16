# The one-off `init-secrets` operator task: creates the purely random install secrets in SSM
# Parameter Store, create-only (README "init-secrets"). Off unless init_secrets_image is set.
#
#   <prefix>-init-secrets   init-secrets.sh   an image with the AWS CLI v2 and a POSIX shell
#
# 🔴 The family is deliberately NOT <prefix>-ops-*: the README documents an operator grant of
# ecs:RunTask on task-definition/<prefix>-ops-*, and `command` is overridable per run, so a family
# inside that wildcard would let every ops operator run arbitrary shell as this write-capable role.
#
# 🔴 No secret value passes through Terraform. The values are generated inside the container
# (init-secrets.sh) and written with `aws ssm put-parameter` without the overwrite flag, so an existing
# parameter is skipped, never replaced. Nothing here is a random_* resource, an output or an
# environment variable carrying a value; the environment holds only parameter NAMES.
#
# Least privilege. The task gets its own role, the only identity in this module that may write
# a parameter. It holds ssm:PutParameter on exactly the parameters the module already names in
# secret_arns / optional_secret_arns (no prefix wildcard, no read, no delete, no tagging) and
# kms:Encrypt on kms_key_arn through Parameter Store only. The services' execution role gets no
# write permission. IAM has no condition key for "create-only", so that property comes from the
# script (it never passes the overwrite flag) and from this role being usable only by whoever may
# ecs:RunTask the task definition and iam:PassRole this role.

locals {
  init_secrets_enabled = var.init_secrets_image != null

  # Secrets the task can generate, mapped to the ARN the module already points the services at.
  # Only a hierarchical SSM parameter ARN qualifies (parameter/<a>/<b>...): the name is the ARN's
  # path, and a flat name (parameter/<a>) has the same ARN as the hierarchical name /<a>, so the
  # task would not know which one ECS resolves. Secrets Manager ARNs are left to their owner.
  init_secret_candidates = merge(
    local.api_secret_arns,
    { POSTGRES_APP_PASSWORD = var.secret_arns.postgres_app_password },
  )
  init_secret_names = [
    "API_KEY_ENCRYPTION_KEY",
    "SDK_DIRECTORY_HMAC_KEY",
    "SHEEPIT_ASSIGNMENT_TOKEN_KEYRING",
    "MFA_ENCRYPTION_KEY",
    "SHEEPIT_SSO_REFRESH_TOKEN_KEY",
    "JWT_ACCESS_SECRET",
    "INTERNAL_SERVICE_TOKEN",
    "MONITORING_SCRAPE_TOKEN",
    "POSTGRES_APP_PASSWORD",
  ]
  init_ssm_parameter_re = "^arn:[^:]+:ssm:[^:]+:[0-9]+:parameter(/[^/]+(?:/[^/]+)+)$"

  init_secret_targets_base = {
    for k in local.init_secret_names :
    k => local.init_secret_candidates[k]
    if can(regex(local.init_ssm_parameter_re, lookup(local.init_secret_candidates, k, "")))
  }

  # The app-role connection string embeds the password, so it is written beside it, and only
  # when both are SSM parameters (the owner connection strings are not random and stay yours).
  init_database_url_target = (
    contains(keys(local.init_secret_targets_base), "POSTGRES_APP_PASSWORD") && can(regex(local.init_ssm_parameter_re, var.secret_arns.database_url))
    ? { DATABASE_URL = var.secret_arns.database_url } : {}
  )
  init_secret_targets = merge(local.init_secret_targets_base, local.init_database_url_target)
  # Names the module points a service at but the task cannot generate (a Secrets Manager or flat
  # SSM ARN, or a database_url whose password is not an SSM parameter). Names only; the script
  # echoes them so the gap is visible in the log.
  init_not_generated = sort([
    for k in concat(local.init_secret_names, ["DATABASE_URL"]) :
    k if !contains(keys(local.init_secret_targets), k) && (k == "DATABASE_URL" || contains(keys(local.init_secret_candidates), k))
  ])
  init_parameter_names = {
    for k, arn in local.init_secret_targets : k => regex(local.init_ssm_parameter_re, arn)[0]
  }

  # One definition of the app-role connection string, shared with output database_url_formats.
  app_database_url_template = "postgresql://goatech_app_login:<POSTGRES_APP_PASSWORD>@${var.db_host}:${var.db_port}/${var.db_name}?sslmode=verify-full&sslrootcert=${local.ca_file}"

  init_secrets_policy_statements = concat(
    [
      {
        Sid      = "CreateInstallParameters"
        Effect   = "Allow"
        Action   = ["ssm:PutParameter"]
        Resource = sort(values(local.init_secret_targets))
      },
      # The script asks whether the password and the connection string exist before it writes either
      # (the pair must exist together or not at all). ssm:DescribeParameters cannot be scoped to a
      # resource ("*" only) and returns parameter metadata, never a value: no GetParameter*, and no
      # kms:Decrypt, is granted.
      {
        Sid      = "CheckParametersExist"
        Effect   = "Allow"
        Action   = ["ssm:DescribeParameters"]
        Resource = "*"
      },
      # Verbatim from examples/secrets-operator-policy.json. The form is the AWS-documented one
      # (StringEquals on ssm:Policies = "true"); do not turn it into a Null condition.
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
    ],
    [for st in [
      {
        Sid      = "EncryptViaParameterStore"
        Effect   = "Allow"
        Action   = ["kms:Encrypt"]
        Resource = [var.kms_key_arn]
        Condition = {
          StringEquals = { "kms:ViaService" = "ssm.${local.region}.${data.aws_partition.current.dns_suffix}" }
        }
      },
    ] : st if var.kms_key_arn != null],
  )

  init_secrets_policy_json = jsonencode({
    Version   = "2012-10-17"
    Statement = local.init_secrets_policy_statements
  })
}

resource "aws_iam_role" "init_secrets" {
  count = local.init_secrets_enabled ? 1 : 0

  name                 = "${var.role_name_prefix}${var.name_prefix}-init-secrets"
  path                 = var.iam_role_path
  permissions_boundary = var.permissions_boundary_arn
  assume_role_policy   = local.task_trust_policy
  tags                 = var.tags
}

resource "aws_iam_role_policy" "init_secrets" {
  count = local.init_secrets_enabled ? 1 : 0

  name   = "sheepit-init-secrets"
  role   = aws_iam_role.init_secrets[0].id
  policy = local.init_secrets_policy_json
}

resource "aws_ecs_task_definition" "init_secrets" {
  count = local.init_secrets_enabled ? 1 : 0

  family                   = "${var.name_prefix}-init-secrets"
  network_mode             = "awsvpc"
  requires_compatibilities = ["EC2"]
  execution_role_arn       = local.execution_role_arn
  task_role_arn            = aws_iam_role.init_secrets[0].arn

  container_definitions = jsonencode([
    {
      name       = "init-secrets"
      image      = var.init_secrets_image
      essential  = true
      cpu        = 128
      memory     = 512
      entryPoint = ["/bin/sh", "-c"]
      command    = [file("${path.module}/init-secrets.sh")]
      environment = [
        { name = "AWS_REGION", value = local.region },
        { name = "AWS_DEFAULT_REGION", value = local.region },
        { name = "INIT_SECRETS_DATABASE_URL_TEMPLATE", value = local.app_database_url_template },
        { name = "INIT_SECRETS_KMS_KEY_ID", value = var.kms_key_arn == null ? "" : var.kms_key_arn },
        { name = "INIT_SECRETS_NOT_GENERATED", value = join(" ", local.init_not_generated) },
        { name = "INIT_SECRETS_PARAMETERS", value = join("\n", [for k in sort(keys(local.init_parameter_names)) : "${k}=${local.init_parameter_names[k]}"]) },
      ]
      # Its own stream prefix (init-secrets/init-secrets/<task>), outside the ops/ prefix a log grant
      # for the ops tasks names.
      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = local.log_group_name
          "awslogs-region"        = local.log_region
          "awslogs-stream-prefix" = "init-secrets"
        }
      }
    },
  ])

  placement_constraints {
    type       = "memberOf"
    expression = "attribute:ecs.cpu-architecture == ${local.instance_os}"
  }

  tags = var.tags

  lifecycle {
    precondition {
      condition     = length(local.init_secret_targets) > 0
      error_message = "init_secrets_image is set, but no secret is a hierarchical SSM parameter ARN (parameter/<path>/<name>), so the task would have nothing to create."
    }
  }
}
