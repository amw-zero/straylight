locals {
  app_artifact_bucket_arn = "arn:aws:s3:::straylight-app-${local.deployment_account}-${var.aws_region}"
  app_secret_arn          = "arn:aws:secretsmanager:${var.aws_region}:${local.deployment_account}:secret:straylight/apps/"
  app_pull_role_arn       = "${local.deployment_iam_arn}:role/straylight/straylight-app-*"
  artifact_endpoint_dependencies = [
    for resource in ["vpc", "subnet", "route-table", "security-group"] : "${local.deployment_ec2_arn}:${resource}/*"
  ]
}

resource "aws_iam_policy" "straylight_app_pull_boundary" {
  name = "straylight-app-pull-boundary"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "s3:GetObject"
      Resource = "${local.app_artifact_bucket_arn}/apps/$${aws:PrincipalTag/StraylightApp}/*"
      }, {
      Effect   = "Allow"
      Action   = "secretsmanager:GetSecretValue"
      Resource = "${local.app_secret_arn}$${aws:PrincipalTag/StraylightApp}-??????"
      }, {
      Effect = "Allow"
      Action = [
        "ssm:UpdateInstanceInformation",
        "ssmmessages:CreateControlChannel", "ssmmessages:CreateDataChannel",
        "ssmmessages:OpenControlChannel", "ssmmessages:OpenDataChannel",
      ]
      Resource = "*"
      Condition = { StringEquals = {
        "aws:PrincipalTag/StraylightSSM" = "true"
        "aws:RequestedRegion"            = var.aws_region
      } }
    }]
  })
}

resource "aws_iam_policy" "straylight_application_deployment" {
  name = "straylight-application-deployment"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "secretsmanager:CreateSecret", "secretsmanager:DescribeSecret",
          "secretsmanager:GetResourcePolicy", "secretsmanager:ListSecretVersionIds",
          "secretsmanager:RestoreSecret", "secretsmanager:TagResource", "secretsmanager:UntagResource",
        ]
        Resource = "${local.app_secret_arn}*-??????"
      },
      {
        Effect    = "Allow"
        Action    = "secretsmanager:DeleteSecret"
        Resource  = "${local.app_secret_arn}*-??????"
        Condition = { BoolIfExists = { "secretsmanager:ForceDeleteWithoutRecovery" = "false" } }
      },
      {
        Effect    = "Allow"
        Action    = ["ec2:CreateVpcEndpoint", "ec2:ModifyVpcEndpoint"]
        Resource  = local.artifact_endpoint_dependencies
        Condition = { StringEquals = local.project_tag }
      },
      {
        Effect   = "Allow"
        Action   = "ec2:CreateVpcEndpoint"
        Resource = "${local.deployment_ec2_arn}:vpc-endpoint/*"
        Condition = { StringEquals = {
          "aws:RequestTag/Project" = "straylight"
          "ec2:VpceServiceName"    = "com.amazonaws.${var.aws_region}.s3"
        } }
      },
      {
        Effect    = "Allow"
        Action    = ["ec2:ModifyVpcEndpoint", "ec2:DeleteVpcEndpoints"]
        Resource  = "${local.deployment_ec2_arn}:vpc-endpoint/*"
        Condition = { StringEquals = local.project_tag }
      },
      {
        Effect    = "Allow"
        Action    = "ec2:CreateTags"
        Resource  = "${local.deployment_ec2_arn}:vpc-endpoint/*"
        Condition = { StringEquals = { "ec2:CreateAction" = "CreateVpcEndpoint", "aws:RequestTag/Project" = "straylight" } }
      },
      {
        Effect = "Allow"
        Action = [
          "s3:CreateBucket", "s3:DeleteBucket", "s3:ListBucket", "s3:GetBucket*",
          "s3:GetAccelerateConfiguration", "s3:GetEncryptionConfiguration", "s3:GetLifecycleConfiguration", "s3:GetReplicationConfiguration",
          "s3:ListTagsForResource", "s3:TagResource", "s3:UntagResource",
          "s3:PutBucketTagging", "s3:PutBucketPublicAccessBlock",
          "s3:PutEncryptionConfiguration",
        ]
        Resource = local.app_artifact_bucket_arn
      },
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject", "s3:AbortMultipartUpload"]
        Resource = "${local.app_artifact_bucket_arn}/apps/*"
      },
      {
        Effect   = "Allow"
        Action   = ["iam:CreateRole", "iam:PutRolePolicy"]
        Resource = local.app_pull_role_arn
        Condition = { StringEquals = {
          "iam:PermissionsBoundary" = aws_iam_policy.straylight_app_pull_boundary.arn
        } }
      },
      {
        Effect = "Allow"
        Action = [
          "iam:DeleteRole", "iam:GetRole", "iam:GetRolePolicy", "iam:DeleteRolePolicy",
          "iam:ListRolePolicies", "iam:ListAttachedRolePolicies", "iam:ListInstanceProfilesForRole",
          "iam:ListRoleTags", "iam:TagRole", "iam:UntagRole",
        ]
        Resource = local.app_pull_role_arn
      },
      {
        Effect    = "Allow"
        Action    = "iam:PassRole"
        Resource  = local.app_pull_role_arn
        Condition = { StringEquals = { "iam:PassedToService" = "ec2.amazonaws.com" } }
      },
    ]
  })
}

resource "aws_iam_user_policy_attachment" "straylight_operator_applications" {
  user       = aws_iam_user.straylight_operator.name
  policy_arn = aws_iam_policy.straylight_application_deployment.arn
}

output "app_pull_permissions_boundary_arn" {
  description = "Use as app_pull_permissions_boundary_arn in the Straylight stack for scoped app artifact reads."
  value       = aws_iam_policy.straylight_app_pull_boundary.arn
}
