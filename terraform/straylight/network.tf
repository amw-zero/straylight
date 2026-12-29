data "aws_availability_zones" "available" {
  state = "available"
}

locals {
  https_proxy_port = 3128
  https_proxy_apps = { for name, app in var.applications : name => app if app.secrets || app.ssm_access || length(app.https_egress_hosts) > 0 }
}

resource "aws_vpc" "main" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true
  tags                 = { Name = var.name }

  lifecycle {
    precondition {
      condition     = cidrhost(var.vpc_cidr, 0) != "10.8.0.0"
      error_message = "The VPC must not overlap the VPN subnet 10.8.0.0/24."
    }
  }
}

resource "aws_internet_gateway" "main" {
  vpc_id = aws_vpc.main.id
}

resource "aws_subnet" "public" {
  vpc_id            = aws_vpc.main.id
  cidr_block        = cidrsubnet(var.vpc_cidr, 8, 0)
  availability_zone = data.aws_availability_zones.available.names[0]
  tags              = { Name = "${var.name}-gateway" }
}

resource "aws_subnet" "private" {
  vpc_id            = aws_vpc.main.id
  cidr_block        = cidrsubnet(var.vpc_cidr, 8, 1)
  availability_zone = aws_subnet.public.availability_zone
  tags              = { Name = "${var.name}-applications" }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.main.id
  }
}

resource "aws_route_table_association" "public" {
  subnet_id      = aws_subnet.public.id
  route_table_id = aws_route_table.public.id
}

resource "aws_route_table" "private" {
  vpc_id = aws_vpc.main.id
  route  = []
}

resource "aws_route_table_association" "private" {
  subnet_id      = aws_subnet.private.id
  route_table_id = aws_route_table.private.id
}

resource "aws_security_group" "gateway" {
  name_prefix = "${var.name}-gateway-"
  description = "Only OpenVPN is public."
  vpc_id      = aws_vpc.main.id

  ingress = !local.vpn_enabled ? [] : [{
    protocol         = "udp"
    from_port        = 1194
    to_port          = 1194
    cidr_blocks      = [coalesce(var.vpn_test_client_cidr, "0.0.0.0/0")]
    ipv6_cidr_blocks = []
    prefix_list_ids  = []
    security_groups  = []
    self             = false
    description      = null
  }]
}

# Package downloads, ACME, Route 53, and SSM.
resource "aws_vpc_security_group_egress_rule" "web" {
  for_each = toset(["80", "443"])

  security_group_id = aws_security_group.gateway.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = tonumber(each.value)
  to_port           = tonumber(each.value)
}

resource "aws_security_group" "application" {
  for_each = var.applications

  name_prefix = "${var.name}-${each.key}-"
  description = "Application HTTP and optional administrative SSH from the gateway only."
  vpc_id      = aws_vpc.main.id

  egress = contains(keys(local.https_proxy_apps), each.key) ? [{
    protocol         = "tcp"
    from_port        = local.https_proxy_port
    to_port          = local.https_proxy_port
    security_groups  = [aws_security_group.gateway.id]
    cidr_blocks      = []
    ipv6_cidr_blocks = []
    prefix_list_ids  = []
    self             = false
    description      = "Gateway HTTPS CONNECT proxy."
  }] : []

  dynamic "ingress" {
    for_each = toset(var.ssh_public_key == null ? [each.value.port] : [22, each.value.port])
    content {
      protocol        = "tcp"
      from_port       = ingress.value
      to_port         = ingress.value
      security_groups = [aws_security_group.gateway.id]
    }
  }
}

resource "aws_security_group" "app_https_proxy" {
  count = length(local.https_proxy_apps) == 0 ? 0 : 1

  name_prefix = "${var.name}-app-https-proxy-"
  description = "HTTPS proxy ingress from explicitly enabled applications."
  vpc_id      = aws_vpc.main.id

  ingress {
    protocol        = "tcp"
    from_port       = local.https_proxy_port
    to_port         = local.https_proxy_port
    security_groups = [for name in keys(local.https_proxy_apps) : aws_security_group.application[name].id]
  }

  lifecycle {
    precondition {
      condition     = local.vpn_enabled
      error_message = "Enable the gateway configuration (VPN or public hosted zone) before enabling application HTTPS proxy access."
    }
  }
}

resource "aws_vpc_security_group_egress_rule" "backend_http" {
  for_each = var.applications

  security_group_id            = aws_security_group.gateway.id
  referenced_security_group_id = aws_security_group.application[each.key].id
  ip_protocol                  = "tcp"
  from_port                    = each.value.port
  to_port                      = each.value.port
}

resource "aws_vpc_security_group_egress_rule" "backend_ssh" {
  for_each = var.ssh_public_key == null ? {} : var.applications

  security_group_id            = aws_security_group.gateway.id
  referenced_security_group_id = aws_security_group.application[each.key].id
  ip_protocol                  = "tcp"
  from_port                    = 22
  to_port                      = 22
}
