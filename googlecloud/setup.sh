#!/usr/bin/env bash

# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

# Creates or updates everything except the Cloud Run service. Run it from Cloud Shell; it is safe
# to run again, for example after changing SIGNER_REPOSITORIES in googlecloud/config.env.
#
# Secret values are never handled here: add them with googlecloud/set-secret.sh.

. "$(dirname "$0")/lib.sh"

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
for entry in "${SECRETS[@]}"; do
  secret="${entry#*=}"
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

# The service reads in/ and writes out/. Callers may only create in in/ and read from out/.
gcloud storage buckets add-iam-policy-binding "gs://${BUCKET}" \
  --member="serviceAccount:${RUNTIME_SA}" --role=roles/storage.objectUser >/dev/null
gcloud storage buckets add-iam-policy-binding "gs://${BUCKET}" \
  --member="serviceAccount:${CALLER_SA}" --role=roles/storage.objectCreator \
  --condition="title=in-prefix,expression=resource.name.startsWith('projects/_/buckets/${BUCKET}/objects/in/')" >/dev/null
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
repos_cel=""
for repo in $SIGNER_REPOSITORIES; do
  repos_cel+="${repos_cel:+, }'${repo}'"
done
# Checked before any IAM binding: tokens from outside the organization, from unlisted
# repositories or from refs not allowed to sign are rejected by STS.
condition="assertion.repository_owner_id == '${GITHUB_OWNER_ID}' && assertion.repository in [${repos_cel}] && (${SIGNER_REF_CONDITION})"
mapping="google.subject=assertion.sub,attribute.repository=assertion.repository,attribute.repository_owner=assertion.repository_owner,attribute.ref=assertion.ref,attribute.workflow_ref=assertion.workflow_ref"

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
prefix="principalSet://iam.googleapis.com/${POOL_NAME}/attribute.repository/"
for repo in $SIGNER_REPOSITORIES; do
  gcloud iam service-accounts add-iam-policy-binding "$CALLER_SA" \
    --member="${prefix}${repo}" --role=roles/iam.workloadIdentityUser \
    --condition=None --quiet >/dev/null
done
gcloud iam service-accounts get-iam-policy "$CALLER_SA" --format=json \
  | jq -r --arg p "$prefix" '.bindings[]? | select(.role == "roles/iam.workloadIdentityUser") | .members[] | select(startswith($p))' \
  | while read -r member; do
      repo="${member#"$prefix"}"
      if ! printf '%s\n' $SIGNER_REPOSITORIES | grep -qxF "$repo"; then
        echo "Removing ${repo}"
        gcloud iam service-accounts remove-iam-policy-binding "$CALLER_SA" \
          --member="$member" --role=roles/iam.workloadIdentityUser --quiet >/dev/null
      fi
    done

step "Done"
echo "Next: add the four secret values with googlecloud/set-secret.sh, then run googlecloud/deploy.sh."
