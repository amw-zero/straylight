data "aws_route53_zone" "main" {
  count        = var.hosted_zone_id == null ? 0 : 1
  zone_id      = var.hosted_zone_id
  private_zone = false

  lifecycle {
    postcondition {
      condition     = !self.private_zone
      error_message = "Use an existing public hosted zone."
    }
  }
}

locals {
  domain           = var.hosted_zone_id == null ? null : trimsuffix(data.aws_route53_zone.main[0].name, ".")
  gateway_iam_path = var.gateway_permissions_boundary_arn == null ? "/" : "/straylight/"
  vpn_enabled      = var.hosted_zone_id != null || var.vpn_test_client_cidr != null
  vpn_endpoint     = var.hosted_zone_id != null ? aws_route53_record.vpn[0].fqdn : (local.vpn_enabled ? aws_eip.gateway.public_ip : null)
  vpn_service_files = {
    for name in ["firewall.nft", "openvpn.conf", "openvpn.service", "secrets.py", "secrets.service"] :
    name => file("${path.module}/../../gateway/${name}")
  }
  https_service_files = {
    for name in ["caddy.service", "authelia.service"] :
    name => file("${path.module}/../../gateway/${name}")
  }
  caddy_sha256 = filesha256(var.gateway_caddy_binary)
  gateway_bootstrap_files = merge(local.vpn_service_files, local.https_service_files, {
    "install.sh" = file("${path.module}/../../gateway/install.sh")
    "caddy-artifact.json" = jsonencode({
      bucket = aws_s3_object.gateway_caddy.bucket
      key    = aws_s3_object.gateway_caddy.key
      region = var.aws_region
      sha256 = local.caddy_sha256
    })
  })
  gateway_files = merge(
    local.vpn_enabled ? merge(
      local.vpn_service_files,
      {
        "settings.json" = jsonencode({
          region      = var.aws_region
          secret_arn  = aws_secretsmanager_secret.gateway.arn
          owner_email = local.domain == null ? null : var.acme_email
        })
      }
    ) : {},
    length(local.https_proxy_apps) == 0 ? {} : {
      "firewall.nft" = replace(local.vpn_service_files["firewall.nft"], "        udp dport 1194 accept", join("\n", [
        "        udp dport 1194 accept",
        "        ip saddr ${aws_subnet.private.cidr_block} tcp dport ${local.https_proxy_port} accept",
      ]))
      "app-proxy.conf" = templatefile("${path.module}/../../gateway/app-proxy.conf.tftpl", {
        address = aws_instance.gateway.private_ip
        port    = local.https_proxy_port
        apps = { for name, app in local.https_proxy_apps : name => {
          address = aws_instance.application[name].private_ip
          hosts = setunion(
            app.https_egress_hosts,
            app.secrets ? ["secretsmanager.${var.aws_region}.amazonaws.com"] : [],
            app.ssm_access ? ["ssm.${var.aws_region}.amazonaws.com", "ssmmessages.${var.aws_region}.amazonaws.com"] : [],
          )
        } }
      })
    },
    var.hosted_zone_id == null ? {} : merge(
      local.https_service_files,
      {
        "dns.service" = file("${path.module}/../../gateway/dns.service")
        "dnsmasq.conf" = templatefile("${path.module}/../../gateway/dnsmasq.conf.tftpl", {
          domain       = local.domain
          applications = keys(var.applications)
        })
        "Caddyfile" = templatefile("${path.module}/../../gateway/Caddyfile.tftpl", {
          domain         = local.domain
          hosted_zone_id = var.hosted_zone_id
          acme_email     = var.acme_email
          acme_directory = var.acme_directory
          applications   = { for name, app in var.applications : name => "${aws_instance.application[name].private_ip}:${app.port}" }
        })
        "authelia.yml" = templatefile("${path.module}/../../gateway/authelia.yml.tftpl", { domain = local.domain })
      }
    )
  )
}

resource "aws_s3_object" "gateway_caddy" {
  bucket                 = var.gateway_artifact_bucket
  key                    = "straylight/artifacts/caddy/${local.caddy_sha256}/caddy"
  source                 = var.gateway_caddy_binary
  source_hash            = local.caddy_sha256
  server_side_encryption = "AES256"
}

resource "aws_key_pair" "admin" {
  count = var.ssh_public_key == null ? 0 : 1

  key_name_prefix = "${var.name}-"
  public_key      = var.ssh_public_key
}

