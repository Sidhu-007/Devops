#!/usr/bin/env bash
set -euo pipefail

echo "=============================================================="
echo " STEP 0: AUTO-FETCH PROJECT, CLUSTER, ZONE & REGION"
echo "=============================================================="

# 1. Auto-fetch PROJECT_ID
PROJECT_ID="${DEVSHELL_PROJECT_ID:-$(gcloud config get-value project 2>/dev/null || true)}"
if [[ -z "$PROJECT_ID" || "$PROJECT_ID" == "(unset)" ]]; then
  echo "ERROR: Could not detect PROJECT_ID. Run: gcloud config set project <PROJECT_ID>"
  exit 1
fi

# 2. Auto-fetch GKE Cluster Name, Zone, and Region
CLUSTER_INFO="$(gcloud container clusters list --project="$PROJECT_ID" --format='value(name,location)' 2>/dev/null | grep -w "valkyrie-dev" || true)"
if [[ -z "$CLUSTER_INFO" ]]; then
  CLUSTER_INFO="$(gcloud container clusters list --project="$PROJECT_ID" --format='value(name,location)' 2>/dev/null | head -n 1 || true)"
fi

if [[ -z "$CLUSTER_INFO" ]]; then
  echo "ERROR: No GKE cluster found in project $PROJECT_ID."
  exit 1
fi

CLUSTER="$(echo "$CLUSTER_INFO" | awk '{print $1}')"
LOCATION="$(echo "$CLUSTER_INFO" | awk '{print $2}')"

# Determine if location is a zone (e.g., us-east1-c) or region (e.g., us-east1)
if [[ "$LOCATION" =~ ^[a-z]+-[a-z]+[0-9]+-[a-z]$ ]]; then
  ZONE="$LOCATION"
  REGION="${LOCATION%-[a-z]}"
  LOCATION_FLAG="--zone=$ZONE"
else
  ZONE=""
  REGION="$LOCATION"
  LOCATION_FLAG="--region=$REGION"
fi

echo "PROJECT_ID : $PROJECT_ID"
echo "CLUSTER    : $CLUSTER"
echo "ZONE       : ${ZONE:-N/A (Regional Cluster)}"
echo "REGION     : $REGION"
echo ""

# 3. Get dynamic lab values (passed as CLI args or prompted interactively)
REPO="${1:-}"
IMAGE="${2:-}"
TAG="${3:-}"

[[ -z "$REPO"  ]] && read -rp "Enter Repository Name (from Task 3): " REPO
[[ -z "$IMAGE" ]] && read -rp "Enter Image Name (from Task 1): " IMAGE
[[ -z "$TAG"   ]] && read -rp "Enter Tag Name (from Task 1): " TAG

if [[ -z "$REPO" || -z "$IMAGE" || -z "$TAG" ]]; then
  echo "ERROR: Repository Name, Image Name, and Tag Name are all required."
  exit 1
fi

FULL_IMAGE="${REGION}-docker.pkg.dev/${PROJECT_ID}/${REPO}/${IMAGE}:${TAG}"
echo ""
echo "FULL_IMAGE : $FULL_IMAGE"
echo ""

# =============================================================================
echo "=============================================================="
echo " TASK 1: Download source, create Dockerfile & build image"
echo "=============================================================="
source <(gcloud storage cat gs://spls/gsp318/script.sh) 2>/dev/null || true

cd ~
rm -rf valkyrie-app valkyrie-app.tgz
gcloud storage cp gs://spls/gsp318/valkyrie-app.tgz .
tar -xzf valkyrie-app.tgz
cd ~/valkyrie-app

cat > Dockerfile <<'EOF'
FROM golang:1.10
WORKDIR /go/src/app
COPY source .
RUN go install -v
ENTRYPOINT ["app","-single=true","-port=8080"]
EOF

docker build -t "${IMAGE}:${TAG}" .
docker images "${IMAGE}:${TAG}"

# =============================================================================
echo "=============================================================="
echo " TASK 2: Test the Docker image locally on port 8080"
echo "=============================================================="
docker rm -f valkyrie-test 2>/dev/null || true
docker run -d --name valkyrie-test -p 8080:8080 "${IMAGE}:${TAG}"
sleep 4
docker ps --filter "name=valkyrie-test"
curl -sI http://localhost:8080/ | head -n 5 || true

# =============================================================================
echo "=============================================================="
echo " TASK 3: Create Artifact Registry repo & push image"
echo "=============================================================="
if ! gcloud artifacts repositories describe "$REPO" --location="$REGION" --project="$PROJECT_ID" >/dev/null 2>&1; then
  gcloud artifacts repositories create "$REPO"     --repository-format=docker     --location="$REGION"     --project="$PROJECT_ID"     --description="Docker repository for Valkyrie app"
fi

gcloud auth configure-docker "${REGION}-docker.pkg.dev" --quiet

docker tag "${IMAGE}:${TAG}" "${FULL_IMAGE}"
docker push "${FULL_IMAGE}"

# =============================================================================
echo "=============================================================="
echo " TASK 4: Deploy & expose in Kubernetes"
echo "=============================================================="
gcloud container clusters get-credentials "$CLUSTER" "$LOCATION_FLAG" --project="$PROJECT_ID"

cd ~/valkyrie-app/k8s

sed -i.bak -E "s#(^[[:space:]]*image:).*#\1 ${FULL_IMAGE}#" deployment.yaml
rm -f deployment.yaml.bak

echo "--- Updated deployment.yaml ---"
cat deployment.yaml

grep -q "${FULL_IMAGE}" deployment.yaml || { echo "ERROR: Failed to update image in deployment.yaml"; exit 1; }

kubectl apply -f deployment.yaml
kubectl apply -f service.yaml

echo "--- Waiting for deployment rollout ---"
kubectl rollout status deployment/valkyrie-dev --timeout=180s || true

echo "--- Waiting for External LoadBalancer IP ---"
for i in $(seq 1 30); do
  LB_IP="$(kubectl get svc valkyrie-dev -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"
  if [[ -n "$LB_IP" ]]; then
    echo "Service is live at: http://${LB_IP}/"
    break
  fi
  echo "  Waiting for LoadBalancer IP... ($i/30)"
  sleep 10
done

echo ""
echo "=============================================================="
echo " ALL TASKS COMPLETE"
echo "=============================================================="
kubectl get pods
kubectl get svc valkyrie-dev
echo ""
echo "You can now click 'Check my progress' on all tasks."
