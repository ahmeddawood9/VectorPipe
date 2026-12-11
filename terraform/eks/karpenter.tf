# --- Karpenter: node autoscaling ---------------------------------------------------
# Karpenter launches EC2 instances for pods that can't be scheduled, and removes them when they're empty or
# underused. On-demand only, so there is no interruption queue (see the limits in the docs).

# Node role: what the EC2 instances Karpenter launches may do. The same policies as Karpenter's own template,
# which pulls from ECR with PullOnly (narrower than the managed node group's ReadOnly).
locals {
  karpenter_node_policies = toset([
    "arn:aws:iam::aws:policy/AmazonEKSWorkerNodePolicy",
    "arn:aws:iam::aws:policy/AmazonEKS_CNI_Policy",
    "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryPullOnly", # pull images, nothing else
    "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore",
  ])
}

resource "aws_iam_role" "karpenter_node" {
  name               = "${var.project}-karpenter-node"
  assume_role_policy = data.aws_iam_policy_document.node_trust.json
}

resource "aws_iam_role_policy_attachment" "karpenter_node" {
  for_each   = local.karpenter_node_policies
  role       = aws_iam_role.karpenter_node.name
  policy_arn = each.value
}

# Lets nodes using this role join the cluster (access entries replace the aws-auth ConfigMap).
resource "aws_eks_access_entry" "karpenter_node" {
  cluster_name  = aws_eks_cluster.main.name
  principal_arn = aws_iam_role.karpenter_node.arn
  type          = "EC2_LINUX"
}

# Controller role: what the Karpenter controller pods may do. The policies are the ones in Karpenter's own
# CloudFormation template at the SAME version as the chart (v1.15.3), converted to templates in
# karpenter-policies/. The interruption-queue policy is left out on purpose: there is no queue (on-demand only).
data "aws_partition" "current" {}
data "aws_caller_identity" "current" {}

locals {
  karpenter_policy_vars = {
    partition     = data.aws_partition.current.partition
    region        = var.region
    account_id    = data.aws_caller_identity.current.account_id
    cluster_name  = aws_eks_cluster.main.name
    node_role_arn = aws_iam_role.karpenter_node.arn
  }
  karpenter_policies = toset(["node-lifecycle", "iam-integration", "eks-integration", "zonal-shift", "resource-discovery"])
}

data "aws_iam_policy_document" "karpenter_trust" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]

    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "karpenter_controller" {
  name               = "${var.project}-karpenter-controller"
  assume_role_policy = data.aws_iam_policy_document.karpenter_trust.json
}

resource "aws_iam_policy" "karpenter_controller" {
  for_each = local.karpenter_policies
  name     = "${var.project}-karpenter-${each.key}"
  policy   = templatefile("${path.module}/karpenter-policies/${each.key}.json.tftpl", local.karpenter_policy_vars)
}

resource "aws_iam_role_policy_attachment" "karpenter_controller" {
  for_each   = local.karpenter_policies
  role       = aws_iam_role.karpenter_controller.name
  policy_arn = aws_iam_policy.karpenter_controller[each.key].arn
}

# Must exist BEFORE the Karpenter pods start (credentials are injected at pod creation).
resource "aws_eks_pod_identity_association" "karpenter" {
  cluster_name    = aws_eks_cluster.main.name
  namespace       = "kube-system"
  service_account = "karpenter" # the name the Karpenter Helm chart creates
  role_arn        = aws_iam_role.karpenter_controller.arn
}

# Karpenter picks the security group for its nodes by this tag. Tagging the EKS-created cluster security group
# gives Karpenter nodes the same group as the managed nodes, so they can reach the API server, the other pods
# and (through the workloads layer's rule, which references this group) the database.
resource "aws_ec2_tag" "cluster_sg_karpenter_discovery" {
  resource_id = aws_eks_cluster.main.vpc_config[0].cluster_security_group_id
  key         = "karpenter.sh/discovery"
  value       = var.project
}
