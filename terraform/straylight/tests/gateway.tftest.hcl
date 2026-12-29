mock_provider "aws" {
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" }
  }
  mock_data "aws_route53_zone" {
    defaults = {
      name         = "example.net."
      arn          = "arn:aws:route53:::hostedzone/ZTEST"
      private_zone = false
    }
  }
  mock_data "aws_availability_zones" {
    defaults = { names = ["us-east-1a"] }
  }
  mock_resource "aws_vpc" {
    defaults = { owner_id = "123456789012" }
  }
  mock_resource "aws_s3_bucket" {
    defaults = { arn = "arn:aws:s3:::straylight-app-123456789012-us-east-1" }
  }
}

variables {
  hosted_zone_id          = "ZTEST"
  ami_id                  = "ami-test"
  acme_email              = "owner@example.net"
  gateway_artifact_bucket = "straylight-test-artifacts"
  gateway_caddy_binary    = "../../gateway/caddy.service"
}

run "private_network" {
  command = plan

  assert {
    condition = alltrue([
      for rule in aws_security_group.gateway.ingress :
      rule.protocol == "udp" && rule.from_port == 1194 && rule.to_port == 1194 && length(rule.cidr_blocks) == 1 && contains(rule.cidr_blocks, "0.0.0.0/0")
    ]) && length(aws_security_group.gateway.ingress) == 1
    error_message = "Only OpenVPN may have public ingress."
  }

  assert {
    condition = (
      length(aws_route_table.private.route) == 0 &&
      !aws_instance.application["demo"].associate_public_ip_address &&
      aws_instance.gateway.metadata_options[0].http_tokens == "required" &&
      aws_instance.application["demo"].root_block_device[0].encrypted &&
      aws_instance.gateway.root_block_device[0].encrypted
    )
    error_message = "Private routing, IMDSv2, and encrypted volumes are required."
  }

  assert {
    condition = (
      length(aws_key_pair.admin) == 0 &&
      length(aws_vpc_security_group_egress_rule.backend_ssh) == 0 &&
      aws_secretsmanager_secret.gateway.recovery_window_in_days == 30 &&
      contains(keys(output.gateway_configuration), "settings.json") &&
      !contains(keys(output.gateway_configuration), "install.sh") &&
      !contains(keys(output.gateway_configuration), "caddy-artifact.json")
    )
    error_message = "Deployment must need no SSH key, retain recoverable secrets, and export public configuration only."
  }

  assert {
    condition = (
      aws_s3_object.gateway_caddy.bucket == var.gateway_artifact_bucket &&
      aws_s3_object.gateway_caddy.key == "straylight/artifacts/caddy/${filesha256(var.gateway_caddy_binary)}/caddy" &&
      aws_s3_object.gateway_caddy.server_side_encryption == "AES256"
    )
    error_message = "Caddy must be deployed as a content-addressed, encrypted artifact."
  }

  assert {
    condition = alltrue([
      for rule in aws_security_group.application["demo"].ingress :
      try(length(rule.cidr_blocks), 0) == 0 && try(length(rule.ipv6_cidr_blocks), 0) == 0 &&
      length(rule.security_groups) == 1 && contains([22, 3000], rule.from_port)
    ]) && length(aws_security_group.application["demo"].egress) == 0
    error_message = "Backends may accept only gateway traffic and have no general egress."
  }
}

run "second_application" {
  command = plan
  variables {
    applications = {
      demo  = {}
      notes = { port = 8080, instance_type = "t3.small" }
    }
  }

  assert {
    condition = (
      length(aws_instance.application) == 2 &&
      aws_vpc_security_group_egress_rule.backend_http["notes"].to_port == 8080 &&
      aws_instance.application["notes"].instance_type == "t3.small" &&
      length(aws_route53_record.applications[0].records) == 1 && contains(aws_route53_record.applications[0].records, "10.8.0.1") &&
      strcontains(output.gateway_configuration["dnsmasq.conf"], "host-record=notes.apps.example.net,10.8.0.1")
    )
    error_message = "Adding an app must preserve private addressing and its independent settings."
  }
}

