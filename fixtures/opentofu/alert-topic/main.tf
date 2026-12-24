# A test fixture: an SNS topic for the alerts of the monitoring server, and an
# SQS queue subscribed to it so that a test can read what arrived.

locals {
  tags = merge(var.tags, { Name = var.name })
}

resource "aws_sns_topic" "alerts" {
  name = var.name
  tags = local.tags
}

resource "aws_sqs_queue" "alerts" {
  name                      = var.name
  message_retention_seconds = 86400
  tags                      = local.tags
}

data "aws_iam_policy_document" "queue" {
  statement {
    sid       = "AllowTopicToSend"
    actions   = ["sqs:SendMessage"]
    resources = [aws_sqs_queue.alerts.arn]

    principals {
      type        = "Service"
      identifiers = ["sns.amazonaws.com"]
    }

    condition {
      test     = "ArnEquals"
      variable = "aws:SourceArn"
      values   = [aws_sns_topic.alerts.arn]
    }
  }
}

resource "aws_sqs_queue_policy" "alerts" {
  queue_url = aws_sqs_queue.alerts.id
  policy    = data.aws_iam_policy_document.queue.json
}

resource "aws_sns_topic_subscription" "queue" {
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "sqs"
  endpoint  = aws_sqs_queue.alerts.arn

  depends_on = [aws_sqs_queue_policy.alerts]
}
