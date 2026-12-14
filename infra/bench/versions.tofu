terraform {
  required_version = ">= 1.8"

  required_providers {
    scaleway = {
      source  = "registry.opentofu.org/scaleway/scaleway"
      version = "2.94.1"
    }
  }

  encryption {
    key_provider "pbkdf2" "passphrase" {
      passphrase = var.state_passphrase
    }
    method "aes_gcm" "main" {
      keys = key_provider.pbkdf2.passphrase
    }
    state {
      method   = method.aes_gcm.main
      enforced = true
    }
    plan {
      method   = method.aes_gcm.main
      enforced = true
    }
  }
}

provider "scaleway" {}

variable "state_passphrase" {
  type      = string
  sensitive = true
}
