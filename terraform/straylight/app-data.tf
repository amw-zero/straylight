resource "aws_ebs_volume" "application_data" {
  for_each = { for name, app in var.applications : name => app if app.data_volume_size != null }

  availability_zone = aws_subnet.private.availability_zone
  encrypted         = true
  size              = each.value.data_volume_size
  type              = "gp3"

  tags = { Name = "${var.name}-${each.key}-data" }

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_volume_attachment" "application_data" {
  for_each = aws_ebs_volume.application_data

  device_name                    = "/dev/sdf"
  instance_id                    = aws_instance.application[each.key].id
  volume_id                      = each.value.id
  stop_instance_before_detaching = true
}

output "app_data_volume_ids" {
  description = "Persistent application EBS volume IDs."
  value       = { for name, volume in aws_ebs_volume.application_data : name => volume.id }
}
