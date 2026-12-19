# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# The Kata node group: a managed node group of one nested-virtualization instance.
#
# Nested virtualization is on EC2 for these families (us-west-2, checked with
# `aws ec2 describe-instance-types --filters Name=processor-info.supported-features,Values=nested-virtualization`):
# c7i, c7i-flex, c8i, c8i-flex, c8id, i7i, i7ie, m7i, m7i-flex, m8i, m8i-flex, m8id, r7i,
# r7iz, r8i, r8i-flex, r8id and x8i. The sample uses m8i.2xlarge (8 vCPU, 32 GiB).

resource "aws_iam_role" "kata_node" {
  count = var.enable_kata ? 1 : 0

  name = "${var.cluster_name}-kata-node"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = "ec2.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "kata_node" {
  for_each = var.enable_kata ? toset([
    "AmazonEKSWorkerNodePolicy",
    "AmazonEKS_CNI_Policy",
    "AmazonEC2ContainerRegistryReadOnly",
  ]) : toset([])

  role       = aws_iam_role.kata_node[0].name
  policy_arn = "arn:aws:iam::aws:policy/${each.key}"
}

# The launch template turns on nested virtualization, so QEMU gets /dev/kvm. QEMU shares the
# container image with the guest through virtio-fs, so containerd keeps its default
# snapshotter and the node needs no user data.
resource "aws_launch_template" "kata" {
  count = var.enable_kata ? 1 : 0

  name_prefix = "${var.cluster_name}-kata-"

  cpu_options {
    nested_virtualization = "enabled"
  }

  block_device_mappings {
    device_name = "/dev/xvda"

    ebs {
      volume_size           = var.kata_node_disk_gib
      volume_type           = "gp3"
      encrypted             = true
      delete_on_termination = true
    }
  }

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  tag_specifications {
    resource_type = "instance"
    tags          = merge(var.extra_tags, { project = var.project_tag, ManagedBy = "migrate-to-eks-nitro-sandbox" })
  }

  tag_specifications {
    resource_type = "volume"
    tags          = merge(var.extra_tags, { project = var.project_tag, ManagedBy = "migrate-to-eks-nitro-sandbox" })
  }
}

resource "aws_eks_node_group" "kata" {
  count = var.enable_kata ? 1 : 0

  cluster_name    = var.cluster_name
  node_group_name = "kata-qemu"
  node_role_arn   = aws_iam_role.kata_node[0].arn
  subnet_ids      = local.subnet_ids
  ami_type        = "AL2023_x86_64_STANDARD"
  instance_types  = [var.instance_type]

  scaling_config {
    min_size     = 0
    max_size     = var.kata_node_count
    desired_size = var.kata_node_count
  }

  launch_template {
    id      = aws_launch_template.kata[0].id
    version = aws_launch_template.kata[0].latest_version
  }

  # The app and the Kata install both select this label.
  labels = { pool = "kata" }

  depends_on = [
    aws_iam_role_policy_attachment.kata_node,
    data.aws_eks_addon.required,
  ]

  # scripts/migrate.sh deletes this group with the AWS CLI. Run `terraform apply
  # -var enable_kata=false` afterwards: the refresh sees the group is gone and removes the
  # rest of the Kata resources.
  lifecycle {
    ignore_changes = [scaling_config[0].desired_size]
  }
}

# kata-deploy installs the Kata runtimes on the nodes with the label pool=kata, and creates
# the kata-qemu RuntimeClass. Only the QEMU shim is on.
resource "helm_release" "kata_deploy" {
  count = var.enable_kata ? 1 : 0

  name       = var.kata_release_name
  namespace  = "kube-system"
  repository = "oci://ghcr.io/kata-containers/kata-deploy-charts"
  chart      = "kata-deploy"
  version    = var.kata_deploy_version
  timeout    = 1200

  values = [file("${path.module}/kata-deploy-values.yaml")]

  depends_on = [aws_eks_node_group.kata]
}
