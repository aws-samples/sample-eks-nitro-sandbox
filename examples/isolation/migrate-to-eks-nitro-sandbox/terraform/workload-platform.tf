# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# What the workload needs from the cluster, and nothing the cluster already has:
#   - an ECR repository for the tool-runner and load tools images,
#   - the namespace and the API token Secret,
#   - an Auto Mode node class and two node pools: "nitro" for the sandboxed pods (phase two)
#     and "loadgen" for the load generator and the echo service.
# The Kata pods run on the managed node group in kata-nodegroup.tf.

# The key policy is the standard one: the account root, which lets the account's IAM policies
# decide who can use the key.
data "aws_caller_identity" "current" {}

resource "aws_kms_key" "ecr" {
  description             = "Encrypts the ECR repositories of the ${var.cluster_name} migration sample"
  enable_key_rotation     = true
  deletion_window_in_days = 7
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "EnableIAMPolicies"
      Effect    = "Allow"
      Principal = { AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root" }
      Action    = "kms:*"
      Resource  = "*"
    }]
  })
}

resource "aws_ecr_repository" "tool_runner" {
  name                 = "${var.cluster_name}/tool-runner"
  image_tag_mutability = "IMMUTABLE"
  force_delete         = true

  image_scanning_configuration {
    scan_on_push = true
  }

  encryption_configuration {
    encryption_type = "KMS"
    kms_key         = aws_kms_key.ecr.arn
  }
}

resource "aws_ecr_repository" "load_tools" {
  name                 = "${var.cluster_name}/load-tools"
  image_tag_mutability = "IMMUTABLE"
  force_delete         = true

  image_scanning_configuration {
    scan_on_push = true
  }

  encryption_configuration {
    encryption_type = "KMS"
    kms_key         = aws_kms_key.ecr.arn
  }
}

resource "kubernetes_namespace_v1" "tool_runner" {
  metadata {
    name = var.namespace
    labels = {
      project   = var.project_tag
      ManagedBy = "migrate-to-eks-nitro-sandbox"
    }
  }
}

# One token for the API. The app, and the load generator that calls it, mount this Secret
# as a file. The token is in the Terraform state, so keep the state private.
resource "random_password" "api_token" {
  length  = 40
  special = false
}

resource "kubernetes_secret_v1" "api_token" {
  metadata {
    name      = "tool-runner-token"
    namespace = kubernetes_namespace_v1.tool_runner.metadata[0].name
    labels    = { ManagedBy = "migrate-to-eks-nitro-sandbox" }
  }

  data = {
    token = random_password.api_token.result
  }
}

resource "kubernetes_manifest" "nodeclass" {
  manifest = {
    apiVersion = "eks.amazonaws.com/v1"
    kind       = "NodeClass"
    metadata = {
      name   = "migration"
      labels = { project = var.project_tag, ManagedBy = "migrate-to-eks-nitro-sandbox" }
    }
    spec = {
      role = local.auto_mode_node_role_name
      # The cluster security group, which EKS tags with the cluster name.
      securityGroupSelectorTerms = [{ tags = { "aws:eks:cluster-name" = var.cluster_name } }]
      subnetSelectorTerms        = [for id in local.subnet_ids : { id = id }]
      advancedNetworking         = { associatePublicIPAddress = var.associate_public_ip }
      ephemeralStorage           = { size = "100Gi" }
      # No custom tags, so the Auto Mode nodes carry no ManagedBy tag. The managed policy
      # AmazonEKSComputePolicy lets the cluster role create launch templates only with the eks:
      # and kubernetes.io/cluster/ tag keys. A NodeClass with a project tag stayed not Ready
      # (CreateLaunchTemplateAuthCheckFailed), and ManagedBy is not one of those keys.
    }
  }
}

# A pool with no pods drains to 0 nodes after a minute, which is how it idles for no cost.
# limits.cpu is one node's vCPUs plus one, so each pool holds at most one node.
# expireAfter is 336h because Auto Mode refuses "Never".
resource "kubernetes_manifest" "nodepool" {
  for_each = toset(["nitro", "loadgen"])

  manifest = {
    apiVersion = "karpenter.sh/v1"
    kind       = "NodePool"
    metadata = {
      name   = each.key
      labels = { project = var.project_tag, ManagedBy = "migrate-to-eks-nitro-sandbox" }
    }
    spec = {
      template = {
        metadata = { labels = { pool = each.key } }
        spec = {
          nodeClassRef = { group = "eks.amazonaws.com", kind = "NodeClass", name = "migration" }
          expireAfter  = "336h"
          requirements = [
            { key = "node.kubernetes.io/instance-type", operator = "In", values = [var.instance_type] },
            { key = "karpenter.sh/capacity-type", operator = "In", values = ["on-demand"] },
            { key = "kubernetes.io/arch", operator = "In", values = ["amd64"] },
          ]
        }
      }
      limits = { cpu = tostring(var.nodepool_cpu_limit) }
      disruption = {
        consolidationPolicy = "WhenEmpty"
        consolidateAfter    = "60s"
      }
    }
  }

  depends_on = [kubernetes_manifest.nodeclass]
}
