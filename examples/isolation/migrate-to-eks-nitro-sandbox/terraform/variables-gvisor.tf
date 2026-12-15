# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
variable "enable_gvisor" {
  type        = bool
  default     = true
  description = "Create the gVisor node group, its IAM role and launch template, and the gvisor RuntimeClass. Set false after scripts/migrate.sh has deleted the node group, to remove the rest."
}

variable "gvisor_instance_type" {
  type        = string
  default     = null
  description = "Instance type for the gVisor node group. Null means instance_type, so every runtime runs on the same hardware. gVisor needs no nested virtualization, so any x86_64 type works."
}

variable "gvisor_node_disk_gib" {
  type        = number
  default     = 100
  description = "Root volume size of a gVisor node, in GiB."
}

variable "gvisor_release" {
  type        = string
  default     = "20261207.4"
  description = "gVisor release that the gVisor nodes install, as it appears in the download path (storage.googleapis.com/gvisor/releases/release/<release>/x86_64)."
}

variable "gvisor_sha512" {
  type        = string
  default     = "acef18193eb7922ce0b3eb04c8b958779a34eec4f198ad00e16774930c80ce9ddd999fa3e2f34bbe8323c51c9688a98ba063baa835b75e95ec56e7f6302332c9"
  description = "SHA-512 of gvisor.tar.bz2 for x86_64 in the release above. Change it with gvisor_release."

  validation {
    condition     = can(regex("^[0-9a-f]{128}$", var.gvisor_sha512))
    error_message = "gvisor_sha512 must be 128 lowercase hex characters."
  }
}
