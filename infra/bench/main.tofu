
variable "zone" {
  type    = string
  default = "fr-par-2"
}

variable "gpu_type" {
  type    = string
  default = "L4-1-24G"
}

variable "run_id" {
  type    = string
  default = ""
}

variable "newt_image" {
  type    = string
  default = ""
}

variable "newt_commit" {
  type    = string
  default = ""
}

variable "bench_commit" {
  type    = string
  default = ""
}

variable "triton_image" {
  type    = string
  default = "nvcr.io/nvidia/tritonserver:26.11-py3"
}

variable "triton_old_image" {
  type    = string
  default = "nvcr.io/nvidia/tritonserver:25.10-py3"
}

# Passed as TF_VAR_* so they stay out of `ps`.
variable "newt_image_url" {
  type      = string
  sensitive = true
  default   = ""
}

variable "triton_ort_url" {
  type      = string
  sensitive = true
  default   = ""
}

variable "results_url" {
  type      = string
  sensitive = true
  default   = ""
}

variable "log_url" {
  type      = string
  sensitive = true
  default   = ""
}

locals {
  tags = ["newt-bench"] # the kill switch looks for this tag
  # None of these values contains a single quote.
  env = {
    RUN_ID           = var.run_id
    NEWT_IMAGE       = var.newt_image
    NEWT_IMAGE_URL   = var.newt_image_url
    NEWT_COMMIT      = var.newt_commit
    BENCH_COMMIT     = var.bench_commit
    TRITON_IMAGE     = var.triton_image
    TRITON_OLD_IMAGE = var.triton_old_image
    TRITON_ORT_URL   = var.triton_ort_url
    RESULTS_URL      = var.results_url
    LOG_URL          = var.log_url
    GPU_TYPE         = var.gpu_type
    ZONE             = var.zone
    CLIENT_SH        = base64encode(file("${path.module}/../../bench/client.sh"))
  }
  header = join("\n", concat(["#!/usr/bin/env bash"], [for k, v in local.env : "export ${k}='${v}'"]))
}

resource "scaleway_instance_security_group" "bench" {
  name                    = "newt-bench"
  inbound_default_policy  = "drop"
  outbound_default_policy = "accept"
}

resource "scaleway_instance_server" "gpu" {
  name              = "bench-gpu"
  type              = var.gpu_type
  zone              = var.zone
  image             = "ubuntu_noble_gpu_os_13_nvidia"
  tags              = local.tags
  enable_dynamic_ip = true
  security_group_id = scaleway_instance_security_group.bench.id

  root_volume {
    size_in_gb            = 150
    volume_type           = "sbs_volume"
    delete_on_termination = true
  }

  user_data = {
    cloud-init = "${local.header}\n${file("${path.module}/../../bench/server.sh")}"
  }
}