run "private_container_app" {
  command = apply

  variables {
    app_pull_permissions_boundary_arn = "arn:aws:iam::123456789012:policy/straylight-app-pull-boundary"
    applications = {
      demo = {}
      notes = {
        ami_id         = "ami-container-host"
        volume_size    = 30
        port           = 8080
        container_port = 3000
      }
    }
  }

  assert {
    condition = (
      aws_vpc_endpoint.app_artifacts.vpc_endpoint_type == "Gateway" &&
      aws_vpc_endpoint.app_artifacts.route_table_ids == toset([aws_route_table.private.id]) &&
      one(jsondecode(aws_vpc_endpoint.app_artifacts.policy).Statement).Resource == "${aws_s3_bucket.app_artifacts.arn}/apps/*" &&
      one(jsondecode(aws_vpc_endpoint.app_artifacts.policy).Statement).Action == "s3:GetObject" &&
      aws_vpc_security_group_egress_rule.app_artifacts.prefix_list_id == aws_vpc_endpoint.app_artifacts.prefix_list_id &&
      aws_vpc_security_group_egress_rule.app_artifacts.to_port == 443 &&
      aws_s3_bucket_public_access_block.app_artifacts.block_public_acls &&
      aws_s3_bucket_public_access_block.app_artifacts.ignore_public_acls &&
      aws_s3_bucket_public_access_block.app_artifacts.block_public_policy &&
      aws_s3_bucket_public_access_block.app_artifacts.restrict_public_buckets
    )
    error_message = "The app host must download releases through the restricted S3 gateway endpoint."
  }

  assert {
    condition = (
      !contains(aws_instance.application["demo"].vpc_security_group_ids, aws_security_group.app_artifact_client.id) &&
      contains(aws_instance.application["notes"].vpc_security_group_ids, aws_security_group.app_artifact_client.id) &&
      aws_instance.application["notes"].iam_instance_profile == aws_iam_instance_profile.app_pull["notes"].name &&
      one(jsondecode(aws_iam_role_policy.app_pull["notes"].policy).Statement).Resource == "${aws_s3_bucket.app_artifacts.arn}/apps/notes/*" &&
      one(jsondecode(aws_iam_role_policy.app_pull["notes"].policy).Statement).Condition.StringEquals["aws:SourceVpce"] == aws_vpc_endpoint.app_artifacts.id
    )
    error_message = "Only the container app should have a role and network access to its own release prefix."
  }
}

run "container_app_with_plaid" {
  command = apply

  variables {
    applications = {
      demo = {}
      accounts-dash = {
        ami_id             = "ami-container-host"
        container_port     = 4000
        data_owner_uid     = 1000
        https_egress_hosts = ["sandbox.plaid.com"]
      }
    }
  }

  override_resource {
    target = aws_instance.gateway
    values = { private_ip = "10.42.0.10" }
  }

  override_resource {
    target = aws_instance.application["accounts-dash"]
    values = { private_ip = "10.42.1.10" }
  }

  assert {
    condition = (
      length(aws_route_table.private.route) == 0 &&
      length(aws_security_group.application["demo"].egress) == 0 &&
      one(aws_security_group.application["accounts-dash"].egress).security_groups == toset([aws_security_group.gateway.id]) &&
      one(aws_security_group.application["accounts-dash"].egress).to_port == 3128 &&
      one(aws_security_group.app_https_proxy[0].ingress).security_groups == toset([aws_security_group.application["accounts-dash"].id]) &&
      try(length(one(aws_security_group.app_https_proxy[0].ingress).cidr_blocks), 0) == 0 &&
      contains(aws_instance.gateway.vpc_security_group_ids, aws_security_group.app_https_proxy[0].id)
    )
    error_message = "Only the opted-in backend may reach the proxy, with no default route in the app subnet."
  }

  assert {
    condition = (
      strcontains(output.gateway_configuration["app-proxy.conf"], "http_port ${aws_instance.gateway.private_ip}:3128") &&
      strcontains(output.gateway_configuration["app-proxy.conf"], "acl src_accounts-dash src 10.42.1.10/32") &&
      strcontains(output.gateway_configuration["app-proxy.conf"], "acl dst_accounts-dash dstdomain -n sandbox.plaid.com") &&
      strcontains(aws_instance.application["accounts-dash"].user_data, "HTTPS_PROXY=http://${aws_instance.gateway.private_ip}:3128") &&
      strcontains(aws_instance.application["accounts-dash"].user_data, "/var/lib/straylight/app-data,target=/data")
    )
    error_message = "The opted-in app must use its own destination allowlist and its root-disk data directory."
  }
}

