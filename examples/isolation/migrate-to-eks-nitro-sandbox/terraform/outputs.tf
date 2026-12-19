# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
output "tool_runner_repository_url" {
  description = "ECR repository for the tool-runner image."
  value       = aws_ecr_repository.tool_runner.repository_url
}

output "load_tools_repository_url" {
  description = "ECR repository for the load tools image."
  value       = aws_ecr_repository.load_tools.repository_url
}

output "kata_node_group_name" {
  description = "Managed node group that scripts/migrate.sh deletes. Empty when enable_kata is false."
  value       = one(aws_eks_node_group.kata[*].node_group_name)
}

output "namespace" {
  description = "Namespace of the workload."
  value       = kubernetes_namespace_v1.tool_runner.metadata[0].name
}

output "gvisor_node_group_name" {
  description = "Managed node group that scripts/migrate.sh deletes. Empty when enable_gvisor is false."
  value       = one(aws_eks_node_group.gvisor[*].node_group_name)
}
