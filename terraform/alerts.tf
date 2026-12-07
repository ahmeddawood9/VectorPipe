# --- Alerting: a dead-lettered job emails me ----------------------------------------
# Permanent like the rest of the foundation, and costs cents a month. Not encrypted with a KMS key on purpose:
# CloudWatch can't publish to a topic encrypted with the AWS-managed SNS key.

resource "aws_sns_topic" "alerts" {
  name = "${var.project}-alerts"
}

# Stays "pending confirmation" until the link in AWS's email is clicked; until then nothing is delivered.
resource "aws_sns_topic_subscription" "alerts_email" {
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email
}
