#!/usr/bin/env bash

# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

# Creates or updates everything except the Cloud Run service. Run it from Cloud Shell; it is safe
# to run again, for example after changing SIGNERS below.
#
# Self-contained: every setting is below, so the script acts on exactly what is committed here
# and nothing else (no config file, no gcloud default project). The project, region and name
# are repeated in each script of this directory and must stay the same in all of them.
#
# Secret values are never handled here: add them with googlecloud/set-secret.sh.

set -euo pipefail

readonly PROJECT_ID="obs-plugins-authenticode-2026"
readonly REGION="us-central1"
readonly NAME="cloudsigner"

# Who may sign: one entry per repository, "<repository ID> <workflow path>".
# - The numeric repository ID (gh api repos/<owner>/<name> --jq .id), not the name, so that a
#   renamed or re-created repository of the same name cannot sign.
# - The one workflow file of that repository whose jobs may call the signer, matched against
#   job_workflow_ref, so that a new or other workflow in the repository cannot sign. For a
#   reusable workflow this is the called file, not the caller.
readonly SIGNERS=(
  "358081783 royshil/obs-backgroundremoval/.github/workflows/build-windows.yml"
)

# CEL over the GitHub OIDC token that every signing run must also satisfy: only a run started
# by umireon pushing a tag. actor_id is the numeric ID of who started the run, which a rename
# does not change (gh api users/<login> --jq .id). A re-run keeps the original actor, so
# someone else with write access can re-run such a run, but only on the same commit.
# The token has no claim for who started a re-run (triggering_actor is not in it).
readonly SIGNER_RUN_CONDITION="assertion.event_name == 'push' && assertion.ref.startsWith('refs/tags/') && assertion.actor_id == '1067855'"

# Days after which files in the transfer bucket are deleted.
readonly TRANSFER_TTL_DAYS="1"

# How long a destroyed secret version stays disabled, and restorable, before it is gone.
readonly SECRET_VERSION_DESTROY_TTL="7d"

# Secret Manager secret IDs; googlecloud/set-secret.sh and googlecloud/deploy.sh use the same.
readonly SECRETS=(esigner-username esigner-password esigner-credential-id esigner-totp-secret)

readonly RUNTIME_SA="${NAME}-run@${PROJECT_ID}.iam.gserviceaccount.com"
readonly CALLER_SA="${NAME}-caller@${PROJECT_ID}.iam.gserviceaccount.com"
readonly BUCKET="${PROJECT_ID}-${NAME}-transfer"
readonly REPOSITORY="${REGION}-docker.pkg.dev/${PROJECT_ID}/${NAME}"
readonly POOL_ID="${NAME}-github"
readonly PROVIDER_ID="github"

# Every gcloud call below targets PROJECT_ID, whatever the active gcloud configuration says.
export CLOUDSDK_CORE_PROJECT="$PROJECT_ID"

PROJECT_NUMBER="$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)')"
readonly POOL_NAME="projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/${POOL_ID}"

step() {
  printf '\n==> %s\n' "$*"
}

step "Enabling APIs"
gcloud services enable \
  artifactregistry.googleapis.com \
  iam.googleapis.com \
  iamcredentials.googleapis.com \
  run.googleapis.com \
  secretmanager.googleapis.com \
  storage.googleapis.com \
  sts.googleapis.com

step "Service accounts"
ensure_sa() {
  local id="$1" display="$2"
  if ! gcloud iam service-accounts describe "${id}@${PROJECT_ID}.iam.gserviceaccount.com" >/dev/null 2>&1; then
    gcloud iam service-accounts create "$id" --display-name="$display"
  fi
}
# Identity of the Cloud Run service; the only one that can read the eSigner secrets.
ensure_sa "${NAME}-run" "Cloud Run runtime of ${NAME}"
# Impersonated by signing workflows: may invoke the service and use the transfer bucket.
ensure_sa "${NAME}-caller" "GitHub Actions callers of ${NAME}"

