variable "deployment_hosted_zone_id" {
  description = "Existing public hosted zone ID. Set to grant the scoped user and gateway DNS access."
  type        = string
  default     = null
}

data "aws_caller_identity" "deployment" {}

data "aws_route53_zone" "deployment" {
  count        = var.deployment_hosted_zone_id == null ? 0 : 1
  zone_id      = var.deployment_hosted_zone_id
  private_zone = false

  lifecycle {
    postcondition {
      condition     = !self.private_zone
      error_message = "Straylight needs an existing public hosted zone."
    }
  }
}

locals {
  deployment_account = data.aws_caller_identity.deployment.account_id
  deployment_zone    = one(data.aws_route53_zone.deployment[*].arn)
  deployment_domain  = try(lower(trimsuffix(data.aws_route53_zone.deployment[0].name, ".")), "")

  deployment_iam_arn    = "arn:aws:iam::${local.deployment_account}"
  deployment_ec2_arn    = "arn:aws:ec2:${var.aws_region}:${local.deployment_account}"
  gateway_role_arn      = "${local.deployment_iam_arn}:role/straylight/straylight-gateway-*"
  gateway_secret_arn    = "arn:aws:secretsmanager:${var.aws_region}:${local.deployment_account}:secret:straylight/gateway-??????"
  ssm_run_document      = "arn:aws:ssm:${var.aws_region}::document/AWS-RunShellScript"
  ssm_instance_core     = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
  state_bucket_arn      = aws_s3_bucket.state.arn
  state_object_arn      = "${local.state_bucket_arn}/straylight/terraform.tfstate"
  caddy_artifact_prefix = "straylight/artifacts/caddy/"
  caddy_artifact_arn    = "${local.state_bucket_arn}/${local.caddy_artifact_prefix}*"
  deployment_region     = { "aws:RequestedRegion" = var.aws_region }
  project_tag           = { "aws:ResourceTag/Project" = "straylight" }

  ec2_resource_creates = [
    "AllocateAddress", "CreateInternetGateway", "CreateRouteTable",
    "CreateSecurityGroup", "CreateSubnet", "CreateVpc", "ImportKeyPair",
  ]
  ec2_vpc_child_creates = ["CreateRouteTable", "CreateSecurityGroup", "CreateSubnet"]
  ec2_rule_changes = [
    "AuthorizeSecurityGroupEgress", "AuthorizeSecurityGroupIngress",
    "RevokeSecurityGroupEgress", "RevokeSecurityGroupIngress",
  ]
}

resource "aws_iam_user" "straylight_operator" {
  name = "straylight-operator"
}

resource "aws_iam_user_policy_attachment" "straylight_operator_browser_signin" {
  user       = aws_iam_user.straylight_operator.name
  policy_arn = "arn:aws:iam::aws:policy/SignInLocalDevelopmentAccess"
}

resource "aws_iam_user_policy_attachment" "straylight_operator_change_password" {
  user       = aws_iam_user.straylight_operator.name
  policy_arn = "arn:aws:iam::aws:policy/IAMUserChangePassword"
}

