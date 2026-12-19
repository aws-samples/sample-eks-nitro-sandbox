# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
variable "cluster_name" {
  type        = string
  description = "Name of the existing EKS Auto Mode cluster. This sample does not create a cluster."
}

variable "region" {
  type        = string
  default     = "us-west-2"
  description = "AWS Region of the cluster."
}

variable "project_tag" {
  type        = string
  default     = "nitro-migration-blog"
  description = "Value of the project tag on every AWS resource this sample creates."
}

variable "extra_tags" {
  type        = map(string)
  default     = { "auto-delete" = "no" }
  description = "Tags added to every AWS resource this sample creates, through the provider default tags and the node launch templates. Replace the map to use your own tags, or set it to {} for none. The project and ManagedBy tags are fixed and win over a key of the same name."
}

variable "instance_type" {
  type        = string
  default     = "m8i.2xlarge"
  description = "Instance type for the Kata node group, the Nitro sandbox pool and the load generator pool. One type everywhere, so the two phases differ in runtime and not in hardware. It must support nested virtualization (the Kata node group needs /dev/kvm) and be a Nitro sandbox capable type."

  validation {
    condition     = can(regex("^(c|m|r)[78]i(-flex|d)?\\.", var.instance_type))
    error_message = "Use an Intel 7th or 8th generation c, m or r type. These support nested virtualization."
  }
}

variable "subnet_ids" {
  type        = list(string)
  default     = null
  description = "Subnets for the Kata node group. Null means the subnets of the cluster. Nodes need a route to ECR and the container registries the cluster pulls from, so use public subnets if the VPC has no NAT gateway."
}

variable "kata_node_count" {
  type        = number
  default     = 1
  description = "Size of the Kata node group. The sample runs on one node, so the neighbour pods and the app share it."
}

variable "kata_node_disk_gib" {
  type        = number
  default     = 150
  description = "Root volume size of a Kata node, in GiB."
}

variable "kata_deploy_version" {
  type        = string
  default     = "4.4.0"
  description = "Version of the kata-deploy Helm chart."
}

variable "kata_release_name" {
  type        = string
  default     = "kata-deploy"
  description = "Helm release name for kata-deploy. The release goes to the kube-system namespace, so pick a free name if the cluster has one already."
}

variable "namespace" {
  type        = string
  default     = "tool-runner"
  description = "Namespace for the app, the neighbour pods and the load generator."
}

variable "nodepool_cpu_limit" {
  type        = number
  default     = 9
  description = "CPU limit of each Auto Mode node pool: the vCPUs of one node plus one, so a pool holds at most one node."
}

variable "enable_kata" {
  type        = bool
  default     = true
  description = "Create the Kata node group, its IAM role and launch template, and install kata-deploy. Set false after scripts/migrate.sh has deleted the node group, to remove the rest."
}

variable "associate_public_ip" {
  type        = bool
  default     = false
  description = "Give the Auto Mode nodes a public IP address. Set true only when the subnets are public and the VPC has no NAT gateway. Nothing accepts inbound traffic from the internet either way."
}

variable "install_ebs_csi_addons" {
  type        = bool
  default     = true
  description = "Install the eks-pod-identity-agent and aws-ebs-csi-driver add-ons, and the IAM role of the driver, for the Kata and gVisor node groups. Set false when the cluster has both add-ons already: the sample then uses them as they are and never changes or removes them."
}

variable "pod_identity_agent_version" {
  type        = string
  default     = "v1.4.1-eksbuild.3"
  description = "Version of the eks-pod-identity-agent add-on that the sample installs. Used only when install_ebs_csi_addons is true."
}

variable "ebs_csi_driver_version" {
  type        = string
  default     = "v1.69.0-eksbuild.1"
  description = "Version of the aws-ebs-csi-driver add-on that the sample installs. Used only when install_ebs_csi_addons is true."
}
