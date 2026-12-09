# --- Karpenter: node autoscaling ---------------------------------------------------
# Karpenter launches EC2 instances for pods that can't be scheduled, and removes them when they're empty or
# underused. On-demand only, so there is no interruption queue (see the limits in the docs).

# Node role: what the EC2 instances Karpenter launches may do. Same managed policies as the managed node group.
resource "aws_iam_role" "karpenter_node" {
  name               = "${var.project}-karpenter-node"
  assume_role_policy = data.aws_iam_policy_document.node_trust.json
}

resource "aws_iam_role_policy_attachment" "karpenter_node" {
  for_each   = local.node_policies
  role       = aws_iam_role.karpenter_node.name
  policy_arn = each.value
}

# Lets nodes using this role join the cluster (access entries replace the aws-auth ConfigMap).
resource "aws_eks_access_entry" "karpenter_node" {
  cluster_name  = aws_eks_cluster.main.name
  principal_arn = aws_iam_role.karpenter_node.arn
  type          = "EC2_LINUX"
}
