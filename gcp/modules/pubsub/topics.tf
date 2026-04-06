# Create each Topic from the map
resource "google_pubsub_topic" "topics" {
  for_each = var.topics

  name    = each.key
  project = var.project_id

  # Retain undelivered messages for 7 days before discarding
  message_retention_duration = "604800s"
}

# For each topic, create all of its subscriptions
resource "google_pubsub_subscription" "subscriptions" {
  # Flatten the nested map into a flat map keyed by "topic-name/subscription-name"
  for_each = {
    for pair in flatten([
      for topic_name, topic_config in var.topics : [
        for sub_name in topic_config.subscriptions : {
          key        = "${topic_name}--${sub_name}"
          topic_name = topic_name
          sub_name   = sub_name
        }
      ]
    ]) : pair.key => pair
  }

  name    = each.value.sub_name
  topic   = google_pubsub_topic.topics[each.value.topic_name].id
  project = var.project_id

  # How long to retain unacknowledged messages (max 7 days)
  message_retention_duration = "604800s"

  # How long Pub/Sub will keep a subscription alive with no activity
  expiration_policy {
    ttl = "2678400s" # 31 days
  }

  # How many seconds a subscriber has to acknowledge a message before re-delivery
  ack_deadline_seconds = 20

  # Enable exactly-once delivery (prevents duplicate processing)
  enable_exactly_once_delivery = false
}