run "gateway_before_dns" {
  command = apply
  variables {
    hosted_zone_id = null
    acme_email     = null
  }

  assert {
    condition = (
      length(data.aws_route53_zone.main) == 0 &&
      length(aws_route53_record.vpn) == 0 &&
      length(aws_route53_record.applications) == 0 &&
      length(aws_iam_role_policy.dns) == 0 &&
      length(aws_security_group.gateway.ingress) == 0 &&
      output.deployment.vpn_endpoint == null &&
      output.applications.demo.url == null &&
      length(output.gateway_configuration) == 0
    )
    error_message = "The first deployment should leave DNS, VPN ingress, and site configuration inactive."
  }

  assert {
    condition = (
      aws_iam_role_policy_attachment.ssm.policy_arn == "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore" &&
      aws_instance.gateway.ami == "ami-test" && !aws_instance.application["demo"].associate_public_ip_address
    )
    error_message = "Gateway provisioning and private app connectivity must work without DNS."
  }
}

run "vpn_only_before_dns" {
  command = plan
  variables {
    hosted_zone_id       = null
    acme_email           = null
    vpn_test_client_cidr = "198.51.100.10/32"
  }

  assert {
    condition = (
      length(aws_route53_record.vpn) == 0 &&
      length(aws_iam_role_policy.dns) == 0 &&
      output.gateway_instance_id == run.gateway_before_dns.gateway_instance_id &&
      output.vpn_endpoint == run.gateway_before_dns.gateway_public_ip &&
      output.deployment.auth_url == null &&
      toset(keys(output.gateway_configuration)) == toset(["settings.json", "firewall.nft", "openvpn.conf", "openvpn.service", "secrets.py", "secrets.service"]) &&
      jsondecode(output.gateway_configuration["settings.json"]).owner_email == null
    )
    error_message = "VPN-only deployment must use the existing gateway and Elastic IP without configuring DNS or HTTPS."
  }

  assert {
    condition = (
      length(aws_security_group.gateway.ingress) == 1 &&
      alltrue([for rule in aws_security_group.gateway.ingress :
        rule.protocol == "udp" && rule.from_port == 1194 && rule.to_port == 1194 &&
        rule.cidr_blocks == tolist(["198.51.100.10/32"])
      ])
    )
    error_message = "VPN-only deployment must open UDP 1194 to the test client only."
  }
}

run "reject_broad_vpn_test_cidr" {
  command = plan
  variables {
    vpn_test_client_cidr = "0.0.0.0/0"
  }
  expect_failures = [var.vpn_test_client_cidr]
}

run "enable_dns_on_existing_gateway" {
  command = plan

  assert {
    condition = (
      output.gateway_instance_id == run.gateway_before_dns.gateway_instance_id &&
      aws_route53_record.vpn[0].name == "vpn.example.net" &&
      aws_route53_record.applications[0].name == "*.apps.example.net"
    )
    error_message = "Adding DNS should keep the existing gateway instance."
  }

  assert {
    condition = (
      contains(keys(output.gateway_configuration), "dns.service") &&
      strcontains(output.gateway_configuration["dnsmasq.conf"], "listen-address=10.8.0.1") &&
      strcontains(output.gateway_configuration["dnsmasq.conf"], "host-record=auth.apps.example.net,10.8.0.1") &&
      strcontains(output.gateway_configuration["dnsmasq.conf"], "host-record=demo.apps.example.net,10.8.0.1")
    )
    error_message = "The gateway must serve the portal and configured app names on the VPN address."
  }
}

