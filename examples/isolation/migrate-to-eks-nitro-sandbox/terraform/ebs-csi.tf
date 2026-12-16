# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0

# The EBS CSI driver add-on for the managed node groups (Kata and gVisor). The Auto Mode driver
# runs only on Auto Mode nodes, so a managed node cannot mount an EBS PVC without this add-on.
# The controller gets its AWS permissions through EKS Pod Identity.

locals {
  ebs_csi_enabled = var.install_ebs_csi_addons && (var.enable_kata || var.enable_gvisor)
}

resource "aws_iam_role" "ebs_csi" {
  count = local.ebs_csi_enabled ? 1 : 0
  name  = "${var.cluster_name}-ebs-csi"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = ["sts:AssumeRole", "sts:TagSession"]
      Principal = { Service = "pods.eks.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "ebs_csi" {
  count      = local.ebs_csi_enabled ? 1 : 0
  role       = aws_iam_role.ebs_csi[0].name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
}

# The two add-ons are shared installs, and Terraform has no way to test that they are absent. If
# the cluster has them already, set install_ebs_csi_addons=false: the sample then uses them as
# they are and creates no role. If it has them and the variable stays true, the apply fails. The
# README, Prerequisites, has the check to run first.
resource "aws_eks_addon" "pod_identity_agent" {
  count         = local.ebs_csi_enabled ? 1 : 0
  cluster_name  = var.cluster_name
  addon_name    = "eks-pod-identity-agent"
  addon_version = var.pod_identity_agent_version
}

resource "aws_eks_addon" "ebs_csi" {
  count         = local.ebs_csi_enabled ? 1 : 0
  cluster_name  = var.cluster_name
  addon_name    = "aws-ebs-csi-driver"
  addon_version = var.ebs_csi_driver_version

  pod_identity_association {
    role_arn        = aws_iam_role.ebs_csi[0].arn
    service_account = "ebs-csi-controller-sa"
  }

  depends_on = [aws_eks_addon.pod_identity_agent, aws_iam_role_policy_attachment.ebs_csi]
}
