#!/usr/bin/env bash

# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

# Builds the image with Docker in Cloud Shell, pushes it to Artifact Registry and deploys the
# Cloud Run service. Run googlecloud/setup.sh and googlecloud/set-secret.sh first.

. "$(dirname "$0")/lib.sh"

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
# One instance with signings serialised: they share one TOTP secret (see TotpWindowGate.java).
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
