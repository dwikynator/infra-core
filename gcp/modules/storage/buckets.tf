resource "google_storage_bucket" "buckets" {
  for_each = var.buckets

  # Name: "<project-id>-<bucket-suffix>", e.g. "lycanidas-zero-app-assets"
  name          = "${var.project_prefix}-${each.key}"
  location      = var.region
  project       = var.project_id
  storage_class = each.value.storage_class

  # Destroy the bucket even if it contains objects (safe for dev; remove in real prod)
  force_destroy = true

  # Block all public access — objects are private by default
  public_access_prevention = "enforced"

  uniform_bucket_level_access = true

  versioning {
    enabled = each.value.versioning_enabled
  }

  # Automatically delete objects after N days to control costs
  lifecycle_rule {
    condition {
      age = each.value.lifecycle_age_days
    }
    action {
      type = "Delete"
    }
  }
}
