output "bucket_names" {
  description = "Map of bucket key to full bucket name"
  value       = { for k, v in google_storage_bucket.buckets : k => v.name }
}

output "bucket_urls" {
  description = "Map of bucket key to gs:// URL"
  value       = { for k, v in google_storage_bucket.buckets : k => "gs://${v.name}" }
}
