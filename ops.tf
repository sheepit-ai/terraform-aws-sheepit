# Two one-off operator task definitions. No service runs them: an operator starts one with
# `aws ecs run-task`, it does one job and stops (README "One-off operator tasks").
#
#   <prefix>-ops-migrate  postgres-ca -> migrate      the migrate image: a sheepit-migrate script,
#                                                     install-admin grant / revoke / list first
#   <prefix>-ops-api      postgres-ca -> script       the api image: one of its scripts, such as
#                                                     the crash-regroup dry run, never the server
#
# 🔴 ops-migrate runs ANY sheepit-migrate script, including `deploy`, `bootstrap` and
# `move-to-managed`, and an explicit script skips the entrypoint's maintenance-ack gate (it is the
# operator support path, as `docker compose run migrate <script>` is). Whoever may run it holds
# the database owner's power; the README says so.
#
# Why not run the edge or worker definition with a command override: their essential container
# is the api server, so a one-off run without the override starts a second api or, worse, a
# second scheduler process beside the worker service. Here no container serves anything: no port
# mappings, no load balancer, no health check, and the default command of each is its --help.
#
# Least privilege. Both reuse the execution role (image pull, logs, the secrets below, all of
# which it already reads for the services) and get NO task role, so no AWS credentials reach the
# containers (cluster_blocks_task_imds keeps the instance role out too). The migrate one holds
# exactly the migrate container's secrets and environment; the api one holds only the two
# database connection strings, which is all the api image's scripts read.

locals {
  ops_log = {
    logDriver = "awslogs"
    options = {
      "awslogs-group"         = local.log_group_name
      "awslogs-region"        = local.log_region
      "awslogs-stream-prefix" = "ops"
    }
  }

  # The same init container every service task starts with: write the CA bundle, exit.
  ops_ca_container = merge(local.schema_containers.worker[0], { logConfiguration = local.ops_log })

  ops_containers = {
    migrate = [
      local.ops_ca_container,
      {
        name        = "migrate"
        image       = local.images.migrate
        essential   = true
        cpu         = var.container_sizes.migrate.cpu
        memory      = var.container_sizes.migrate.memory
        environment = local.to_env.migrate
        secrets     = local.migrate_secrets
        mountPoints = local.ca_mount_ro
        dependsOn   = [{ containerName = "postgres-ca", condition = "SUCCESS" }]
        # The image's entrypoint (sheepit-migrate) hands these arguments to `pnpm run`.
        command          = ["install-admin", "--help"]
        stopTimeout      = 120
        logConfiguration = local.ops_log
      },
    ]
    api = [
      local.ops_ca_container,
      {
        name             = "script"
        image            = local.images.api
        essential        = true
        cpu              = var.container_sizes.worker.cpu
        memory           = var.container_sizes.worker.memory
        environment      = local.to_env.ops_api
        secrets          = local.ops_api_secrets
        mountPoints      = local.ca_mount_ro
        dependsOn        = [{ containerName = "postgres-ca", condition = "SUCCESS" }]
        command          = ["node", "apps/api/dist/scripts/crash-regroup.js", "--help"]
        logConfiguration = local.ops_log
      },
    ]
  }
}

resource "aws_ecs_task_definition" "ops" {
  for_each = local.ops_containers

  family                   = "${var.name_prefix}-ops-${each.key}"
  network_mode             = "awsvpc"
  requires_compatibilities = ["EC2"]
  execution_role_arn       = local.execution_role_arn
  container_definitions    = jsonencode(each.value)

  volume {
    name = local.ca_volume
  }

  placement_constraints {
    type       = "memberOf"
    expression = "attribute:ecs.cpu-architecture == ${local.instance_os}"
  }

  tags = var.tags
}
