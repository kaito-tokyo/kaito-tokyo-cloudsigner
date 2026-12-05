<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# kaito-tokyo-cloudsigner

Google Cloud infrastructure for code signing with SSL.com eSigner from GitHub Actions.

- **Authentication**: GitHub Actions OIDC token → Workload Identity Federation → ID token of the caller service account → Cloud Run IAM (`roles/run.invoker`). No long-lived keys.
- **Secrets**: the eSigner username, password, credential ID and TOTP secret live only in Secret Manager, readable only by the Cloud Run runtime service account. Nothing reaches GitHub.
- **Signing**: SSL.com's official [CodeSignTool](https://github.com/SSLcom/CodeSignTool) (v1.3.2, pinned by SHA-256) runs on Cloud Run.
- **File transfer**: files go through a Cloud Storage transfer bucket, which avoids Cloud Run's request size limit (32 MiB). Objects are deleted automatically after one day.

```mermaid
sequenceDiagram
    participant GA as GitHub Actions
    participant STS as GCP STS / IAM Credentials
    participant GCS as Transfer bucket
    participant CR as Cloud Run (cloudsigner)
    participant SM as Secret Manager
    participant SSL as SSL.com eSigner

    GA->>STS: GitHub OIDC token
    STS-->>GA: ID token and access token of the caller SA
    GA->>GCS: Upload in/<request_id>/<file>
    GA->>CR: POST /sign (Bearer ID token)
    SM-->>CR: eSigner credentials (environment variables)
    CR->>GCS: Download the inputs
    CR->>SSL: CodeSignTool scan_code / batch_sign
    CR->>GCS: Store signed files in out/<request_id>/<file>
    CR-->>GA: 200 OK
    GA->>GCS: Download signed files and replace the originals
```

## Layout

