#!/usr/bin/env bash

# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

# Adds a new version to the eSigner secrets, reading each value without echoing it, so that it
# reaches neither the screen, the shell history nor any file.
#
#   googlecloud/set-secret.sh                        # asks for all four values
#   googlecloud/set-secret.sh esigner-password ...   # asks only for the named secrets
#
# Self-contained: every setting is below, so the script acts on exactly what is committed here
# and nothing else (no config file, no gcloud default project). The project, region and name
# are repeated in each script of this directory and must stay the same in all of them.

set -euo pipefail

readonly PROJECT_ID="obs-plugins-authenticode-2026"

# Secret Manager secret IDs, created by googlecloud/setup.sh.
readonly SECRETS=(esigner-username esigner-password esigner-credential-id esigner-totp-secret)

# Every gcloud call below targets PROJECT_ID, whatever the active gcloud configuration says.
export CLOUDSDK_CORE_PROJECT="$PROJECT_ID"

all=("${SECRETS[@]}")
targets=("$@")
if [ "${#targets[@]}" -eq 0 ]; then
  targets=("${all[@]}")
fi

for secret in "${targets[@]}"; do
  if ! printf '%s\n' "${all[@]}" | grep -qxF "$secret"; then
    echo "Unknown secret ${secret}; expected one of: ${all[*]}" >&2
    exit 1
  fi
  read -rsp "${secret}: " value
  echo
  if [ -z "$value" ]; then
    echo "Empty value; ${secret} left unchanged." >&2
    continue
  fi
  if [ "$secret" = esigner-totp-secret ] && ! printf '%s' "$value" | base64 -d >/dev/null 2>&1; then
    echo "Warning: the TOTP secret is not valid Base64, which is the form eSigner shows it in." >&2
  fi
  new="$(printf '%s' "$value" | gcloud secrets versions add "$secret" --data-file=- --format='value(name)')"
  unset value
  new="${new##*/}"
  echo "Added version ${new} of ${secret}."

  # Keep only the new version: older ones are billed while they exist. Destruction waits for
  # the secret's destroy TTL (set by googlecloud/setup.sh); until then a version can be restored with
  #   gcloud secrets versions enable <version> --secret=<secret>
  for old in $(gcloud secrets versions list "$secret" --filter='state=enabled' --format='value(name)'); do
    old="${old##*/}"
    if [ "$old" != "$new" ]; then
      gcloud secrets versions destroy "$old" --secret="$secret" --quiet >/dev/null
      echo "Scheduled version ${old} of ${secret} for destruction."
    fi
  done
done

echo "Run googlecloud/deploy.sh to roll out a revision that reads the new values."