run "dns_requires_email" {
  command = plan
  variables {
    acme_email = null
  }
  expect_failures = [var.acme_email]
}

run "reject_vpn_overlap" {
  command = plan
  variables {
    vpc_cidr = "10.8.0.0/16"
  }
  expect_failures = [aws_vpc.main]
}

run "managed_app_secrets" {
  command = apply

  variables {
    applications = {
      demo = {}
      notes = {
        ami_id           = "ami-container-host"
        container_port   = 3000
        data_owner_uid   = 1000
        data_volume_size = 10
        ssm_access       = true
        secrets          = true
        secret_env       = ["API_TOKEN", "MODE", "SIGNING_KEY"]
        secret_constants = { MODE = "test" }
        secret_generated = ["SIGNING_KEY"]
      }
    }
  }

  override_resource {
    target = aws_secretsmanager_secret.application["notes"]
    values = { arn = "arn:aws:secretsmanager:us-east-1:123456789012:secret:straylight/apps/notes-abcdef" }
  }

  override_resource {
    target = aws_ebs_volume.application_data["notes"]
    values = { id = "vol-00000000000000001" }
  }

  assert {
    condition = (
      length(aws_ebs_volume.application_data) == 1 &&
      aws_ebs_volume.application_data["notes"].encrypted &&
      aws_ebs_volume.application_data["notes"].type == "gp3" &&
      aws_ebs_volume.application_data["notes"].size == 10 &&
      aws_volume_attachment.application_data["notes"].volume_id == output.app_data_volume_ids["notes"] &&
      aws_volume_attachment.application_data["notes"].instance_id == aws_instance.application["notes"].id &&
      aws_volume_attachment.application_data["notes"].stop_instance_before_detaching &&
      strcontains(aws_instance.application["notes"].user_data, "volume='vol-00000000000000001'") &&
      !strcontains(aws_instance.application["notes"].user_data, "mkfs") &&
      strcontains(aws_instance.application["notes"].user_data, "Requires=straylight-app-data.service")
    )
    error_message = "Stateful apps must mount their dedicated encrypted data volume before starting Docker. The startup script must never format it."
  }

  assert {
    condition = (
      toset(keys(aws_iam_role_policy.app_ssm)) == toset(["notes"]) &&
      aws_iam_role.app_pull["notes"].tags.StraylightSSM == "true" &&
      strcontains(output.gateway_configuration["app-proxy.conf"], "ssmmessages.us-east-1.amazonaws.com") &&
      strcontains(aws_instance.application["notes"].user_data, "Environment=\"no_proxy=169.254.169.254\"") &&
      !strcontains(aws_instance.application["demo"].user_data, "amazon-ssm-agent") &&
      !aws_instance.application["notes"].associate_public_ip_address
    )
    error_message = "Only opted-in app hosts may use SSM Agent through the gateway proxy, while remaining private."
  }

  assert {
    condition = (
      length(aws_secretsmanager_secret.application) == 1 &&
      toset(output.app_secret_inputs["notes"].keys) == toset(["API_TOKEN", "MODE", "SIGNING_KEY"]) &&
      output.app_secret_inputs["notes"].constants["MODE"] == "test" &&
      contains(output.app_secret_inputs["notes"].generated, "SIGNING_KEY") &&
      aws_secretsmanager_secret.application["notes"].name == "straylight/apps/notes" &&
      one(jsondecode(aws_iam_role_policy.app_secrets["notes"].policy).Statement).Resource == output.app_secret_arns["notes"] &&
      strcontains(output.gateway_configuration["app-proxy.conf"], "acl dst_notes dstdomain -n secretsmanager.us-east-1.amazonaws.com") &&
      strcontains(aws_instance.application["notes"].user_data, "deploy.json") &&
      strcontains(aws_instance.application["notes"].user_data, output.app_secret_arns["notes"]) &&
      length(aws_route_table.private.route) == 0 &&
      length(aws_security_group.application["demo"].egress) == 0
    )
    error_message = "Only the opted-in app should have its own secret and a proxy path to the regional API."
  }
}
