output "gateway_instance_id" {
  value = aws_instance.gateway.id
}

output "vpn_endpoint" {
  value = one(aws_route53_record.vpn[*].fqdn)
}

output "gateway_public_ip" {
  value = aws_eip.gateway.public_ip
}

output "applications" {
  value = { for name, instance in aws_instance.application : name => {
    instance_id = instance.id
    private_ip  = instance.private_ip
    url         = local.domain == null ? null : "https://${name}.apps.${local.domain}"
    volume_id   = instance.root_block_device[0].volume_id
  } }
}

output "gateway_volume_id" {
  value = aws_instance.gateway.root_block_device[0].volume_id
}

output "caddyfile" {
  description = "Current routes. Install and reload on the gateway after application/config changes."
  value       = lookup(local.gateway_files, "Caddyfile", null)
}

output "deployment" {
  value = {
    instance_id  = aws_instance.gateway.id
    region       = var.aws_region
    vpn_endpoint = one(aws_route53_record.vpn[*].fqdn)
    auth_url     = local.domain == null ? null : "https://auth.apps.${local.domain}"
    secret_arn   = aws_secretsmanager_secret.gateway.arn
  }
}

output "gateway_configuration" {
  description = "Public configuration installed by ./deploy. Contains no credentials or build installer."
  value       = local.gateway_files
}
