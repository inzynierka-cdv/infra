terraform {
  required_version = ">= 1.9"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 8.0"
    }
  }
}

# ---------------------------------------------------------------------------
# Zmienne
# ---------------------------------------------------------------------------

variable "project_id" {
  description = "ID projektu GCP"
  type        = string
}

variable "region" {
  description = "Domyslny region dla zasobow regionalnych"
  type        = string
  default     = "europe-central2"
}

variable "zone" {
  description = "Domyslna strefa dla zasobow strefowych (VM)"
  type        = string
  default     = "europe-central2-a"
}

provider "google" {
  project = var.project_id
  region  = var.region
  zone    = var.zone
}

# ---------------------------------------------------------------------------
# Konfiguracja VM-ek (locals, bo to nie jest wejscie z zewnatrz)
# ---------------------------------------------------------------------------

locals {
  vms = {
    ingest = {
      machine_type = "e2-small"
      disk_size    = 20
      public_ip    = true
    }
    loader = {
      machine_type = "e2-small"
      disk_size    = 20
      public_ip    = false # tylko prywatne IP, wyjscie przez Cloud NAT / PGA
    }
    api = {
      machine_type = "e2-small"
      disk_size    = 20
      public_ip    = true
    }
  }

  # Zakres, z ktorego przychodzi ruch IAP TCP forwarding (SSH przez IAP).
  # Zrodlo: dokumentacja Google Cloud IAP, "Using IAP for TCP forwarding".
  iap_tcp_forwarding_range = "35.235.240.0/20"

  # API, ktore musza byc wlaczone w projekcie
  apis = toset([
    "compute.googleapis.com",        # VM-ki, siec, firewall
    "iam.googleapis.com",            # service accounty
    "iamcredentials.googleapis.com", # podpisywanie signed URL przez IAM (signBlob)
    "storage.googleapis.com",        # bucket
    "pubsub.googleapis.com",         # topic + subskrypcja
    "iap.googleapis.com",            # SSH przez IAP
  ])
}

# ---------------------------------------------------------------------------
# API projektu
# ---------------------------------------------------------------------------

resource "google_project_service" "apis" {
  for_each = local.apis
  service  = each.value

  # nie wylaczaj API przy terraform destroy (moglby to zepsuc inne rzeczy w projekcie)
  disable_on_destroy = false
}

# ---------------------------------------------------------------------------
# Siec
# ---------------------------------------------------------------------------

resource "google_compute_network" "vpc" {
  name                    = "inz-vpc"
  auto_create_subnetworks = false

  depends_on = [google_project_service.apis]
}

resource "google_compute_subnetwork" "main" {
  name                     = "inz-subnet"
  ip_cidr_range            = "10.0.1.0/24"
  region                   = var.region
  network                  = google_compute_network.vpc.id
  private_ip_google_access = true # PGA: dostep do *.googleapis.com bez publicznego IP
}

# Cloud Router jest tu tylko "nosnikiem" konfiguracji Cloud NAT
resource "google_compute_router" "router" {
  name    = "inz-router"
  region  = var.region
  network = google_compute_network.vpc.id
}

resource "google_compute_router_nat" "nat" {
  name   = "inz-nat"
  router = google_compute_router.router.name
  region = google_compute_router.router.region

  # Google sam przydziela publiczne IP dla NAT-a
  nat_ip_allocate_option = "AUTO_ONLY"

  # NAT dla wszystkich subnetow; VM-ki z wlasnym publicznym IP i tak go nie uzywaja
  source_subnetwork_ip_ranges_to_nat = "ALL_SUBNETWORKS_ALL_IP_RANGES"

  log_config {
    enable = true
    filter = "ERRORS_ONLY"
  }
}

# ---------------------------------------------------------------------------
# Firewall (ingress domyslnie zablokowany - ponizej tylko wyjatki)
# ---------------------------------------------------------------------------

# SSH tylko przez IAP, do wszystkich VM-ek
resource "google_compute_firewall" "allow_iap_ssh" {
  name          = "allow-iap-ssh"
  network       = google_compute_network.vpc.id
  direction     = "INGRESS"
  source_ranges = [local.iap_tcp_forwarding_range]
  target_tags   = ["ingest", "loader", "api"]

  allow {
    protocol = "tcp"
    ports    = ["22"]
  }
}

# HTTPS z internetu do ingest
resource "google_compute_firewall" "allow_https_ingest" {
  name          = "allow-https-ingest"
  network       = google_compute_network.vpc.id
  direction     = "INGRESS"
  source_ranges = ["0.0.0.0/0"]
  target_tags   = ["ingest"]

  allow {
    protocol = "tcp"
    ports    = ["443"]
  }
}

# HTTPS z internetu do api
resource "google_compute_firewall" "allow_https_api" {
  name          = "allow-https-api"
  network       = google_compute_network.vpc.id
  direction     = "INGRESS"
  source_ranges = ["0.0.0.0/0"]
  target_tags   = ["api"]

  allow {
    protocol = "tcp"
    ports    = ["443"]
  }
}

# Do loadera wchodzi wylacznie ruch z api (wewnatrz VPC)
resource "google_compute_firewall" "allow_api_to_loader" {
  name        = "allow-api-to-loader"
  network     = google_compute_network.vpc.id
  direction   = "INGRESS"
  source_tags = ["api"]
  target_tags = ["loader"]

  allow {
    protocol = "tcp"
    ports    = ["443"]
  }
}

# ---------------------------------------------------------------------------
# Service accounty (osobne konto dla kazdej VM-ki)
# ---------------------------------------------------------------------------

resource "google_service_account" "vm" {
  for_each = local.vms

  account_id   = "sa-${each.key}"
  display_name = "Service account dla vm-${each.key}"

  depends_on = [google_project_service.apis]
}

