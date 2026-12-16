output "edge_service_name" {
  description = "Name of the edge ECS service (proxy + web + api)."
  value       = aws_ecs_service.edge.name
}

output "worker_service_name" {
  description = "Name of the worker ECS service (schedulers; always one task)."
  value       = aws_ecs_service.worker.name
}

output "edge_task_definition_arn" {
  description = "ARN (family:revision) of the edge task definition this apply registered."
  value       = aws_ecs_task_definition.edge.arn
}

output "worker_task_definition_arn" {
  description = "ARN (family:revision) of the worker task definition this apply registered."
  value       = aws_ecs_task_definition.worker.arn
}

output "dashboard_target_group_arn" {
  description = "Target group behind the dashboard listener rule (proxy port 8080)."
  value       = aws_lb_target_group.dashboard.arn
}

output "sdk_target_group_arn" {
  description = "Target group behind the SDK listener rule (proxy port 8081), or null when sdk_listener_arn is null."
  value       = local.create_sdk ? aws_lb_target_group.sdk[0].arn : null
}

output "log_group_name" {
  description = "CloudWatch log group every container writes to."
  value       = local.log_group_name
}

output "execution_role_arn" {
  description = "Task execution role in use (created or supplied)."
  value       = local.execution_role_arn
}

output "task_role_arn" {
  description = "Task role in use (created or supplied)."
  value       = local.task_role_arn
}

output "execution_role_policy_json" {
  description = "The least-privilege policy the execution role needs. Attach it yourself when you supply execution_role_arn."
  value       = local.execution_policy_json
}

output "task_role_policy_json" {
  description = "The least-privilege policy the task role needs for symbol_storage_bucket_arn, or null without one. Attach it yourself when you supply task_role_arn."
  value       = local.task_policy_json
}

output "database_url_formats" {
  description = "The exact connection-string shape each database secret must hold. Replace <...> with the real value, percent-encoding any character a URL reserves."
  value = {
    database_url            = local.app_database_url_template
    database_url_bypass_rls = "postgresql://<owner user>:<owner password>@${var.db_host}:${var.db_port}/${var.db_name}?sslmode=verify-full&sslrootcert=${local.ca_file}"
  }
}

output "ops_task_definition_arn" {
  description = "Full ARN, revision included, of the one-off migrate-image task definition: install-admin and the other sheepit-migrate scripts. Container name: migrate."
  value       = aws_ecs_task_definition.ops["migrate"].arn
}

output "ops_api_task_definition_arn" {
  description = "Full ARN, revision included, of the one-off api-image task definition: the api image's scripts, such as the crash-regroup dry run. Container name: script."
  value       = aws_ecs_task_definition.ops["api"].arn
}

output "ops_run_task" {
  description = "Everything `aws ecs run-task` needs to start a one-off operator task (README \"One-off operator tasks\")."
  value = {
    cluster                = var.ecs_cluster
    capacity_provider_name = var.capacity_provider_name
    # The value of --network-configuration, as JSON.
    network_configuration = jsonencode({
      awsvpcConfiguration = {
        subnets        = var.subnet_ids
        securityGroups = var.security_group_ids
      }
    })
    log_group_name = local.log_group_name
    migrate = {
      family              = aws_ecs_task_definition.ops["migrate"].family
      task_definition_arn = aws_ecs_task_definition.ops["migrate"].arn
      container           = "migrate"
      log_stream_prefix   = "ops/migrate/"
    }
    api = {
      family              = aws_ecs_task_definition.ops["api"].family
      task_definition_arn = aws_ecs_task_definition.ops["api"].arn
      container           = "script"
      log_stream_prefix   = "ops/script/"
    }
    # The create-only secret generator (README "init-secrets"); null unless init_secrets_image is set.
    init_secrets = local.init_secrets_enabled ? {
      family              = aws_ecs_task_definition.init_secrets[0].family
      task_definition_arn = aws_ecs_task_definition.init_secrets[0].arn
      container           = "init-secrets"
      log_stream_prefix   = "init-secrets/init-secrets/"
      not_generated       = local.init_not_generated
    } : null
  }
}