# This policy caps the runtime role even if the deployer adds an inline policy.
resource "aws_iam_policy" "straylight_gateway_boundary" {
  name = "straylight-gateway-boundary"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([for statement in [
      {
        Effect   = "Allow"
        Action   = ["route53:ListHostedZones", "route53:ListHostedZonesByName"]
        Resource = "*"
      },
      {
        Effect   = "Allow"
        Action   = "route53:ListResourceRecordSets"
        Resource = local.deployment_zone
      },
      {
        Effect   = "Allow"
        Action   = "route53:ChangeResourceRecordSets"
        Resource = local.deployment_zone
        Condition = {
          "ForAllValues:StringLike" = {
            "route53:ChangeResourceRecordSetsNormalizedRecordNames" = [
              "_acme-challenge.apps.${local.deployment_domain}",
              "_acme-challenge.?*.apps.${local.deployment_domain}",
            ]
          }
          # IAM wildcards can span dots. Limit app names to one DNS label.
          "ForAllValues:StringNotLike" = {
            "route53:ChangeResourceRecordSetsNormalizedRecordNames" = "_acme-challenge.*.*.apps.${local.deployment_domain}"
          }
          "ForAllValues:StringEquals" = {
            "route53:ChangeResourceRecordSetsRecordTypes" = "TXT"
          }
          Null = {
            "route53:ChangeResourceRecordSetsNormalizedRecordNames" = "false"
            "route53:ChangeResourceRecordSetsRecordTypes"           = "false"
          }
        }
      },
      {
        Effect   = "Allow"
        Action   = "route53:GetChange"
        Resource = "arn:aws:route53:::change/*"
      },
      ] : statement if var.deployment_hosted_zone_id != null], [
      {
        Effect   = "Allow"
        Action   = "secretsmanager:GetSecretValue"
        Resource = local.gateway_secret_arn
      },
      {
        Effect   = "Allow"
        Action   = "s3:GetObject"
        Resource = local.caddy_artifact_arn
      },
      {
        Effect   = "Allow"
        Action   = ["ssm:GetDocument", "ssm:DescribeDocument"]
        Resource = local.ssm_run_document
      },
      {
        Effect = "Allow"
        Action = [
          "ssm:DescribeAssociation", "ssm:ListAssociations", "ssm:ListInstanceAssociations",
          "ssm:UpdateAssociationStatus", "ssm:UpdateInstanceAssociationStatus", "ssm:UpdateInstanceInformation",
          "ssmmessages:CreateControlChannel", "ssmmessages:CreateDataChannel",
          "ssmmessages:OpenControlChannel", "ssmmessages:OpenDataChannel",
          "ec2messages:AcknowledgeMessage", "ec2messages:DeleteMessage",
          "ec2messages:FailMessage", "ec2messages:GetEndpoint", "ec2messages:GetMessages", "ec2messages:SendReply",
        ]
        Resource  = "*"
        Condition = { StringEquals = local.deployment_region }
      },
    ])
  })
}