step "Secret Manager secrets (values are added with googlecloud/set-secret.sh)"
# Every version that is not destroyed is billed beyond six per billing account, so
# googlecloud/set-secret.sh destroys the old versions when it adds a new one. With this TTL a
# destroyed version is only disabled for a week, and can be re-enabled, before it is gone.
for secret in "${SECRETS[@]}"; do
  if ! gcloud secrets describe "$secret" >/dev/null 2>&1; then
    gcloud secrets create "$secret" --replication-policy=automatic --version-destroy-ttl="$SECRET_VERSION_DESTROY_TTL"
  else
    gcloud secrets update "$secret" --version-destroy-ttl="$SECRET_VERSION_DESTROY_TTL" >/dev/null
  fi
  gcloud secrets add-iam-policy-binding "$secret" \
    --member="serviceAccount:${RUNTIME_SA}" --role=roles/secretmanager.secretAccessor \
    --condition=None --quiet >/dev/null
done

step "Transfer bucket gs://${BUCKET}"
lifecycle="$(mktemp)"
trap 'rm -f "$lifecycle"' EXIT
cat > "$lifecycle" <<EOF
{"rule": [{"action": {"type": "Delete"}, "condition": {"age": ${TRANSFER_TTL_DAYS}}}]}
EOF
if ! gcloud storage buckets describe "gs://${BUCKET}" >/dev/null 2>&1; then
  gcloud storage buckets create "gs://${BUCKET}" \
    --location="$REGION" \
    --uniform-bucket-level-access \
    --public-access-prevention \
    --soft-delete-duration=0
fi
gcloud storage buckets update "gs://${BUCKET}" --lifecycle-file="$lifecycle"

# The service reads in/ and writes out/. Callers may only create and read in in/ and read from
# out/; they cannot overwrite or delete anything.
gcloud storage buckets add-iam-policy-binding "gs://${BUCKET}" \
  --member="serviceAccount:${RUNTIME_SA}" --role=roles/storage.objectUser \
  --condition=None >/dev/null
gcloud storage buckets add-iam-policy-binding "gs://${BUCKET}" \
  --member="serviceAccount:${CALLER_SA}" --role=roles/storage.objectCreator \
  --condition="title=in-prefix,expression=resource.name.startsWith('projects/_/buckets/${BUCKET}/objects/in/')" >/dev/null
# Before uploading, gcloud storage cp GETs the destination object and, on 404, LISTs with the
# destination name as prefix, to tell an object from a folder. Without read access in in/ both
# fail with 403. A LIST is checked against the bucket, so it is limited by its prefix instead.
# The expression of that condition contains a comma, so "^;^" makes ";" the key separator
# (gcloud topic escaping).
gcloud storage buckets add-iam-policy-binding "gs://${BUCKET}" \
  --member="serviceAccount:${CALLER_SA}" --role=roles/storage.objectViewer \
  --condition="title=in-prefix-read,expression=resource.name.startsWith('projects/_/buckets/${BUCKET}/objects/in/')" >/dev/null
gcloud storage buckets add-iam-policy-binding "gs://${BUCKET}" \
  --member="serviceAccount:${CALLER_SA}" --role=roles/storage.objectViewer \
  --condition="^;^title=in-prefix-list;expression=api.getAttribute('storage.googleapis.com/objectListPrefix', '').startsWith('in/')" >/dev/null
gcloud storage buckets add-iam-policy-binding "gs://${BUCKET}" \
  --member="serviceAccount:${CALLER_SA}" --role=roles/storage.objectViewer \
  --condition="title=out-prefix,expression=resource.name.startsWith('projects/_/buckets/${BUCKET}/objects/out/')" >/dev/null

step "Artifact Registry ${REPOSITORY}"
if ! gcloud artifacts repositories describe "$NAME" --location="$REGION" >/dev/null 2>&1; then
  gcloud artifacts repositories create "$NAME" --repository-format=docker --location="$REGION"
