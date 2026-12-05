#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

# Checks a built signer image without eSigner credentials or Google Cloud:
#   1. CodeSignTool runs on the image's JRE as the unprivileged user, with the child JVM options
#      of CodeSignTool.java and the replacement log4j configuration (nothing written to ./logs).
#   2. The server starts under tini, answers /healthz, and exits promptly on SIGTERM.
#
# Usage: scripts/smoke-test-image.sh <image>

set -euo pipefail

image="${1:?usage: $0 <image>}"
container="cloudsigner-smoke-$$"
trap 'docker rm -f "$container" >/dev/null 2>&1 || true' EXIT

fail() {
  echo "smoke test failed: $*" >&2
  exit 1
}

echo "== CodeSignTool on the image's JRE"
# Keep these options in step with CodeSignTool.CHILD_JVM_OPTIONS.
# shellcheck disable=SC2016 # expanded inside the container
output="$(docker run --rm --network=none --entrypoint=/bin/sh "$image" -c '
  set -e
  cd "$CODE_SIGN_TOOL_PATH"
  java -XX:TieredStopAtLevel=1 -XX:+UseSerialGC -XX:MaxRAMPercentage=25 \
    -Dlog4j2.configurationFile="$CODE_SIGN_TOOL_PATH/conf/log4j2.xml" \
    -jar jar/code_sign_tool-*.jar --version
  mkdir -p /tmp/smoke && printf "Write-Output 1\r\n" > /tmp/smoke/a.ps1
  # Fails without the network; this checks that the failure is logged to standard output.
  java -XX:TieredStopAtLevel=1 -XX:+UseSerialGC -XX:MaxRAMPercentage=25 \
    -Dlog4j2.configurationFile="$CODE_SIGN_TOOL_PATH/conf/log4j2.xml" \
    -jar jar/code_sign_tool-*.jar hash -access_token=x -credential_id=x -input_dir_path=/tmp/smoke/ </dev/null
  echo "user=$(id -u) java=$(java -XshowSettings:properties -version 2>&1 | sed -n "s/.*java.specification.version = //p")"
  if [ -e logs ]; then echo "logs directory exists"; fi
' 2>&1)" || fail "CodeSignTool did not run: $output"
echo "$output"
grep -Eq '^v[0-9]+\.[0-9]+' <<<"$output" || fail "CodeSignTool printed no version"
grep -q 'ERROR com.ssl.code.signing.tool.commands.HashCommand' <<<"$output" \
  || fail "CodeSignTool errors are not logged to standard output"
grep -q '^user=10001 java=25$' <<<"$output" || fail "unexpected user or Java version"
if grep -q 'logs directory exists' <<<"$output"; then fail "CodeSignTool wrote ./logs"; fi

echo "== Server under tini"
docker run --detach --name="$container" --publish=127.0.0.1::8080 \
  --env=BUCKET=smoke-test \
  --env=ESIGNER_USERNAME=x --env=ESIGNER_PASSWORD=x \
  --env=ESIGNER_CREDENTIAL_ID=x --env=ESIGNER_TOTP_SECRET=x \
  --env=GOOGLE_CLOUD_PROJECT=smoke-test \
  "$image" >/dev/null
port="$(docker port "$container" 8080/tcp | head -n 1 | sed 's/.*://')"

status=""
for _ in $(seq 1 60); do
  status="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${port}/healthz" || true)"
  [[ "$status" == 204 ]] && break
  sleep 1
done
[[ "$status" == 204 ]] || fail "/healthz answered '${status}'; logs: $(docker logs "$container" 2>&1)"

pid1="$(docker exec "$container" cat /proc/1/cmdline | tr '\0' ' ')"
[[ "$pid1" == "/usr/bin/tini -- java "* ]] || fail "PID 1 is not tini: ${pid1}"

started="$(date +%s)"
docker stop --timeout=10 "$container" >/dev/null
elapsed=$(($(date +%s) - started))
exit_code="$(docker inspect --format='{{.State.ExitCode}}' "$container")"
logs="$(docker logs "$container" 2>&1)"
echo "$logs"
grep -q '"message":"shutting down"' <<<"$logs" || fail "the server did not run its shutdown hook"
((elapsed < 10)) || fail "the server took ${elapsed}s to stop"
[[ "$exit_code" == 143 || "$exit_code" == 0 ]] || fail "the server exited with ${exit_code}"

echo "smoke test passed"
