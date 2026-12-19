# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# The existing cluster. This sample reads it and adds to it. It never creates or changes the
# cluster itself.

data "aws_eks_cluster" "this" {
  name = var.cluster_name
}

# A mixed cluster needs the VPC CNI, kube-proxy and CoreDNS add-ons, because Auto Mode runs
# them only on its own nodes. Without CoreDNS, pods on the managed node groups resolve no names.
# These reads fail, with the add-on name in the error, if one is missing.
data "aws_eks_addon" "required" {
  for_each = toset(["vpc-cni", "kube-proxy", "coredns"])

  cluster_name = var.cluster_name
  addon_name   = each.key
}

locals {
  auto_mode_node_role_name = element(split("/", data.aws_eks_cluster.this.compute_config[0].node_role_arn), 1)
  subnet_ids               = coalesce(var.subnet_ids, data.aws_eks_cluster.this.vpc_config[0].subnet_ids)
}

check "auto_mode_enabled" {
  assert {
    condition     = data.aws_eks_cluster.this.compute_config[0].enabled
    error_message = "EKS Auto Mode is off on ${var.cluster_name}. The Nitro sandbox phase needs an Auto Mode cluster."
  }
}
