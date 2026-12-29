resource "aws_secretsmanager_secret" "application" {
  for_each = { for name, app in var.applications : name => app if app.secrets }

  name                    = "${var.name}/apps/${each.key}"
  recovery_window_in_days = 30
}

resource "aws_iam_role_policy" "app_secrets" {
  for_each = aws_secretsmanager_secret.application

  name = "read-app-secret"
  role = aws_iam_role.app_pull[each.key].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "secretsmanager:GetSecretValue"
      Resource = each.value.arn
    }]
  })
}

output "app_secret_arns" {
  description = "Secret ARNs for container applications with managed secrets."
  value       = { for name, secret in aws_secretsmanager_secret.application : name => secret.arn }
}

output "app_secret_inputs" {
  description = "Public input rules for app secrets. Actual secret values are stored in Secrets Manager."
  value = {
    for name, app in var.applications : name => {
      keys      = sort(tolist(app.secret_env))
      constants = app.secret_constants
      generated = sort(tolist(app.secret_generated))
    } if app.secrets
  }
}
