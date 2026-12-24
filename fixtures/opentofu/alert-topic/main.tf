# A test fixture: an SNS topic for the alerts of the monitoring server, and an
# SQS queue subscribed to it so that a test can read what arrived.

locals {
  tags = merge(var.tags, { Name = var.name })
}

# Both names get a random suffix. SNS and SQS answer a create call for a name
# that exists with the existing topic or queue, so with fixed names two
# deployments in one account would share them, and the destroy of one would
# take them from the other.

resource "aws_sns_topic" "alerts" {
  name_prefix = "${var.name}-"
  tags        = local.tags
}

resource "aws_sqs_queue" "alerts" {
  name_prefix               = "${var.name}-"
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
