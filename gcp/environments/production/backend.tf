terraform {
  backend "gcs" {
    bucket = "tfstate-lycanidas-zero"
    prefix = "terraform/production/state"
  }
}