# ---------------------------------------------------------------------------
# Storage
# ---------------------------------------------------------------------------

resource "google_storage_bucket" "landing" {
  name     = "${var.project_id}-landing" # nazwa bucketa musi byc unikalna globalnie
  location = var.region

  uniform_bucket_level_access = true       # tylko IAM, bez ACL na obiektach
  public_access_prevention    = "enforced" # bucket nigdy nie bedzie publiczny

  # pozwala na terraform destroy nawet gdy w buckecie sa pliki (wygodne na etapie testow)
  force_destroy = true

  # CORS: przegladarka wysyla plik prosto do GCS (signed URL), z innej domeny niz bucket
  cors {
    origin          = ["*"] # TODO: zawezic do domeny frontendu
    method          = ["PUT"]
    response_header = ["Content-Type"]
    max_age_seconds = 3600
  }

  depends_on = [google_project_service.apis]
}

# Service agent Cloud Storage - konto Google'a, ktore publikuje notyfikacje bucketa
data "google_storage_project_service_account" "gcs" {
  depends_on = [google_project_service.apis]
}

# Bucket -> Pub/Sub: event przy kazdym nowym pliku
resource "google_storage_notification" "landing" {
  bucket         = google_storage_bucket.landing.name
  topic          = google_pubsub_topic.landing.id
  payload_format = "JSON_API_V1"
  event_types    = ["OBJECT_FINALIZE"]

  # service agent musi miec prawo publikowania ZANIM powstanie notyfikacja
  depends_on = [google_pubsub_topic_iam_member.gcs_publisher]
}

# ---------------------------------------------------------------------------
# Pub/Sub
# ---------------------------------------------------------------------------

resource "google_pubsub_topic" "landing" {
  name = "landing"

  depends_on = [google_project_service.apis]
}

resource "google_pubsub_subscription" "loader" {
  name  = "landing-loader"
  topic = google_pubsub_topic.landing.id

  ack_deadline_seconds = 60 # loader ma 60 s na potwierdzenie, inaczej wiadomosc wroci
}

# ---------------------------------------------------------------------------
# IAM (uprawnienia na poziomie zasobow, zawsze wariant _member)
# ---------------------------------------------------------------------------

# ingest: wgrywanie plikow do bucketa
resource "google_storage_bucket_iam_member" "ingest_creator" {
  bucket = google_storage_bucket.landing.name
  role   = "roles/storage.objectCreator"
  member = google_service_account.vm["ingest"].member
}

# loader: czytanie plikow z bucketa
resource "google_storage_bucket_iam_member" "loader_viewer" {
  bucket = google_storage_bucket.landing.name
  role   = "roles/storage.objectViewer"
  member = google_service_account.vm["loader"].member
}

# loader: odbieranie wiadomosci z subskrypcji
resource "google_pubsub_subscription_iam_member" "loader_subscriber" {
  subscription = google_pubsub_subscription.loader.name
  role         = "roles/pubsub.subscriber"
  member       = google_service_account.vm["loader"].member
}

# api: signed URL dziedziczy uprawnienia podpisujacego, wiec api musi moc tworzyc obiekty
resource "google_storage_bucket_iam_member" "api_creator" {
  bucket = google_storage_bucket.landing.name
  role   = "roles/storage.objectCreator"
  member = google_service_account.vm["api"].member
}

# api: podpisywanie signed URL przez IAM (signBlob) w imieniu samego siebie - bez pliku z kluczem
resource "google_service_account_iam_member" "api_token_creator" {
  service_account_id = google_service_account.vm["api"].name
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = google_service_account.vm["api"].member
}

# service agent GCS: publikowanie notyfikacji na topic
resource "google_pubsub_topic_iam_member" "gcs_publisher" {
  topic  = google_pubsub_topic.landing.id
  role   = "roles/pubsub.publisher"
  member = "serviceAccount:${data.google_storage_project_service_account.gcs.email_address}"
}

# ---------------------------------------------------------------------------
# VM-ki
# ---------------------------------------------------------------------------

resource "google_compute_instance" "vm" {
  for_each = local.vms

  name         = "vm-${each.key}"
  machine_type = each.value.machine_type
  tags         = [each.key] # tag = klucz mapy, uzywany przez reguly firewalla

  # zmiana service accounta wymaga zatrzymania VM - pozwalamy Terraformowi to zrobic
  allow_stopping_for_update = true

  service_account {
    email  = google_service_account.vm[each.key].email
    scopes = ["cloud-platform"] # scopes to stary mechanizm - faktyczne uprawnienia daje IAM
  }

  boot_disk {
    initialize_params {
      image = "debian-cloud/debian-12"
      size  = each.value.disk_size
      type  = "pd-balanced"
    }
  }

  network_interface {
    subnetwork = google_compute_subnetwork.main.id

    # publiczne IP tylko dla VM-ek z public_ip = true
    dynamic "access_config" {
      for_each = each.value.public_ip ? [1] : []
      content {}
    }
  }
}

# ---------------------------------------------------------------------------
# Outputy
# ---------------------------------------------------------------------------

output "private_ips" {
  value = {
    for k, vm in google_compute_instance.vm :
    k => vm.network_interface[0].network_ip
  }
}

output "public_ips" {
  value = {
    for k, vm in google_compute_instance.vm :
    k => vm.network_interface[0].access_config[0].nat_ip
    if length(vm.network_interface[0].access_config) > 0
  }
}

output "bucket_name" {
  value = google_storage_bucket.landing.name
}

output "pubsub_subscription" {
  value = google_pubsub_subscription.loader.name
}

output "service_accounts" {
  value = {
    for k, sa in google_service_account.vm :
    k => sa.email
  }
}
