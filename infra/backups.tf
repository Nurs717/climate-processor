# Backups of the data that exists only on the VM: the SQLite history, the list of approved users and the
# broker certificates. The VM fills the bucket every night (deploy/gcp/scripts/backup.sh); Terraform only
# describes the bucket and who may use it.
#
# us-central1 keeps the bucket inside the Cloud Storage Free Tier (5 GB-months of regional storage).
resource "google_storage_bucket" "backups" {
  name     = "${var.project_id}-climate-backups"
  location = var.region

  storage_class               = "STANDARD"
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"

  # The nightly database copies are kept for 30 days. The certificates under certs/ have no rule: they are tiny
  # and the newest one must never expire.
  lifecycle_rule {
    condition {
      age            = 30
      matches_prefix = ["db/"]
    }
    action {
      type = "Delete"
    }
  }

  lifecycle {
    prevent_destroy = true
  }

  depends_on = [google_project_service.enabled]
}

# The VM may add and read backups but never delete or overwrite them, so a compromised VM cannot wipe them.
# Every copy has its own name (the UTC time), so the script never needs to overwrite anything.
resource "google_storage_bucket_iam_member" "vm_backup_creator" {
  bucket = google_storage_bucket.backups.name
  role   = "roles/storage.objectCreator"
  member = local.vm_member
}

resource "google_storage_bucket_iam_member" "vm_backup_viewer" {
  bucket = google_storage_bucket.backups.name
  role   = "roles/storage.objectViewer"
  member = local.vm_member
}
