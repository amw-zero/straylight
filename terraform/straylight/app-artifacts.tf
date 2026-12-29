locals {
  container_apps = { for name, app in var.applications : name => app if app.container_port != null }
}

resource "aws_s3_bucket" "app_artifacts" {
  bucket = "${var.name}-app-${aws_vpc.main.owner_id}-${var.aws_region}"
}

resource "aws_s3_bucket_public_access_block" "app_artifacts" {
  bucket = aws_s3_bucket.app_artifacts.id

  block_public_acls       = true
  ignore_public_acls      = true
  block_public_policy     = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "app_artifacts" {
  bucket = aws_s3_bucket.app_artifacts.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_vpc_endpoint" "app_artifacts" {
  vpc_id            = aws_vpc.main.id
  service_name      = "com.amazonaws.${var.aws_region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [aws_route_table.private.id]
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = "*"
      Action    = "s3:GetObject"
      Resource  = "${aws_s3_bucket.app_artifacts.arn}/apps/*"
      Condition = { ArnLike = {
        "aws:PrincipalArn" = "arn:aws:iam::${aws_vpc.main.owner_id}:role${local.gateway_iam_path}${var.name}-app-*"
      } }
    }]
  })
}

resource "aws_security_group" "app_artifact_client" {
  name_prefix = "${var.name}-app-artifacts-"
  description = "Private container release downloads over HTTPS."
  vpc_id      = aws_vpc.main.id
}

resource "aws_vpc_security_group_egress_rule" "app_artifacts" {
  security_group_id = aws_security_group.app_artifact_client.id
  prefix_list_id    = aws_vpc_endpoint.app_artifacts.prefix_list_id
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

resource "aws_iam_role" "app_pull" {
  for_each = local.container_apps

  name_prefix          = "${var.name}-app-"
  path                 = local.gateway_iam_path
  permissions_boundary = var.app_pull_permissions_boundary_arn
  assume_role_policy   = data.aws_iam_policy_document.ec2.json
  tags = merge(
    { StraylightApp = each.key },
    each.value.ssm_access ? { StraylightSSM = "true" } : {},
  )
}

resource "aws_iam_role_policy" "app_pull" {
  for_each = local.container_apps

  name = "read-app-releases"
  role = aws_iam_role.app_pull[each.key].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "s3:GetObject"
      Resource  = "${aws_s3_bucket.app_artifacts.arn}/apps/${each.key}/*"
      Condition = { StringEquals = { "aws:SourceVpce" = aws_vpc_endpoint.app_artifacts.id } }
    }]
  })
}

resource "aws_iam_instance_profile" "app_pull" {
  for_each = local.container_apps

  name_prefix = "${var.name}-app-"
  path        = local.gateway_iam_path
  role        = aws_iam_role.app_pull[each.key].name
}

output "app_artifact_bucket" {
  description = "Private bucket that publishes versioned app image archives and release pointers."
  value       = aws_s3_bucket.app_artifacts.id
}