resource "aws_iam_policy" "straylight_deployment" {
  name = "straylight-deployment"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([
      {
        Effect   = "Allow"
        Action   = ["s3:GetBucketLocation", "s3:ListBucket"]
        Resource = local.state_bucket_arn
      },
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject"]
        Resource = [local.state_object_arn, "${local.state_object_arn}.tflock"]
      },
      {
        Effect   = "Allow"
        Action   = "s3:DeleteObject"
        Resource = "${local.state_object_arn}.tflock"
      },
      {
        Effect = "Allow"
        Action = [
          "s3:GetObject", "s3:PutObject", "s3:AbortMultipartUpload",
          "s3:DeleteObject", "s3:DeleteObjectVersion",
          "s3:GetObjectTagging", "s3:PutObjectTagging", "s3:DeleteObjectTagging",
        ]
        Resource = local.caddy_artifact_arn
      },
      {
        Effect    = "Allow"
        Action    = "s3:ListBucketVersions"
        Resource  = local.state_bucket_arn
        Condition = { StringLike = { "s3:prefix" = "${local.caddy_artifact_prefix}*" } }
      },
      ], [for statement in [
        {
          Effect   = "Allow"
          Action   = ["route53:GetHostedZone", "route53:ListResourceRecordSets", "route53:ListTagsForResource"]
          Resource = local.deployment_zone
        },
        {
          Effect   = "Allow"
          Action   = "route53:ChangeResourceRecordSets"
          Resource = local.deployment_zone
          Condition = { "ForAllValues:StringEquals" = {
            "route53:ChangeResourceRecordSetsNormalizedRecordNames" = [
              "vpn.${local.deployment_domain}", "\\052.apps.${local.deployment_domain}",
            ]
            "route53:ChangeResourceRecordSetsRecordTypes" = "A"
          } }
        },
        {
          Effect   = "Allow"
          Action   = "route53:GetChange"
          Resource = "arn:aws:route53:::change/*"
        },
      ] : statement if var.deployment_hosted_zone_id != null], [
      {
        Effect = "Allow"
        Action = [
          "secretsmanager:CreateSecret", "secretsmanager:DescribeSecret",
          "secretsmanager:GetResourcePolicy", "secretsmanager:ListSecretVersionIds", "secretsmanager:RestoreSecret",
          "secretsmanager:TagResource", "secretsmanager:UntagResource",
        ]
        Resource = local.gateway_secret_arn
      },
      {
        Effect    = "Allow"
        Action    = "secretsmanager:DeleteSecret"
        Resource  = local.gateway_secret_arn
        Condition = { BoolIfExists = { "secretsmanager:ForceDeleteWithoutRecovery" = "false" } }
      },
      {
        Effect   = "Allow"
        Action   = "iam:CreateRole"
        Resource = local.gateway_role_arn
        Condition = { StringEquals = {
          "iam:PermissionsBoundary" = aws_iam_policy.straylight_gateway_boundary.arn
        } }
      },
      {
        Effect = "Allow"
        Action = [
          "iam:DeleteRole", "iam:DeleteRolePolicy", "iam:GetRole", "iam:GetRolePolicy",
          "iam:ListAttachedRolePolicies", "iam:ListInstanceProfilesForRole", "iam:ListRolePolicies",
          "iam:ListRoleTags", "iam:TagRole", "iam:UntagRole",
        ]
        Resource = local.gateway_role_arn
      },
      {
        Effect   = "Allow"
        Action   = "iam:PutRolePolicy"
        Resource = local.gateway_role_arn
        Condition = { StringEquals = {
          "iam:PermissionsBoundary" = aws_iam_policy.straylight_gateway_boundary.arn
        } }
      },
      {
        Effect    = "Allow"
        Action    = ["iam:AttachRolePolicy", "iam:DetachRolePolicy"]
        Resource  = local.gateway_role_arn
        Condition = { ArnEquals = { "iam:PolicyARN" = local.ssm_instance_core } }
      },
      {
        Effect    = "Allow"
        Action    = "iam:PassRole"
        Resource  = local.gateway_role_arn
        Condition = { StringEquals = { "iam:PassedToService" = "ec2.amazonaws.com" } }
      },
      {
        Effect = "Allow"
        Action = [
          "iam:AddRoleToInstanceProfile", "iam:CreateInstanceProfile", "iam:DeleteInstanceProfile",
          "iam:GetInstanceProfile", "iam:ListInstanceProfileTags", "iam:RemoveRoleFromInstanceProfile",
          "iam:TagInstanceProfile", "iam:UntagInstanceProfile",
        ]
        Resource = "${local.deployment_iam_arn}:instance-profile/straylight/straylight-*"
      },
      {
        Effect   = "Allow"
        Action   = "ssm:SendCommand"
        Resource = local.ssm_run_document
      },
      {
        Effect   = "Allow"
        Action   = "ssm:SendCommand"
        Resource = "${local.deployment_ec2_arn}:instance/*"
        Condition = { StringEquals = {
          "ssm:resourceTag/Name"    = "straylight-gateway"
          "ssm:resourceTag/Project" = "straylight"
        } }
      },
      {
        Effect    = "Allow"
        Action    = ["ssm:DescribeInstanceInformation", "ssm:GetCommandInvocation"]
        Resource  = "*"
        Condition = { StringEquals = local.deployment_region }
      },
      {
        Effect   = "Allow"
        Action   = ["iam:GetUser", "iam:EnableMFADevice", "iam:ListMFADevices", "iam:ResyncMFADevice"]
        Resource = aws_iam_user.straylight_operator.arn
      },
      {
        Effect   = "Allow"
        Action   = "iam:CreateVirtualMFADevice"
        Resource = "${local.deployment_iam_arn}:mfa/*"
      },
      {
        Effect   = "Allow"
        Action   = ["iam:ListAccountAliases", "iam:ListVirtualMFADevices"]
        Resource = "*"
      },
    ])
  })
}

