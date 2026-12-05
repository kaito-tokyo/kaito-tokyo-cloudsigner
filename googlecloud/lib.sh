# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

# Sourced by the other scripts: loads googlecloud/config.env and derives resource names.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"

# shellcheck source=config.env
. "$SCRIPT_DIR/config.env"

: "${PROJECT_ID:?}" "${REGION:?}" "${NAME:?}" "${GITHUB_OWNER_ID:?}" "${SIGNER_REPOSITORIES:?}"
: "${SIGNER_REF_CONDITION:?}" "${MALWARE_SCAN:?}" "${ESIGNER_ENV:?}" "${MEMORY:?}" "${REQUEST_TIMEOUT:?}"
: "${TRANSFER_TTL_DAYS:?}"

case " $SIGNER_REPOSITORIES " in
  *" kaito-tokyo/your-app "*)
    echo "SIGNER_REPOSITORIES in googlecloud/config.env still lists the placeholder kaito-tokyo/your-app." >&2
    exit 1
    ;;
esac

export CLOUDSDK_CORE_PROJECT="$PROJECT_ID"

PROJECT_NUMBER="$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)')"
RUNTIME_SA="${NAME}-run@${PROJECT_ID}.iam.gserviceaccount.com"
CALLER_SA="${NAME}-caller@${PROJECT_ID}.iam.gserviceaccount.com"
BUCKET="${PROJECT_ID}-${NAME}-transfer"
REPOSITORY="${REGION}-docker.pkg.dev/${PROJECT_ID}/${NAME}"
POOL_ID="${NAME}-github"
PROVIDER_ID="github"
POOL_NAME="projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/${POOL_ID}"
PROVIDER_NAME="${POOL_NAME}/providers/${PROVIDER_ID}"

# How long a destroyed secret version stays disabled, and restorable, before it is gone.
SECRET_VERSION_DESTROY_TTL="7d"

# Secret Manager secret IDs, keyed by the environment variable the service reads.
SECRETS=(
  "ESIGNER_USERNAME=esigner-username"
  "ESIGNER_PASSWORD=esigner-password"
  "ESIGNER_CREDENTIAL_ID=esigner-credential-id"
  "ESIGNER_TOTP_SECRET=esigner-totp-secret"
)

step() {
  printf '\n==> %s\n' "$*"
}
