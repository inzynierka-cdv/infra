# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository. `AGENTS.md` is a 1:1 copy of `CLAUDE.md`; always change both together.

## What this is

Terraform (>= 1.9, `hashicorp/google ~> 8.0`) for a GCP data-ingestion system (engineering thesis project). Everything lives in a single `main.tf` plus `vm-startup.sh`. Code comments are in Polish without diacritics; keep that style when editing. `TODO.md` holds the prioritized road to production (P0/P1/P2); check it before proposing infra work.

Don't run `terraform` (or other commands that touch the cloud) unless the user explicitly asks.

Before `plan`/`apply`, make sure the checked-out code matches what is applied: an `apply` from an older branch destroys resources that are missing from it. This repo has no CI: merging to `main` applies nothing.

The landing bucket has `force_destroy = true`, so `terraform destroy`, or any change that replaces the bucket, deletes all landed files.

## Commands

```bash
gcloud auth application-default login   # credentials for the google provider
terraform init
terraform fmt && terraform validate
terraform plan                          # values come from the untracked terraform.tfvars
terraform apply
```

Required variables: `project_id`, `repository_id`. Optional: `deploy_repo_url` (empty = VMs skip cloning the deploy repo and starting containers), `google_client_id` (OAuth client ID written to `config.env` as `GOOGLE_CLIENT_ID` for `backend-api`; public, not a secret; empty = Google login off), `region` / `zone` (default `europe-central2[-a]`). State is local (no remote backend yet, `TODO.md` P0 task 1); `*.tfvars` and `*.tfstate` are gitignored. **Only one machine may run Terraform** until the state moves to GCS; the state was copied by hand to the current machine.

After `apply` changes `vm-startup.sh` (e.g. a new `config.env` key), running VMs pick it up only on reboot or with `sudo google_metadata_script_runner startup` on the VM.

## Related repos (org `inzynierka-cdv`)

| Repo | What | Runs on |
|---|---|---|
| `infra` (this) | Terraform: network, VMs, bucket, Pub/Sub, Scheduler, IAM, WIF, Artifact Registry | — |
| `deploy` | `deploy.sh`, one `compose.yaml` per VM, shared CI workflow `build-deploy.yml` | cloned to `/opt/deploy` on every VM |
| `ingest-module` | pulls calls from public APIs/portals, writes raw files to `landing/` | `vm-ingest` |
| `loader-api` | Pub/Sub subscriber → bronze/silver/gold in Postgres, `GET /offers`, LLM extraction | `vm-loader` |
| `backend-api` | FastAPI for the web app (users, companies, matching), reads calls from loader-api | `vm-api` |
| `frontend-app` | Next.js web app, served behind nginx on `vm-api` | `vm-api` |

## Architecture

Logs: the compose files in `deploy` use Docker's `gcplogs` driver, so every container's stdout goes to Cloud Logging under the VM's service account (`roles/logging.logWriter`). Without the Logging API and that role **no container starts**, so apply this repo before the matching `deploy` change.

Data flow: files land in the GCS `<project_id>-landing` bucket under `landing/<source>/<date>/` (written by `ingest`, or, as planned, by a browser through a **signed URL** issued by `api`: the IAM and CORS are ready, but `backend-api` and `frontend-app` have no upload code yet) → an `OBJECT_FINALIZE` notification goes to the Pub/Sub topic `landing` → the `loader` VM pulls from the subscription `landing-loader` (60 s ack deadline, no retry policy / DLQ yet) and reads the object; bad files are copied to `quarantine/`. The web app reads processed calls through `vm-api` → `http://vm-loader:8080/offers`.

Scheduled work and AI:
- Cloud Scheduler uses `local.ingest_commands` and `local.loader_commands`. Six pull jobs send `{"cmd":"pull","source":"..."}` to `ingest-commands`, read only by sa-ingest. For the two-stage cutover see SCHEDULER.md. Stable job keys identify resources, while each value supplies cmd and schedule. Five refreshes per cycle follow the listings, each of two page pulls, the documents and the extraction. Keep both UTC schedules aligned here. The subscription loader-commands has a 600 s ack deadline, 60–600 s retry backoff and 6 h retention.
- **Vertex AI:** `aiplatform.googleapis.com` is enabled and `sa-loader` has `roles/aiplatform.user` on the project (Gemini publisher models have no resource-level IAM). The loader authenticates through the VM's service account (ADC), with no key file. Model and region are set in `loader-api` (`app/config.py`), and `EXTRACT_ENABLED` in `deploy/loader/compose.yaml` (now `"true"`, so every scheduled `extract_calls` can cost money).
- **`control/` prefix:** after each `refresh_marts`, the loader publishes `control/call_page_targets.json` and `control/call_document_targets.json` (`roles/storage.objectUser`; a file is rewritten only when its list changes) and `ingest` reads them (`objectViewer`). Both bindings carry an IAM condition limited to `control/`, so `landing/` stays append-only.

**This repo is the source of truth for resource names** (topic, subscription, bucket, `config.env` keys). App repos (`loader-api`, `ingest-module`) adapt to it, never the other way round.