resource "aws_iam_policy" "straylight_deployment_ec2" {
  name = "straylight-deployment-ec2"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Action    = "ec2:Describe*"
        Resource  = "*"
        Condition = { StringEquals = local.deployment_region }
      },
      {
        Effect = "Allow"
        Action = [for action in local.ec2_resource_creates : "ec2:${action}"]
        Resource = [
          "${local.deployment_ec2_arn}:elastic-ip/*", "${local.deployment_ec2_arn}:internet-gateway/*",
          "${local.deployment_ec2_arn}:route-table/*", "${local.deployment_ec2_arn}:security-group/*",
          "${local.deployment_ec2_arn}:subnet/*", "${local.deployment_ec2_arn}:vpc/*",
          "${local.deployment_ec2_arn}:key-pair/straylight-*",
        ]
        Condition = { StringEquals = { "aws:RequestTag/Project" = "straylight" } }
      },
      {
        Effect    = "Allow"
        Action    = [for action in local.ec2_vpc_child_creates : "ec2:${action}"]
        Resource  = "${local.deployment_ec2_arn}:vpc/*"
        Condition = { StringEquals = local.project_tag }
      },
      {
        Effect    = "Allow"
        Action    = "ec2:RunInstances"
        Resource  = "${local.deployment_ec2_arn}:instance/*"
        Condition = { StringEquals = { "aws:RequestTag/Project" = "straylight" } }
      },
      {
        Effect = "Allow"
        Action = "ec2:RunInstances"
        Resource = [
          "arn:aws:ec2:${var.aws_region}::image/*",
          "${local.deployment_ec2_arn}:network-interface/*", "${local.deployment_ec2_arn}:volume/*",
          "${local.deployment_ec2_arn}:key-pair/straylight-*",
        ]
      },
      {
        Effect    = "Allow"
        Action    = "ec2:RunInstances"
        Resource  = ["${local.deployment_ec2_arn}:subnet/*", "${local.deployment_ec2_arn}:security-group/*"]
        Condition = { StringEquals = local.project_tag }
      },
      {
        Effect   = "Allow"
        Action   = "ec2:CreateTags"
        Resource = "${local.deployment_ec2_arn}:*"
        Condition = { StringEquals = {
          "ec2:CreateAction" = concat(local.ec2_resource_creates, local.ec2_rule_changes, ["RunInstances"])
        } }
      },
      {
        Effect    = "Allow"
        Action    = ["ec2:CreateTags", "ec2:DeleteTags"]
        Resource  = "${local.deployment_ec2_arn}:*"
        Condition = { StringEquals = local.project_tag }
      },
      {
        Effect = "Allow"
        Action = [
          "ec2:AssociateIamInstanceProfile", "ec2:DisassociateIamInstanceProfile", "ec2:ReplaceIamInstanceProfileAssociation",
          "ec2:ModifyInstanceAttribute", "ec2:ModifyInstanceMetadataOptions", "ec2:ModifyInstanceCreditSpecification",
          "ec2:RebootInstances", "ec2:StartInstances", "ec2:StopInstances", "ec2:TerminateInstances",
        ]
        Resource  = "${local.deployment_ec2_arn}:instance/*"
        Condition = { StringEquals = local.project_tag }
      },
      {
        Effect    = "Allow"
        Action    = "ec2:CreateVolume"
        Resource  = "${local.deployment_ec2_arn}:volume/*"
        Condition = { StringEquals = { "aws:RequestTag/Project" = "straylight" } }
      },
      {
        Effect   = "Allow"
        Action   = "ec2:CreateTags"
        Resource = "${local.deployment_ec2_arn}:volume/*"
        Condition = { StringEquals = {
          "ec2:CreateAction"       = "CreateVolume"
          "aws:RequestTag/Project" = "straylight"
        } }
      },
      {
        Effect    = "Allow"
        Action    = ["ec2:AttachVolume", "ec2:DetachVolume"]
        Resource  = ["${local.deployment_ec2_arn}:instance/*", "${local.deployment_ec2_arn}:volume/*"]
        Condition = { StringEquals = local.project_tag }
      },
      {
        Effect    = "Allow"
        Action    = "ec2:ModifyVolume"
        Resource  = "${local.deployment_ec2_arn}:volume/*"
        Condition = { StringEquals = local.project_tag }
      },
      {
        Effect   = "Allow"
        Action   = "ec2:DeleteKeyPair"
        Resource = "${local.deployment_ec2_arn}:key-pair/straylight-*"
      },
      {
        Effect = "Allow"
        Action = concat([for action in local.ec2_rule_changes : "ec2:${action}"], [
          "ec2:ReleaseAddress",
          "ec2:AssociateRouteTable", "ec2:DisassociateRouteTable", "ec2:ReplaceRouteTableAssociation",
          "ec2:AttachInternetGateway", "ec2:DetachInternetGateway", "ec2:DeleteInternetGateway",
          "ec2:CreateRoute", "ec2:ReplaceRoute", "ec2:DeleteRoute", "ec2:DeleteRouteTable",
          "ec2:DeleteSecurityGroup", "ec2:ModifySecurityGroupRules",
          "ec2:DeleteSubnet", "ec2:ModifySubnetAttribute", "ec2:DeleteVpc", "ec2:ModifyVpcAttribute",
        ])
        Resource  = "${local.deployment_ec2_arn}:*"
        Condition = { StringEquals = local.project_tag }
      },
      {
        # Tagged egress rules require permission on both the group and the new rule.
        Effect    = "Allow"
        Action    = "ec2:AuthorizeSecurityGroupEgress"
        Resource  = "${local.deployment_ec2_arn}:security-group-rule/*"
        Condition = { StringEquals = { "aws:RequestTag/Project" = "straylight" } }
      },
      {
        Effect    = "Allow"
        Action    = ["ec2:AssociateAddress", "ec2:DisassociateAddress"]
        Resource  = ["${local.deployment_ec2_arn}:elastic-ip/*", "${local.deployment_ec2_arn}:instance/*"]
        Condition = { StringEquals = local.project_tag }
      },
      {
        Effect    = "Allow"
        Action    = "ec2:ModifyNetworkInterfaceAttribute"
        Resource  = "${local.deployment_ec2_arn}:security-group/*"
        Condition = { StringEquals = local.project_tag }
      },
      {
        # EC2 creates the primary network interface without the instance's tags.
        Effect   = "Allow"
        Action   = ["ec2:AssociateAddress", "ec2:DisassociateAddress", "ec2:ModifyNetworkInterfaceAttribute"]
        Resource = "${local.deployment_ec2_arn}:network-interface/*"
      },
    ]
  })
}

resource "aws_iam_user_policy_attachment" "straylight_operator_deployment" {
  user       = aws_iam_user.straylight_operator.name
  policy_arn = aws_iam_policy.straylight_deployment.arn
}

resource "aws_iam_user_policy_attachment" "straylight_operator_deployment_ec2" {
  user       = aws_iam_user.straylight_operator.name
  policy_arn = aws_iam_policy.straylight_deployment_ec2.arn
}

output "gateway_permissions_boundary_arn" {
  description = "Use this as gateway_permissions_boundary_arn in the Straylight Terraform configuration."
  value       = aws_iam_policy.straylight_gateway_boundary.arn
}
