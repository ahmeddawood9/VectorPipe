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

# Any message in the dead-letter queue means a job failed every attempt. One minute with at least one visible
# message raises the alarm; the OK action tells me when the queue has been emptied again.
resource "aws_cloudwatch_metric_alarm" "dlq_not_empty" {
  alarm_name          = "${var.project}-dlq-not-empty"
  alarm_description   = "A job was dead-lettered after ${var.max_receive_count} failed receives."
  namespace           = "AWS/SQS"
  metric_name         = "ApproximateNumberOfMessagesVisible"
  dimensions          = { QueueName = aws_sqs_queue.dlq.name }
  statistic           = "Maximum"
  period              = 60
  evaluation_periods  = 1
  comparison_operator = "GreaterThanThreshold"
  threshold           = 0
  treat_missing_data  = "notBreaching" # SQS stops sending metrics for idle queues; no data means nothing failed
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]
}
