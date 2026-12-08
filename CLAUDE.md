# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

Terraform (>= 1.9, `hashicorp/google ~> 8.0`) for a GCP data-ingestion system (engineering thesis project). Everything lives in a single `main.tf` plus `vm-startup.sh`. Code comments are in Polish without diacritics; keep that style when editing.

## Commands

```bash
gcloud auth application-default login   # credentials for the google provider
terraform init
terraform fmt && terraform validate
terraform plan  -var project_id=<id> -var repository_id=<repo>   # or via an untracked *.tfvars
terraform apply -var project_id=<id> -var repository_id=<repo>
```

Required variables: `project_id`, `repository_id`. Optional: `deploy_repo_url` (empty = VMs skip cloning the deploy repo and starting containers), `region` / `zone` (default `europe-central2[-a]`). State is local (no remote backend); `*.tfvars` and `*.tfstate` are gitignored.

## Architecture

Data flow: files land in the GCS `<project_id>-landing` bucket under `landing/<source>/<date>/` (written by `ingest`, or by a browser through a **signed URL** issued by `api`) → an `OBJECT_FINALIZE` notification goes to the Pub/Sub topic `landing` → the `loader` VM pulls from the subscription `landing-loader` (60 s ack deadline) and reads the object; bad files are copied to `quarantine/`.

**This repo is the source of truth for resource names** (topic, subscription, bucket, `config.env` keys). App repos (`loader-api`, `ingest-module`) adapt to it, never the other way round.

- **VMs are driven by `local.vms`** (`ingest`, `loader`, `api`). Each map key becomes the VM name (`vm-<key>`), its network tag, its service account (`sa-<key>`), and, if `public_ip = true`, a static IP. Adding a VM means adding an entry there, then wiring up firewall `target_tags` and IAM by hand.
- **Network:** one custom VPC/subnet with Private Google Access, plus Cloud NAT for egress. MVP simplification: every VM (including `loader`) has a public IP, and a single rule `allow-mvp` opens tcp 22/80/443/8080 from anywhere to all VMs. Rules are tightened incrementally later (see `TODO.md`); don't add narrow rules unless asked.
- **IAM:** a separate service account per VM, with least-privilege `_member` bindings on resources (never `_binding`; project-level only where no resource-level role exists, e.g. `sa-github`'s IAP/OS Login roles). `api` signs URLs through IAM `signBlob` on itself (`serviceAccountTokenCreator`), so there are no key files. The GCS service agent needs `pubsub.publisher` before the bucket notification is created (explicit `depends_on`).
- **Every resource `depends_on` `google_project_service.apis`** so the APIs are enabled first. Keep doing this for new resources.
- **SSH:** OS Login + IAP (`gcloud compute ssh vm-<name> --tunnel-through-iap`).
- **CI/CD:** GitHub Actions authenticate through Workload Identity Federation (pool `github`, limited to the `inzynierka-cdv` org) as `sa-github`, which can push to Artifact Registry and SSH through IAP with sudo. Outputs `wif_provider`, `ci_service_account`, `registry_url` feed the GitHub org variables `GCP_WIF_PROVIDER`, `GCP_CI_SA`, `GCP_REGISTRY` (plus `GCP_PROJECT_ID`, `GCP_ZONE`).

### VM bootstrap / deployment split

`vm-startup.sh` is a Terraform `templatefile`, so `${...}` is filled in by Terraform and bash variables must be written as `$NAME` without braces. It is set as `startup-script` metadata (not `metadata_startup_script`), so edits update in place without recreating the VM. It runs on **every boot** and must stay idempotent.

These files are owned by different systems:
- `/etc/app/config.env` (`VM_NAME`, `PROJECT_ID`, `BUCKET_NAME`, `SUBSCRIPTION`, `REGISTRY`, `PUBLIC_HOST`) is owned by Terraform and rewritten on every boot.
- `/etc/app/secrets.env` (`POSTGRES_PASSWORD`, `INGEST_API_TOKEN`, `JWT_SECRET`): each key is generated once (missing keys are appended on boot) and never overwritten. It is lost if the VM disk is recreated (MVP; target: Secret Manager).
- `/etc/app/tags.env` (image tags) is owned by CI through `deploy.sh` in the separate deploy repo. The startup script only `touch`es it and must never overwrite it.
- The deploy repo is cloned to `/opt/deploy`, with one `<vm_name>/compose.yaml` per VM (`ingest`, `loader`, and `api`, which runs nginx + `frontend` + `api` + Postgres, with `/api/` proxied to the backend). On boot the startup script runs `deploy.sh` without arguments, which restarts services with the tags already in `tags.env`. CI runs `deploy.sh <service> <git-sha>`; `deploy.sh` never does `git pull` — the deploy repo's own workflow pulls config changes.

Images are pulled from Artifact Registry (`registry_url` output: `<region>-docker.pkg.dev/<project>/<repo>/<app>:<git-sha>`). The `nip_io_hosts` output gives the `<ip-with-dashes>.nip.io` hostnames used for nginx and the Let's Encrypt certificates.
