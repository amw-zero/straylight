variable "aws_region" {
  type    = string
  default = "us-east-1"
}

variable "gateway_permissions_boundary_arn" {
  description = "Gateway role permissions boundary from the bootstrap stack when using scoped deployment access."
  type        = string
  default     = null
}

variable "name" {
  type    = string
  default = "straylight"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{0,30}$", var.name))
    error_message = "Use a short lowercase name with letters, digits, and hyphens."
  }
}

variable "hosted_zone_id" {
  description = "Existing public Route 53 zone for the gateway domain. Omit to provision and test through SSM before setting up DNS."
  type        = string
  default     = null
}

variable "vpn_test_client_cidr" {
  description = "Optional public client IPv4 /32 for testing OpenVPN, including before DNS. When set, only this address may reach the VPN."
  type        = string
  default     = null

  validation {
    condition     = var.vpn_test_client_cidr == null || try(can(cidrnetmask(var.vpn_test_client_cidr)) && endswith(var.vpn_test_client_cidr, "/32"), false)
    error_message = "Provide the test client's IPv4 address with a /32 prefix length."
  }
}

variable "ami_id" {
  description = "Pinned Debian 13 amd64 AMI in this region, with cloud-init, Python 3, and the admin user."
  type        = string
}

variable "gateway_artifact_bucket" {
  description = "Private bootstrap bucket used to distribute the prebuilt gateway binary."
  type        = string
}

variable "gateway_caddy_binary" {
  description = "Path to the Linux amd64 Caddy binary built by ./build-gateway."
  type        = string
  default     = "../../.build/gateway/bin/caddy"

  validation {
    condition     = fileexists(var.gateway_caddy_binary)
    error_message = "Run ./build-gateway before planning or applying the Straylight stack."
  }
}

variable "ssh_public_key" {
  description = "Optional SSH key for application maintenance through the gateway. Deployment uses SSM without SSH."
  type        = string
  default     = null
}

variable "acme_email" {
  type    = string
  default = null

  validation {
    condition     = var.hosted_zone_id == null || try(trimspace(var.acme_email) != "", false)
    error_message = "Set acme_email when enabling the gateway's public DNS."
  }
}

variable "acme_directory" {
  description = "Start with staging; switch to the production directory after certificate checks."
  type        = string
  default     = "https://acme-staging-v02.api.letsencrypt.org/directory"

  validation {
    condition = contains([
      "https://acme-staging-v02.api.letsencrypt.org/directory",
      "https://acme-v02.api.letsencrypt.org/directory"
    ], var.acme_directory)
    error_message = "Select the Let's Encrypt staging or production directory."
  }
}

variable "vpc_cidr" {
  description = "IPv4 /16; public and private /24 subnets are derived from it. Avoid local network overlaps."
  type        = string
  default     = "10.42.0.0/16"

  validation {
    condition     = can(cidrnetmask(var.vpc_cidr)) && endswith(var.vpc_cidr, "/16")
    error_message = "Provide an IPv4 /16."
  }
}

variable "gateway_instance_type" {
  description = "Single-owner gateway; increase if measured memory or VPN throughput requires it."
  type        = string
  default     = "t3.micro"
}

variable "applications" {
  description = "One private instance per app. Custom AMIs/user data must work without internet access. Keys become hostnames under apps.<domain>."
  type = map(object({
    ami_id        = optional(string)
    instance_type = optional(string, "t3.nano")
    port          = optional(number, 3000)
    volume_size   = optional(number, 8)
    user_data     = optional(string)
  }))
  default = { demo = {} }

  validation {
    condition = alltrue([for name, app in var.applications :
      can(regex("^[a-z][a-z0-9-]{0,62}$", name)) && name != "auth" &&
      app.port >= 1 && app.port <= 65535 && app.port != 22 && floor(app.port) == app.port && app.volume_size >= 8
    ])
    error_message = "Use DNS labels other than auth, valid HTTP ports other than 22, and volumes of at least 8 GiB."
  }
}
