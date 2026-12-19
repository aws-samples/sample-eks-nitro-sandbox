# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# The gVisor node group: a managed node group of one ordinary instance. gVisor (runsc) runs
# in user space and needs no /dev/kvm, so the launch template has no nested virtualization.
#
# The user data (userdata-gvisor.mime) downloads the release tarball named in gvisor_release,
# checks it against the SHA-512 in gvisor.tar.bz2.sha512, installs runsc and
# containerd-shim-runsc-v1, and registers the runsc handler with containerd.
# The log of the install is /var/log/gvisor-install.log on the node.

resource "aws_iam_role" "gvisor_node" {
  count = var.enable_gvisor ? 1 : 0

  name = "${var.cluster_name}-gvisor-node"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = "ec2.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "gvisor_node" {
  for_each = var.enable_gvisor ? toset([
    "AmazonEKSWorkerNodePolicy",
    "AmazonEKS_CNI_Policy",
    "AmazonEC2ContainerRegistryReadOnly",
  ]) : toset([])

  role       = aws_iam_role.gvisor_node[0].name
  policy_arn = "arn:aws:iam::aws:policy/${each.key}"
}

resource "aws_launch_template" "gvisor" {
  count = var.enable_gvisor ? 1 : 0

  name_prefix = "${var.cluster_name}-gvisor-"
  user_data = base64encode(replace(
    replace(file("${path.module}/userdata-gvisor.mime"), "@@GVISOR_RELEASE@@", var.gvisor_release),
    "@@GVISOR_SHA512_LINE@@", trimspace(file("${path.module}/gvisor.tar.bz2.sha512")),
  ))

  block_device_mappings {
    device_name = "/dev/xvda"

    ebs {
      volume_size           = var.gvisor_node_disk_gib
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

resource "aws_eks_node_group" "gvisor" {
  count = var.enable_gvisor ? 1 : 0

  cluster_name    = var.cluster_name
  node_group_name = "gvisor-runsc"
  node_role_arn   = aws_iam_role.gvisor_node[0].arn
  subnet_ids      = local.subnet_ids
  ami_type        = "AL2023_x86_64_STANDARD"
  instance_types  = [coalesce(var.gvisor_instance_type, var.instance_type)]

  scaling_config {
    min_size     = 0
    max_size     = 1
    desired_size = 1
  }

  launch_template {
    id      = aws_launch_template.gvisor[0].id
    version = aws_launch_template.gvisor[0].latest_version
  }

  # The app and the RuntimeClass both select this label.
  labels = { pool = "gvisor" }

  depends_on = [
    aws_iam_role_policy_attachment.gvisor_node,
    data.aws_eks_addon.required,
  ]

  # scripts/migrate.sh deletes this group with the AWS CLI. Run `terraform apply
  # -var enable_gvisor=false` afterwards: the refresh sees the group is gone and removes the
  # rest of the gVisor resources.
  lifecycle {
    ignore_changes = [scaling_config[0].desired_size]
  }
}

# The handler name matches the runtime that the user data registers in containerd. The
# scheduling block keeps gVisor pods on the gVisor node group.
resource "kubernetes_manifest" "gvisor_runtime_class" {
  count = var.enable_gvisor ? 1 : 0

  manifest = {
    apiVersion = "node.k8s.io/v1"
    kind       = "RuntimeClass"
    metadata = {
      name   = "gvisor"
      labels = { project = var.project_tag }
    }
    handler = "runsc"
    scheduling = {
      nodeSelector = { pool = "gvisor" }
    }
  }
}
