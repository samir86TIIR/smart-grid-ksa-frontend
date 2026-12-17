#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Deploy Saudi Smart Grid Digital Twin UI to GCP Cloud Run via Artifact Registry
#
# Usage:
#   GCP_PROJECT_ID=my-project ./scripts/deploy-cloud-run.sh
#   GCP_PROJECT_ID=my-project VITE_API_BASE_URL=https://api.example.com ./scripts/deploy-cloud-run.sh --cloud-build
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
FRONTEND_DIR="${REPO_ROOT}/frontend"

GCP_PROJECT_ID="${GCP_PROJECT_ID:-$(gcloud config get-value project 2>/dev/null || true)}"
GCP_REGION="${GCP_REGION:-europe-west1}"
AR_REPOSITORY="${AR_REPOSITORY:-smart-grid-ui}"
SERVICE_NAME="${SERVICE_NAME:-saudi-smart-grid-ui}"
IMAGE_NAME="${IMAGE_NAME:-saudi-smart-grid-ui}"
IMAGE_TAG="${IMAGE_TAG:-$(git -C "${REPO_ROOT}" rev-parse --short HEAD 2>/dev/null || date +%Y%m%d%H%M%S)}"
VITE_BASE_PATH="${VITE_BASE_PATH:-/}"
VITE_API_BASE_URL="${VITE_API_BASE_URL:-}"
USE_CLOUD_BUILD=false

for arg in "$@"; do
  case "${arg}" in
    --cloud-build)
      USE_CLOUD_BUILD=true
      ;;
    -h|--help)
      echo "Usage: GCP_PROJECT_ID=<id> $0 [--cloud-build]"
      echo ""
      echo "Environment variables:"
      echo "  GCP_PROJECT_ID     GCP project ID (defaults to active gcloud project)"
      echo "  GCP_REGION         GCP region (default: europe-west1)"
      echo "  AR_REPOSITORY      Artifact Registry repository name (default: smart-grid-ui)"
      echo "  SERVICE_NAME       Cloud Run service name (default: saudi-smart-grid-ui)"
      echo "  IMAGE_TAG          Container tag (default: git short SHA or timestamp)"
      echo "  VITE_API_BASE_URL  Optional FastAPI backend URL (default: empty / Demo Replay Mode)"
      echo ""
      echo "Flags:"
      echo "  --cloud-build      Build remotely with Google Cloud Build instead of local Docker"
      exit 0
      ;;
    *)
      echo "Unknown option: ${arg}" >&2
      exit 1
      ;;
  esac
done

if [[ -z "${GCP_PROJECT_ID}" ]]; then
  echo "Error: GCP_PROJECT_ID is not set and no active gcloud project is configured." >&2
  echo "Run: gcloud config set project YOUR_PROJECT_ID" >&2
  exit 1
fi

IMAGE_URI="${GCP_REGION}-docker.pkg.dev/${GCP_PROJECT_ID}/${AR_REPOSITORY}/${IMAGE_NAME}:${IMAGE_TAG}"
IMAGE_LATEST="${GCP_REGION}-docker.pkg.dev/${GCP_PROJECT_ID}/${AR_REPOSITORY}/${IMAGE_NAME}:latest"

echo "==> Project:  ${GCP_PROJECT_ID}"
echo "==> Region:   ${GCP_REGION}"
echo "==> Image:    ${IMAGE_URI}"
echo "==> Service:  ${SERVICE_NAME}"

echo "==> Enabling required GCP APIs..."
APIS=("run.googleapis.com" "artifactregistry.googleapis.com")
if [[ "${USE_CLOUD_BUILD}" == true ]]; then
  APIS+=("cloudbuild.googleapis.com")
fi
gcloud services enable "${APIS[@]}" --project="${GCP_PROJECT_ID}"

echo "==> Ensuring Artifact Registry repository '${AR_REPOSITORY}' exists..."
if ! gcloud artifacts repositories describe "${AR_REPOSITORY}" \
  --location="${GCP_REGION}" \
  --project="${GCP_PROJECT_ID}" >/dev/null 2>&1; then
  gcloud artifacts repositories create "${AR_REPOSITORY}" \
    --repository-format=docker \
    --location="${GCP_REGION}" \
    --description="Saudi Smart Grid Digital Twin frontend images" \
    --project="${GCP_PROJECT_ID}"
fi

if [[ "${USE_CLOUD_BUILD}" == true ]]; then
  echo "==> Building and pushing image with Google Cloud Build..."
  TMP_CLOUDBUILD="$(mktemp)"
  trap 'rm -f "${TMP_CLOUDBUILD}"' EXIT
  cat > "${TMP_CLOUDBUILD}" <<EOF
steps:
  - name: "gcr.io/cloud-builders/docker"
    args:
      - "build"
      - "--platform=linux/amd64"
      - "--build-arg"
      - "VITE_BASE_PATH=${VITE_BASE_PATH}"
      - "--build-arg"
      - "VITE_API_BASE_URL=${VITE_API_BASE_URL}"
      - "-t"
      - "${IMAGE_URI}"
      - "-t"
      - "${IMAGE_LATEST}"
      - "."
images:
  - "${IMAGE_URI}"
  - "${IMAGE_LATEST}"
EOF
  gcloud builds submit "${FRONTEND_DIR}" \
    --project="${GCP_PROJECT_ID}" \
    --region="${GCP_REGION}" \
    --config="${TMP_CLOUDBUILD}"
else
  echo "==> Configuring Docker authentication for Artifact Registry..."
  gcloud auth configure-docker "${GCP_REGION}-docker.pkg.dev" --quiet

  echo "==> Building linux/amd64 container image locally..."
  docker build \
    --platform linux/amd64 \
    --build-arg "VITE_BASE_PATH=${VITE_BASE_PATH}" \
    --build-arg "VITE_API_BASE_URL=${VITE_API_BASE_URL}" \
    -t "${IMAGE_URI}" \
    -t "${IMAGE_LATEST}" \
    "${FRONTEND_DIR}"

  echo "==> Pushing image to Artifact Registry..."
  docker push "${IMAGE_URI}"
  docker push "${IMAGE_LATEST}"
fi

echo "==> Deploying to Cloud Run..."
gcloud run deploy "${SERVICE_NAME}" \
  --project="${GCP_PROJECT_ID}" \
  --region="${GCP_REGION}" \
  --image="${IMAGE_URI}" \
  --platform=managed \
  --allow-unauthenticated \
  --port=8080 \
  --cpu=1 \
  --memory=256Mi \
  --min-instances=0 \
  --max-instances=5 \
  --concurrency=80 \
  --cpu-throttling

SERVICE_URL="$(gcloud run services describe "${SERVICE_NAME}" \
  --project="${GCP_PROJECT_ID}" \
  --region="${GCP_REGION}" \
  --format='value(status.url)')"

echo ""
echo "==> Deployment complete!"
echo "    URL:     ${SERVICE_URL}"
echo "    Health:  ${SERVICE_URL}/healthz"
