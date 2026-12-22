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
