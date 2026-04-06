variable "project_id" {
  description = "The GCP project ID"
  type        = string
}

variable "topics" {
  description = "Map of Pub/Sub topic names to their subscriptions list"
  type = map(object({
    subscriptions = list(string)
  }))
  default = {}
}
