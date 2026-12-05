#!/usr/bin/env bash

# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

# Prepares Cloud Build to build the signer image straight from the public GitHub repository, so
# that an image is always built from a commit that is on GitHub: nothing is uploaded from the
# machine running the deploy, and uncommitted or unpushed changes cannot end up in an image.
# Safe to run again.
#
# Self-contained: every setting is below, so the script acts on exactly what is committed here
# and nothing else (no config file, no gcloud default project).
#
# Creates:
#   - the Cloud Build API
#   - service account cloudsigner-build, used by the builds instead of Cloud Build's default
#     account, whose permissions vary by project age and organization policy
#
# The build account may only push to the cloudsigner Artifact Registry repository and write
# build logs. It cannot deploy and cannot read the eSigner secrets.
#
# Requires the Artifact Registry repository (created by googlecloud/setup.sh).
# Whoever submits builds needs iam.serviceAccountUser on the build account (Owner has it).

set -euo pipefail

readonly PROJECT_ID="obs-plugins-authenticode-2026"
readonly REGION="us-central1"
# Source of every build. Public, so Cloud Build fetches it without any connection or token.
readonly GITHUB_REPOSITORY_URL="https://github.com/kaito-tokyo/kaito-tokyo-cloudsigner"
# Artifact Registry repository (Docker images), not the GitHub repository.
readonly ARTIFACT_REPOSITORY="cloudsigner"
readonly BUILD_SA_ID="cloudsigner-build"
readonly BUILD_SA="${BUILD_SA_ID}@${PROJECT_ID}.iam.gserviceaccount.com"

# Every gcloud call below targets PROJECT_ID, whatever the active gcloud configuration says.
export CLOUDSDK_CORE_PROJECT="$PROJECT_ID"

step() {
  printf '\n==> %s\n' "$*"
}

step "Target: project ${PROJECT_ID}, region ${REGION}, as $(gcloud config get-value account 2>/dev/null)"
if ! gcloud projects describe "$PROJECT_ID" --format='value(projectId)' >/dev/null; then
  echo "Cannot access project ${PROJECT_ID}: check the project ID and gcloud auth login." >&2
  exit 1
fi

step "Enabling the Cloud Build API"
gcloud services enable cloudbuild.googleapis.com

if ! gcloud artifacts repositories describe "$ARTIFACT_REPOSITORY" --location="$REGION" >/dev/null 2>&1; then
  echo "Artifact Registry repository ${ARTIFACT_REPOSITORY} not found in ${REGION}: run googlecloud/setup.sh first." >&2
  exit 1
fi

step "Build service account ${BUILD_SA}"
if ! gcloud iam service-accounts describe "$BUILD_SA" >/dev/null 2>&1; then
  gcloud iam service-accounts create "$BUILD_SA_ID" --display-name="Cloud Build of cloudsigner"
fi

step "Permissions of the build service account"
# Push the image to this repository only.
gcloud artifacts repositories add-iam-policy-binding "$ARTIFACT_REPOSITORY" --location="$REGION" \
  --member="serviceAccount:${BUILD_SA}" --role=roles/artifactregistry.writer >/dev/null
# Write build logs to Cloud Logging (builds use logging: CLOUD_LOGGING_ONLY).
gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${BUILD_SA}" --role=roles/logging.logWriter \
  --condition=None >/dev/null

step "Done"
cat <<EOF
Submit builds of a pushed commit with:
  gcloud builds submit ${GITHUB_REPOSITORY_URL} \\
    --git-source-revision=<commit SHA> \\
    --config=googlecloud/cloudbuild.yaml \\
    --substitutions=_GIT_SHA=<the same commit SHA> \\
    --project=${PROJECT_ID} \\
    --region=${REGION} \\
    --service-account=projects/${PROJECT_ID}/serviceAccounts/${BUILD_SA}
EOF