fi
policy="$(mktemp)"
trap 'rm -f "$lifecycle" "$policy"' EXIT
# Images are about 300 MB and storage beyond the free 0.5 GB is billed, so keep only the three
# newest (the running one and two to roll back to; Keep wins over Delete) and delete the rest,
# including untagged leftovers of rebuilds, a week after they were pushed. The image of the
# running revision must stay: Cloud Run pulls it whenever a new instance starts.
cat > "$policy" <<'EOF'
[
  {"name": "keep-recent", "action": {"type": "Keep"}, "mostRecentVersions": {"keepCount": 3}},
  {"name": "delete-old", "action": {"type": "Delete"}, "condition": {"tagState": "any", "olderThan": "7d"}}
]
EOF
gcloud artifacts repositories set-cleanup-policies "$NAME" --location="$REGION" \
  --policy="$policy" --no-dry-run >/dev/null

step "Workload Identity Federation for GitHub Actions"
repository_ids=()
signers_cel=""
for signer in "${SIGNERS[@]}"; do
  read -r id workflow <<<"$signer"
  repository_ids+=("$id")
  signers_cel+="${signers_cel:+ || }(assertion.repository_id == '${id}' && assertion.job_workflow_ref.startsWith('${workflow}@'))"
done
# Checked before any IAM binding: tokens from unlisted repositories, from other workflows or
# from runs not allowed to sign are rejected by STS.
condition="(${signers_cel}) && (${SIGNER_RUN_CONDITION})"
# Every claim that the condition checks is also mapped, as Google's guide for deployment
# pipelines asks; repository_id is what the IAM bindings below match.
mapping="google.subject=assertion.sub,attribute.repository=assertion.repository,attribute.repository_id=assertion.repository_id,attribute.job_workflow_ref=assertion.job_workflow_ref,attribute.event_name=assertion.event_name,attribute.ref=assertion.ref,attribute.actor_id=assertion.actor_id"

if ! gcloud iam workload-identity-pools describe "$POOL_ID" --location=global >/dev/null 2>&1; then
  gcloud iam workload-identity-pools create "$POOL_ID" --location=global \
    --display-name="GitHub Actions (${NAME})"
fi
if gcloud iam workload-identity-pools providers describe "$PROVIDER_ID" \
    --workload-identity-pool="$POOL_ID" --location=global >/dev/null 2>&1; then
  gcloud iam workload-identity-pools providers update-oidc "$PROVIDER_ID" \
    --workload-identity-pool="$POOL_ID" --location=global \
    --issuer-uri="https://token.actions.githubusercontent.com" \
    --attribute-mapping="$mapping" --attribute-condition="$condition"
else
  gcloud iam workload-identity-pools providers create-oidc "$PROVIDER_ID" \
    --workload-identity-pool="$POOL_ID" --location=global \
    --display-name="GitHub Actions OIDC" \
    --issuer-uri="https://token.actions.githubusercontent.com" \
    --attribute-mapping="$mapping" --attribute-condition="$condition"
fi

# Each listed repository may act as the caller service account; repositories removed from the
# list lose that right.
prefix="principalSet://iam.googleapis.com/${POOL_NAME}/attribute.repository_id/"
for id in "${repository_ids[@]}"; do
  gcloud iam service-accounts add-iam-policy-binding "$CALLER_SA" \
    --member="${prefix}${id}" --role=roles/iam.workloadIdentityUser \
    --condition=None --quiet >/dev/null
done
gcloud iam service-accounts get-iam-policy "$CALLER_SA" --format=json \
  | jq -r --arg p "$prefix" '.bindings[]? | select(.role == "roles/iam.workloadIdentityUser") | .members[] | select(startswith($p))' \
  | while read -r member; do
      id="${member#"$prefix"}"
      if ! printf '%s\n' "${repository_ids[@]}" | grep -qxF "$id"; then
        echo "Removing repository ${id}"
        gcloud iam service-accounts remove-iam-policy-binding "$CALLER_SA" \
          --member="$member" --role=roles/iam.workloadIdentityUser --quiet >/dev/null
      fi
    done

step "Done"
echo "Next: add the four secret values with googlecloud/set-secret.sh, then run googlecloud/deploy.sh."
