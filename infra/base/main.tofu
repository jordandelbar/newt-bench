
variable "project_id" {
  type = string
}

variable "kill_switch_secret_key" {
  type      = string
  sensitive = true
}

variable "zone" {
  type    = string
  default = "fr-par-2"
}

variable "max_age_minutes" {
  type    = number
  default = 120
}

variable "kill_switch_live" {
  description = "When false, the kill switch only logs what it would delete."
  type        = bool
  default     = true
}

resource "scaleway_object_bucket" "bench" {
  name = "newt-bench-${substr(var.project_id, 0, 8)}"

  lifecycle_rule {
    id      = "images"
    prefix  = "images/"
    enabled = true
    expiration {
      days = 3
    }
  }
}

resource "scaleway_job_definition" "kill_switch" {
  name                   = "kill-switch"
  cpu_limit              = 140
  memory_limit           = 256
  local_storage_capacity = 1000
  image_uri              = "docker.io/library/python:3.12-alpine@sha256:bc21b0346f531d55bcf3759f1f03df668fa0f0ba6bb1f5fa50f395f9dd680ea7"
  startup_command        = ["python", "-c", file("${path.module}/kill_switch.py")]
  timeout                = "5m"

  # The key sits in the job's environment, visible to anyone with console access to the
  # account. Move it to Secret Manager if that ever includes someone else.
  env = {
    ZONE            = var.zone
    PROJECT_ID      = var.project_id
    TAG             = "newt-bench"
    MAX_AGE_MINUTES = tostring(var.max_age_minutes)
    LIVE            = tostring(var.kill_switch_live)
    SCW_SECRET_KEY  = var.kill_switch_secret_key
  }

  cron {
    schedule = "*/10 * * * *"
    timezone = "Europe/Paris"
  }
}

output "bucket" {
  value = scaleway_object_bucket.bench.name
}

output "kill_switch_id" {
  value = scaleway_job_definition.kill_switch.id
}
