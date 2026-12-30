output "topic_arn" {
  description = "ARN of the topic, for alert_sns_topic_arn of the monitoring server."
  value       = aws_sns_topic.alerts.arn
}

output "queue_url" {
  description = "URL of the queue that receives every message of the topic."
  value       = aws_sqs_queue.alerts.id
}
