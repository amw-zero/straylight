data "aws_iam_policy_document" "ec2" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "gateway" {
  name_prefix          = "${var.name}-gateway-"
  path                 = local.gateway_iam_path
  permissions_boundary = var.gateway_permissions_boundary_arn
  assume_role_policy   = data.aws_iam_policy_document.ec2.json
}

data "aws_iam_policy_document" "dns" {
  count = var.hosted_zone_id == null ? 0 : 1

  statement {
    actions   = ["route53:ListResourceRecordSets"]
    resources = [data.aws_route53_zone.main[0].arn]
  }

  statement {
    actions   = ["route53:ChangeResourceRecordSets"]
    resources = [data.aws_route53_zone.main[0].arn]

    condition {
      test     = "ForAllValues:StringEquals"
      variable = "route53:ChangeResourceRecordSetsNormalizedRecordNames"
      values = concat(
        ["_acme-challenge.apps.${local.domain}", "_acme-challenge.auth.apps.${local.domain}"],
        [for app in keys(var.applications) : "_acme-challenge.${app}.apps.${local.domain}"],
      )
    }
    condition {
      test     = "ForAllValues:StringEquals"
      variable = "route53:ChangeResourceRecordSetsRecordTypes"
      values   = ["TXT"]
    }
  }

  statement {
    actions   = ["route53:GetChange"]
    resources = ["arn:aws:route53:::change/*"]
  }

  statement {
    actions   = ["route53:ListHostedZonesByName", "route53:ListHostedZones"]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "dns" {
  count  = length(data.aws_iam_policy_document.dns)
  role   = aws_iam_role.gateway.id
  policy = data.aws_iam_policy_document.dns[count.index].json
}

moved {
  from = aws_iam_role_policy.dns
  to   = aws_iam_role_policy.dns[0]
}

# Bootstrap and recovery without an inbound administrative port.
resource "aws_iam_role_policy_attachment" "ssm" {
  role       = aws_iam_role.gateway.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy" "caddy_artifact" {
  name = "straylight-caddy-artifact"
  role = aws_iam_role.gateway.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "s3:GetObject"
      Resource = "arn:aws:s3:::${aws_s3_object.gateway_caddy.bucket}/${aws_s3_object.gateway_caddy.key}"
    }]
  })
}

resource "aws_iam_instance_profile" "gateway" {
  name_prefix = "${var.name}-"
  path        = local.gateway_iam_path
  role        = aws_iam_role.gateway.name
}

resource "aws_secretsmanager_secret" "gateway" {
  name                    = "${var.name}/gateway"
  description             = "Gateway runtime credentials; populate outside Terraform. Never include the CA signing key."
  recovery_window_in_days = 30
}

data "aws_iam_policy_document" "secrets" {
  statement {
    actions   = ["secretsmanager:GetSecretValue"]
    resources = [aws_secretsmanager_secret.gateway.arn]
  }
}

resource "aws_iam_role_policy" "secrets" {
  role   = aws_iam_role.gateway.id
  policy = data.aws_iam_policy_document.secrets.json
}
