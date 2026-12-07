# --- KEDA operator: reads the jobs queue depth to scale the worker ---------------
# The ScaledObject's TriggerAuthentication uses podIdentity provider "aws" with identityOwner "keda",
# so the KEDA operator calls SQS with ITS OWN credentials. It only needs to read queue attributes;
# it never sends, receives or deletes messages.

data "aws_sqs_queue" "jobs" {
  name = "${var.project}-jobs" # created by the foundation layer
}

resource "aws_iam_role" "keda" {
  name               = "${var.project}-keda-operator"
  assume_role_policy = data.aws_iam_policy_document.pods_trust.json
}

data "aws_iam_policy_document" "keda" {
  statement {
    sid       = "ReadJobsQueueDepth"
    actions   = ["sqs:GetQueueAttributes"]
    resources = [data.aws_sqs_queue.jobs.arn]
  }
}

resource "aws_iam_role_policy" "keda" {
  name   = "read-jobs-queue-depth"
  role   = aws_iam_role.keda.id
  policy = data.aws_iam_policy_document.keda.json
}

# Must exist BEFORE the KEDA operator pod starts (credentials are injected at pod creation).
resource "aws_eks_pod_identity_association" "keda" {
  cluster_name    = local.cluster_name
  namespace       = "keda"
  service_account = "keda-operator" # the name the KEDA Helm chart creates
  role_arn        = aws_iam_role.keda.arn
}
