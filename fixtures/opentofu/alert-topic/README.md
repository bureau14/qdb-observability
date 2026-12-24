# Fixture: a topic for the alerts

An SNS topic for the monitoring server, and an SQS queue that receives every
message of it, so that a test can read what arrived. The order of all steps
is in the [main README](../../../README.md#test-fixtures).

- **Input**: `terraform.tfvars`, copied from `terraform.tfvars.example`.
  `name` starts the names of both; a random suffix keeps them apart from
  those of another deployment.
- **Output**: `topic_arn`, for `alert_sns_topic_arn` or
  `ServerAlertSnsTopicArn` of the monitoring server, and `queue_url`.
- **Owns**: the topic, the queue, its policy and the subscription. The state
  file stays in this directory. A change of `name` replaces the topic, and
  the server then needs the new ARN.

The queue keeps a message for one day. `wait_for_alert.py` waits for one
alert, prints what it reads and removes it from the queue.