- **VMs are driven by `local.vms`** (`ingest`, `loader`, `api`). Each map key becomes the VM name (`vm-<key>`), its network tag, its service account (`sa-<key>`), and, if `public_ip = true`, a static IP. Adding a VM means adding an entry there, then wiring up IAM by hand (and firewall `target_tags` once the rules are narrowed; `allow-mvp` covers every VM), plus `<name>/compose.yaml` and the VM matrix in `deploy-config.yml` in the `deploy` repo.
- **Network:** one custom VPC/subnet with Private Google Access, plus Cloud NAT for egress. MVP simplification: every VM (including `loader`) has a public IP, and a single rule `allow-mvp` opens tcp 22/80/443/8080 from anywhere to all VMs. `allow-pg-api-to-loader` opens tcp 5432 only from tag `api` to tag `loader` (pgAdmin on `vm-api` reads the loader database over the VPC); `source_tags` match internal traffic only, so 5432 stays closed to the internet. Rules are tightened incrementally later (see `TODO.md`); don't add narrow rules unless asked. `local.iap_tcp_forwarding_range` is unused until then.
- **IAM:** a separate service account per VM, with least-privilege `_member` bindings on resources (never `_binding`; project-level only where no resource-level role exists, e.g. `sa-github`'s IAP/OS Login roles, `sa-loader`'s `aiplatform.user`, `roles/logging.logWriter` for every `sa-<vm>`). `api` signs URLs through IAM `signBlob` on itself (`serviceAccountTokenCreator`), so there are no key files. The GCS service agent needs `pubsub.publisher` before the bucket notification is created (explicit `depends_on`).
- **Resources that reference no other managed resource (or need a different API than the one they reference, like the Scheduler job) have an explicit `depends_on = [google_project_service.apis]`** so the APIs are enabled first; the rest inherit the order through their references. Keep doing this for new resources.
- **SSH:** OS Login + IAP (`gcloud compute ssh vm-<name> --tunnel-through-iap`).
- **CI/CD:** GitHub Actions authenticate through Workload Identity Federation (pool `github`, limited to the `inzynierka-cdv` org) as `sa-github`, which can push to Artifact Registry and SSH through IAP with sudo. Outputs `wif_provider`, `ci_service_account`, `registry_url` feed the GitHub org variables `GCP_WIF_PROVIDER`, `GCP_CI_SA`, `GCP_REGISTRY` (plus `GCP_PROJECT_ID`, `GCP_ZONE`).

### VM bootstrap / deployment split

`vm-startup.sh` is a Terraform `templatefile`, so `${...}` is filled in by Terraform and bash variables must be written as `$NAME` without braces. It is set as `startup-script` metadata (not `metadata_startup_script`), so edits update in place without recreating the VM. It runs on **every boot** and must stay idempotent.

These files are owned by different systems:
- `/etc/app/config.env` (`VM_NAME`, `PROJECT_ID`, `BUCKET_NAME`, `SUBSCRIPTION`, `COMMANDS_SUBSCRIPTION`, `INGEST_COMMANDS_SUBSCRIPTION` (nonempty only on vm-ingest), `REGISTRY`, `PUBLIC_HOST`, `GOOGLE_CLIENT_ID`) is owned by Terraform and rewritten on every boot. Every VM gets the same keys; compose files pick what they need.
- `/etc/app/secrets.env` (`POSTGRES_PASSWORD`, `INGEST_API_TOKEN`, `JWT_SECRET`): each key is generated once (missing keys are appended on boot) and never overwritten. It is lost if the VM disk is recreated (MVP; target: Secret Manager). Exception: keys shared between VMs come from Secret Manager (`local.shared_secrets`: `pgadmin-password` → `PGADMIN_PASSWORD` on `api`, `pg-reader-password` → `PG_READER_PASSWORD` on `api` and `loader`). Terraform draws them (`random_password`), the startup script overwrites them on every boot, and a VM without access just skips them. The secret name maps to the key by upper-casing and swapping `-` for `_`. Read one with `gcloud secrets versions access latest --secret=<name>`.
- `/etc/app/tags.env` (image tags) is owned by CI through `deploy.sh` in the separate deploy repo. The startup script only `touch`es it and must never overwrite it.
- The deploy repo is cloned to `/opt/deploy`, with one `<vm_name>/compose.yaml` per VM (`ingest`, `loader`, and `api`, which runs nginx + `frontend` + `api` + Postgres, with `/api/` proxied to the backend). On boot the startup script runs `deploy.sh` without arguments, which restarts services with the tags already in `tags.env`. CI runs `deploy.sh <service> <git-sha>`; `deploy.sh` never does `git pull` — the deploy repo's own workflow (`deploy-config.yml`) pulls config changes, and so does the startup script on boot.

Images are pulled from Artifact Registry (`registry_url` output: `<region>-docker.pkg.dev/<project>/<repo>/<app>:<git-sha>`). The `nip_io_hosts` output gives the `<ip-with-dashes>.nip.io` hostnames used for nginx and the Let's Encrypt certificates.

Data on the VMs (Postgres volumes on `vm-loader` and `vm-api`, ingest SQLite, certificates, `secrets.env`) lives on the boot disk with no backups yet, so recreating a VM loses it (`TODO.md` P0 task 2).