| Path | Contents |
| --- | --- |
| `server/` | Java 25 server running on Cloud Run (Maven, the JDK's built-in `HttpServer`). `POST /sign`, `GET /healthz` |
| `Dockerfile` | Builds with Maven and puts the server and CodeSignTool on the Temurin 25 JRE |
| `conf/log4j2.xml` | CodeSignTool logging to standard output instead of `./logs` |
| `conf/sandbox.properties` | CodeSignTool settings for the eSigner sandbox (`--build-arg ESIGNER_ENV=sandbox`) |
| `googlecloud/` | gcloud scripts to run in Cloud Shell (setup, secrets, deployment), and the Cloud Build setup and configuration |
| `action.yml` | Composite action used by the repositories that sign |
| `.github/workflows/java.yml` | Tests only (no deployment): Maven tests, and a build of the image that runs CodeSignTool and starts the server |

### Separation of permissions

| Service account | Used by | Permissions |
| --- | --- | --- |
| `cloudsigner-run` | Cloud Run | Read the eSigner secrets, read and write the transfer bucket |
| `cloudsigner-caller` | The workflows listed in `SIGNERS` | Invoke Cloud Run; create, read and list objects under `in/` and read objects under `out/` in the bucket, but never overwrite or delete them |

Deployment runs from Cloud Shell with the operator's own permissions. No deployment service account or key is created.

The attribute condition of the WIF provider restricts, already at STS, the repository (by numeric ID, not by name, so a renamed or re-created repository cannot sign), the one workflow file of it whose jobs may sign (`job_workflow_ref`), and the run (`SIGNER_RUN_CONDITION`: only a tag push by umireon, checked by numeric user ID). A re-run keeps the original actor, so a collaborator can re-run such a run, but only on the same commit.

## Setup (Cloud Shell)

The operator needs Owner on the project, or equivalent permissions (enabling APIs, IAM, Secret Manager, Cloud Storage, Artifact Registry, Cloud Run, Workload Identity pools).

The same scripts also run on a local Mac or Linux machine. That needs:

- the gcloud CLI, logged in with `gcloud auth login`
- Docker (Docker Desktop or similar). The image is built for `linux/amd64` even on Apple Silicon; the Maven build runs natively, so it stays fast
- jq

The scripts select their embedded `PROJECT_ID` through the `CLOUDSDK_CORE_PROJECT` environment variable, so gcloud's default project is left unchanged. `deploy.sh` does run `gcloud auth configure-docker`, which adds Artifact Registry credentials to `~/.docker/config.json`.

### 1. Clone and configure

Clone this repository in Cloud Shell. For a private repository, authenticate first, for example with `gh auth login`.

```bash
git clone https://github.com/kaito-tokyo/kaito-tokyo-cloudsigner.git && cd kaito-tokyo-cloudsigner
```

There is no separate configuration file: each script carries the settings it uses at its top, committed to the repository and free of secrets. The repositories and workflows allowed to sign (`SIGNERS`) and the rest of the identity and storage settings are in `googlecloud/setup.sh`; the Cloud Run settings (`MALWARE_SCAN`, `ESIGNER_ENV`, `MEMORY`, `REQUEST_TIMEOUT`) are in `googlecloud/deploy.sh`. `PROJECT_ID`, `REGION` and `NAME` are repeated in every script and must match. To change a setting, commit the change so that it is reviewed and recorded, then run the script again.

### 2. Create the resources

```bash
googlecloud/setup.sh
```

Enables the APIs and creates the service accounts, the secrets (still without values), the transfer bucket, Artifact Registry and Workload Identity Federation. It is safe to run any number of times. Run it again after changing `SIGNERS`: repositories removed from the list lose their access.

### 3. Set the secret values

```bash
googlecloud/set-secret.sh
```

Asks for the username, password, credential ID and TOTP secret in turn. Nothing typed is shown on screen or kept in the shell history. To update just one, pass its name, as in `googlecloud/set-secret.sh esigner-password`. The TOTP secret is the Base64 value shown next to the QR code in eSigner's 2FA settings.

### 4. Deploy

```bash
googlecloud/deploy.sh
```

Builds the image with Cloud Shell's Docker, pushes it to Artifact Registry and deploys it to Cloud Run. At the end it prints the values for the signing workflows:

| Variable | Contents |
| --- | --- |
| `CLOUDSIGNER_URL` | URL of the Cloud Run service |
| `GCP_WORKLOAD_IDENTITY_PROVIDER` | Resource name of the WIF provider |
| `CLOUDSIGNER_CALLER_SERVICE_ACCOUNT` | Caller service account |
| `CLOUDSIGNER_BUCKET` | Transfer bucket |

None of them is secret. The values of this deployment are the defaults of the inputs of `action.yml`; after a deployment that changes them (a new project, `NAME` or region), update those defaults.

After updating the code or changing a secret, `git pull` and run `googlecloud/deploy.sh` again. The service refers to the `latest` secret versions, which are read when a new instance starts, so a redeployment picks them up.

## Keeping costs low

When idle it costs almost nothing, and in use it is expected to stay within the free tiers.

| Resource | Setting | Reason |
| --- | --- | --- |
| Cloud Run | Minimum 0 instances, CPU only during requests, maximum 1 instance | Nothing is billed while idle |
| Transfer bucket | Objects deleted after 1 day, no soft delete | Files are not needed once signed. With soft delete, deleted objects are still billed for its retention period |
| Artifact Registry | Keep the 3 most recent images; delete others 7 days after push (untagged ones included) | An image is about 300 MB and the free tier is 0.5 GB. The image of the serving revision is always kept, because new instances need it to start |
| Secret Manager | `set-secret.sh` destroys the old versions when it adds a new value, with a 7-day delay | More than 6 versions that are not destroyed are billed. During the delay a version can be restored with `gcloud secrets versions enable <version> --secret=<secret>` |
| Cloud Build | Default machine type | Occasional builds of a few minutes stay within the free tier |

Vulnerability scanning in Artifact Registry (the Container Scanning API) is billed per image, so it is not enabled.

## Signing workflow

```yaml
jobs:
  sign:
    runs-on: ubuntu-latest
    permissions:
      contents: read
      id-token: write   # Needed for the GitHub OIDC token
    steps:
      - uses: actions/download-artifact@v8
        with:
          name: unsigned
          path: dist
      - uses: kaito-tokyo/kaito-tokyo-cloudsigner@main  # Pin to a commit SHA in production
        with:
          files: |
            dist/app.exe
            dist/app.msi
```

`service-url`, `workload-identity-provider`, `service-account` and `bucket` default to this deployment, so they are needed only to use another one.

Signed files overwrite the originals in place. The job runs on Linux, macOS or Windows (bash) runners.

If `kaito-tokyo-cloudsigner` is private, allow access from repositories in the organization under Settings → Actions → Access.

## API

`POST /sign`

```json
{ "request_id": "1234-1-abcdef", "files": ["dist/app.exe"], "program_name": "My App" }
```

- `program_name` is optional. It is shown in the confirmation dialog when an MSI is run.
- Input: `gs://<bucket>/in/<request_id>/<file>`
- Output: `gs://<bucket>/out/<request_id>/<file>`
- Every file needs its own base name, because `batch_sign` reads one flat folder; `x/app.exe` and `y/app.exe` in one request are rejected.
- On success, `200` with `{"request_id": ..., "signed": ["out/<request_id>/<file>", ...]}`.
- On failure the request stops at the first error, without retrying: `400` for an invalid request, `404` for a missing input, `422` when CodeSignTool fails (with its output, the password and TOTP secret removed), `500` for anything else. Run the workflow again to retry.

### Signing steps

1. Download the files from `in/<request_id>/` into a flat folder of bare file names, which is what `batch_sign` reads.
2. With `MALWARE_SCAN=true` (the default), run `scan_code` on each file, because `batch_sign` itself does not scan. If a file is found to be malware, nothing in the request is signed and the response is `422`.
3. Sign all files with one `batch_sign` and one OTP.
4. Upload the signed files to `out/<request_id>/`.

CodeSignTool runs in a child JVM. It has no library API, reports errors only as text in its output and always exits with status 0, so success is judged from the messages it prints and from the presence of the output files.

To avoid signing twice in the same 30-second TOTP window, the next signing waits until the window in which the previous one ended has passed. Signings are processed one at a time, and Cloud Run runs at most one instance.

### Expected duration

`scan_code` and `batch_sign` each start a JVM, so each takes a few seconds. Signing 100 files with scanning takes a few minutes. The Cloud Run timeout is `REQUEST_TIMEOUT` in `googlecloud/deploy.sh` (900 seconds).

## Testing locally

```bash
cd server && mvn verify
```

CI also builds the image, runs CodeSignTool on its JRE and checks that the server starts; see the `test-image` job in `.github/workflows/java.yml`.

## Sandbox

To try SSL.com's eSigner sandbox (demo accounts), set `ESIGNER_ENV="sandbox"` in `googlecloud/deploy.sh`, deploy, and put the sandbox credentials in Secret Manager. Running it in a project separate from production, or under a different `NAME`, is recommended.
