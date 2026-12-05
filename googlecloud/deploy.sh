#!/usr/bin/env bash

# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

# Builds the image with Docker in Cloud Shell, pushes it to Artifact Registry and deploys the
# Cloud Run service. Run googlecloud/setup.sh and googlecloud/set-secret.sh first.
#
# Self-contained: every setting is below, so the script acts on exactly what is committed here
# and nothing else (no config file, no gcloud default project). The project, region and name
# are repeated in each script of this directory and must stay the same in all of them.

set -euo pipefail

readonly PROJECT_ID="obs-plugins-authenticode-2026"
readonly REGION="us-central1"
readonly NAME="cloudsigner"

# Run scan_code on every file before batch_sign (batch_sign never scans).
# Set to false only if malware scanning is not enabled for the eSigner account.
readonly MALWARE_SCAN="true"

# production, or sandbox for SSL.com's eSigner sandbox (demo credentials).
readonly ESIGNER_ENV="production"

# Files sit in memory twice (input and signed output), plus two JVMs.
readonly MEMORY="2Gi"
readonly REQUEST_TIMEOUT="900"

# Secret Manager secret IDs (created by googlecloud/setup.sh), keyed by the environment variable
# the service reads.
readonly SECRETS=(
  "ESIGNER_USERNAME=esigner-username"
  "ESIGNER_PASSWORD=esigner-password"
  "ESIGNER_CREDENTIAL_ID=esigner-credential-id"
  "ESIGNER_TOTP_SECRET=esigner-totp-secret"
)

# Names of the resources created by googlecloud/setup.sh.
readonly RUNTIME_SA="${NAME}-run@${PROJECT_ID}.iam.gserviceaccount.com"
readonly CALLER_SA="${NAME}-caller@${PROJECT_ID}.iam.gserviceaccount.com"
readonly BUCKET="${PROJECT_ID}-${NAME}-transfer"
readonly REPOSITORY="${REGION}-docker.pkg.dev/${PROJECT_ID}/${NAME}"
readonly POOL_ID="${NAME}-github"
readonly PROVIDER_ID="github"

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly REPO_DIR

# Every gcloud call below targets PROJECT_ID, whatever the active gcloud configuration says.
export CLOUDSDK_CORE_PROJECT="$PROJECT_ID"

PROJECT_NUMBER="$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)')"
readonly PROVIDER_NAME="projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/${POOL_ID}/providers/${PROVIDER_ID}"

step() {
  printf '\n==> %s\n' "$*"
}

step "Checking that every secret has a value"
for entry in "${SECRETS[@]}"; do
  secret="${entry#*=}"
  if [ -z "$(gcloud secrets versions list "$secret" --filter=state=enabled --limit=1 --format='value(name)')" ]; then
    echo "Secret ${secret} has no enabled version: run googlecloud/set-secret.sh ${secret}" >&2
    exit 1
  fi
done

revision="$(git -C "$REPO_DIR" rev-parse --short HEAD 2>/dev/null || echo nogit)"
if [ -n "$(git -C "$REPO_DIR" status --porcelain 2>/dev/null)" ]; then
  revision+="-dirty"
fi
image="${REPOSITORY}/cloudsigner:$(date -u +%Y%m%d-%H%M%S)-${revision}"

step "Building ${image}"
gcloud auth configure-docker "${REGION}-docker.pkg.dev" --quiet >/dev/null
DOCKER_BUILDKIT=1 docker build --platform=linux/amd64 --build-arg ESIGNER_ENV="$ESIGNER_ENV" -t "$image" "$REPO_DIR"
docker push "$image"

secrets=""
for entry in "${SECRETS[@]}"; do
  secrets+="${secrets:+,}${entry%%=*}=${entry#*=}:latest"
done

step "Deploying Cloud Run service ${NAME}"
# One instance with signings serialised: they share one TOTP secret (see Signer.java).
gcloud run deploy "$NAME" \
  --region="$REGION" \
  --image="$image" \
  --service-account="$RUNTIME_SA" \
  --no-allow-unauthenticated \
  --ingress=all \
  --execution-environment=gen2 \
  --cpu=1 \
  --memory="$MEMORY" \
  --cpu-boost \
  --timeout="$REQUEST_TIMEOUT" \
  --concurrency=4 \
  --min-instances=0 \
  --max-instances=1 \
  --set-env-vars="BUCKET=${BUCKET},MALWARE_SCAN=${MALWARE_SCAN}" \
  --set-secrets="$secrets" \
  --startup-probe="httpGet.path=/healthz,periodSeconds=2,failureThreshold=30"

gcloud run services add-iam-policy-binding "$NAME" --region="$REGION" \
  --member="serviceAccount:${CALLER_SA}" --role=roles/run.invoker >/dev/null

url="$(gcloud run services describe "$NAME" --region="$REGION" --format='value(status.url)')"

step "Done. Set these as variables (organization or repository) for the signing workflows:"
cat <<EOF
CLOUDSIGNER_URL=${url}
GCP_WORKLOAD_IDENTITY_PROVIDER=${PROVIDER_NAME}
CLOUDSIGNER_CALLER_SERVICE_ACCOUNT=${CALLER_SA}
CLOUDSIGNER_BUCKET=${BUCKET}
EOF