resource "aws_instance" "application" {
  for_each = var.applications

  ami                         = coalesce(each.value.ami_id, var.ami_id)
  instance_type               = each.value.instance_type
  subnet_id                   = aws_subnet.private.id
  associate_public_ip_address = false
  vpc_security_group_ids = concat(
    [aws_security_group.application[each.key].id],
    each.value.container_port == null ? [] : [aws_security_group.app_artifact_client.id],
  )
  key_name             = var.ssh_public_key == null ? null : aws_key_pair.admin[0].key_name
  iam_instance_profile = try(aws_iam_instance_profile.app_pull[each.key].name, null)
  user_data = each.value.container_port != null ? templatefile("${path.module}/../../app/container.sh.tftpl", {
    secret_arn = try(aws_secretsmanager_secret.application[each.key].arn, null)
    secret_schema = base64encode(jsonencode({
      keys      = sort(tolist(each.value.secret_env))
      constants = each.value.secret_constants
      generated = sort(tolist(each.value.secret_generated))
    }))
    bucket         = aws_s3_bucket.app_artifacts.id
    app            = each.key
    region         = var.aws_region
    host_port      = each.value.port
    container_port = each.value.container_port
    ssm_access     = each.value.ssm_access
    data_owner_uid = each.value.data_owner_uid
    data_volume_id = try(aws_ebs_volume.application_data[each.key].id, null)
    origin         = local.domain == null ? null : "https://${each.key}.apps.${local.domain}"
    https_proxy    = contains(keys(local.https_proxy_apps), each.key) ? "http://${aws_instance.gateway.private_ip}:${local.https_proxy_port}" : null
    }) : (
    each.value.user_data != null ? each.value.user_data : (
      each.value.ami_id == null ? templatefile("${path.module}/../../app/demo.sh.tftpl", { port = each.value.port }) : null
    )
  )
  user_data_replace_on_change = true

  metadata_options {
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  root_block_device {
    encrypted             = true
    volume_type           = "gp3"
    volume_size           = each.value.volume_size
    delete_on_termination = false
  }

  volume_tags = var.gateway_permissions_boundary_arn == null ? null : { Project = var.name }

  lifecycle {
    # Keep launch tags and let separately managed data volumes own their tags.
    ignore_changes = [volume_tags]
  }

  tags       = { Name = "${var.name}-${each.key}" }
  depends_on = [aws_route_table_association.private]
}

resource "aws_instance" "gateway" {
  ami                         = var.ami_id
  instance_type               = var.gateway_instance_type
  subnet_id                   = aws_subnet.public.id
  associate_public_ip_address = true
  vpc_security_group_ids      = concat([aws_security_group.gateway.id], aws_security_group.app_https_proxy[*].id)
  key_name                    = var.ssh_public_key == null ? null : aws_key_pair.admin[0].key_name
  iam_instance_profile        = aws_iam_instance_profile.gateway.name
  user_data_base64 = base64gzip(join("\n", concat([
    "#!/bin/bash", "set -euo pipefail", "umask 077", "mkdir -p /opt/straylight", "cd /opt/straylight"
    ], [for name, content in local.gateway_bootstrap_files :
    "base64 -d > '${name}' <<'STRAYLIGHT_FILE'\n${base64encode(content)}\nSTRAYLIGHT_FILE"
  ], ["bash install.sh"])))
  user_data_replace_on_change = true

  metadata_options {
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  root_block_device {
    encrypted             = true
    volume_type           = "gp3"
    volume_size           = 20
    delete_on_termination = false
  }

  volume_tags = var.gateway_permissions_boundary_arn == null ? null : { Project = var.name }

  tags = { Name = "${var.name}-gateway" }

  # User data is bootstrap only. Apply later config changes using the runbook;
  # adding/replacing an app must not replace or reboot the shared gateway.
  lifecycle {
    ignore_changes = [user_data_base64]
  }

  depends_on = [
    aws_route_table_association.public,
    aws_vpc_security_group_egress_rule.web,
    aws_iam_role_policy.dns,
    aws_iam_role_policy.caddy_artifact,
    aws_iam_role_policy.secrets,
    aws_iam_role_policy_attachment.ssm
  ]
}

resource "aws_eip" "gateway" {
  domain   = "vpc"
  instance = aws_instance.gateway.id
}

resource "aws_route53_record" "vpn" {
  count   = var.hosted_zone_id == null ? 0 : 1
  zone_id = var.hosted_zone_id
  name    = "vpn.${local.domain}"
  type    = "A"
  ttl     = 300
  records = [aws_eip.gateway.public_ip]
}

resource "aws_route53_record" "applications" {
  count   = var.hosted_zone_id == null ? 0 : 1
  zone_id = var.hosted_zone_id
  name    = "*.apps.${local.domain}"
  type    = "A"
  ttl     = 300
  records = ["10.8.0.1"]
}

moved {
  from = aws_route53_record.vpn
  to   = aws_route53_record.vpn[0]
}

moved {
  from = aws_route53_record.applications
  to   = aws_route53_record.applications[0]
}
