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
  description = "gVisor release that the gVisor nodes install, as it appears in the download path (storage.googleapis.com/gvisor/releases/release/<release>/x86_64). Change it together with terraform/gvisor.tar.bz2.sha512, which holds the SHA-512 of the x86_64 tarball of that release."
}
