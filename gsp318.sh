#!/usr/bin/env bash
# =============================================================================
# GSP318 - Deploy Kubernetes Applications on Google Cloud - 100% Script
# Autofetch version: auto-detects PROJECT_ID, CLUSTER, ZONE, REGION
# Lab spec (do NOT change these - scoring checks them exactly):
#   IMAGE   = valkyrie-dev        TAG = v0.0.1
#   REPO    = valkyrie-docker-repo
#   CLUSTER = valkyrie-dev
#   REGION  = us-east1            ZONE = us-east1-c
# =============================================================================
set -e

# --- Lab constants (from GSP318 instructions) --------------------------------
IMAGE="valkyrie-dev"
TAG="v0.0.1"
REPO="valkyrie-docker-repo"
CLUSTER="valkyrie-dev"
REGION="us-east1"      # default, overridden by autofetch if cluster found
ZONE="us-east1-c"      # default, overridden by autofetch if cluster found

echo "=============================================================="
echo " STEP 0: AUTOFETCH PROJECT / CLUSTER / ZONE / REGION"
echo "=============================================================="

# 1) Autofetch PROJECT_ID (Cloud Shell env OR gcloud config)
if [ -n "${DEVSHELL_PROJECT_ID:-}" ]; then
  PROJECT_ID="$DEVSHELL_PROJECT_ID"
else
  PROJECT_ID="$(gcloud config get-value project 2>/dev/null || true)"
fi
if [ -z "$PROJECT_ID" ] || [ "$PROJECT_ID" = "(unset)" ]; then
  echo "ERROR: PROJECT_ID not found. Run: gcloud config set project PROJECT_ID"
  exit 1
fi
echo "PROJECT_ID = $PROJECT_ID"

# 2) Autofetch ZONE + REGION from the actual GKE cluster (valkyrie-dev)
CLUSTER_INFO="$(gcloud container clusters list --format='value(name,location)' 2>/dev/null | grep -w "$CLUSTER" || true)"
if [ -n "$CLUSTER_INFO" ]; then
  ZONE="$(echo "$CLUSTER_INFO" | awk '{print $2}')"
  # us-east1-c -> us-east1 | us-east1 -> us-east1
  if echo "$ZONE" | grep -Eq '^[a-z]+-[a-z]+[0-9]+-[a-z]$'; then
    REGION="$(echo "$ZONE" | sed -E 's/-[a-z]$//')"
  else
    REGION="$ZONE"
  fi
  echo "Autofetched: CLUSTER=$CLUSTER  ZONE=$ZONE  REGION=$REGION"
else
  echo "Cluster '$CLUSTER' not listed - using lab defaults: ZONE=$ZONE REGION=$REGION"
fi

export PROJECT_ID IMAGE TAG REPO REGION ZONE CLUSTER
FULL_IMAGE="${REGION}-docker.pkg.dev/${PROJECT_ID}/${REPO}/${IMAGE}:${TAG}"
echo "IMAGE      = ${IMAGE}:${TAG}"
echo "REPO       = ${REPO}"
echo "FULL_IMAGE = $FULL_IMAGE"
echo ""

# Optional progress-check helper from the lab (don't fail if unavailable)
source <(gcloud storage cat gs://spls/gsp318/script.sh) 2>/dev/null || true

# =============================================================================
echo "=============================================================="
echo " TASK 1: Download source & build Docker image"
echo "=============================================================="
cd ~
# Clean rerun-safe download
rm -rf valkyrie-app valkyrie-app.tgz
gcloud storage cp gs://spls/gsp318/valkyrie-app.tgz .
tar -xzf valkyrie-app.tgz
cd ~/valkyrie-app
ls -la

cat > Dockerfile <<'EOF'
FROM golang:1.10
WORKDIR /go/src/app
COPY source .
RUN go install -v
ENTRYPOINT ["app","-single=true","-port=8080"]
EOF
echo "--- Dockerfile ---"
cat Dockerfile

docker build -t ${IMAGE}:${TAG} .
echo "--- docker images (verify valkyrie-dev:v0.0.1) ---"
docker images

# =============================================================================
echo "=============================================================="
echo " TASK 2: Test Docker container locally"
echo "=============================================================="
docker rm -f valkyrie-dev-test 2>/dev/null || true
docker run -d --name valkyrie-dev-test -p 8080:8080 ${IMAGE}:${TAG}
sleep 5
docker ps
echo "--- curl http://localhost:8080/ ---"
curl -s -i http://localhost:8080/ || curl -s http://localhost:8080/ || echo "curl failed - docker logs:" 
docker logs valkyrie-dev-test || true
echo ">> Open Web Preview (top-right) to see the app on port 8080"

# =============================================================================
echo "=============================================================="
echo " TASK 3: Artifact Registry - create repo & push image"
echo "=============================================================="
if gcloud artifacts repositories describe "$REPO" --location="$REGION" >/dev/null 2>&1; then
  echo "Repository $REPO already exists in $REGION - skipping create"
else
  gcloud artifacts repositories create "$REPO" \
    --repository-format=docker \
    --location="$REGION" \
    --description="Valkyrie Docker repository"
fi

gcloud auth configure-docker "${REGION}-docker.pkg.dev"

docker tag "${IMAGE}:${TAG}" "${FULL_IMAGE}"
docker push "${FULL_IMAGE}"

echo "--- Verify pushed image ---"
gcloud artifacts docker images list "${REGION}-docker.pkg.dev/${PROJECT_ID}/${REPO}" --include-tags

# =============================================================================
echo "=============================================================="
echo " TASK 4: Deploy to Kubernetes (valkyrie-dev cluster)"
echo "=============================================================="
gcloud container clusters get-credentials "$CLUSTER" --zone "$ZONE" --project "$PROJECT_ID"

cd ~/valkyrie-app/k8s
ls -la
echo "--- deployment.yaml BEFORE ---"
cat deployment.yaml

# Autofetch + replace placeholder (lab placeholder + generic fallback)
sed -i.bak "s#us-east1-docker.pkg.dev/PROJECT-ID/REPOSITORY/IMAGE:TAG#${FULL_IMAGE}#g" deployment.yaml || true
if grep -q "PROJECT-ID" deployment.yaml || ! grep -q "${FULL_IMAGE}" deployment.yaml; then
  sed -i.bak -E "s#(^[[:space:]]*image:).*#\1 ${FULL_IMAGE}#" deployment.yaml
fi
rm -f deployment.yaml.bak

echo "--- deployment.yaml AFTER (must contain FULL_IMAGE) ---"
cat deployment.yaml
grep -q "${FULL_IMAGE}" deployment.yaml && echo "OK: deployment.yaml image updated" || { echo "ERROR: image not updated in deployment.yaml"; exit 1; }

kubectl apply -f deployment.yaml
kubectl apply -f service.yaml

echo "--- Waiting for rollout ---"
kubectl rollout status deployment/valkyrie-dev --timeout=180s || true
kubectl get pods
kubectl get deployment
kubectl get svc

echo "--- Waiting for LoadBalancer IP (up to ~5 min) ---"
for i in $(seq 1 30); do
  LB="$(kubectl get svc valkyrie-dev -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"
  [ -z "$LB" ] && LB="$(kubectl get svc valkyrie-dev -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)"
  if [ -n "$LB" ]; then echo "LoadBalancer: $LB  ->  http://$LB/"; break; fi
  echo "  waiting... ($i/30)"; sleep 10
done
kubectl get svc valkyrie-dev
kubectl get pods -o wide

# =============================================================================
echo "=============================================================="
echo " FINAL VERIFICATION"
echo "=============================================================="
echo "[1] Dockerfile:";        cat ~/valkyrie-app/Dockerfile
echo "[2] Docker image:";      docker images | grep -E "valkyrie-dev|IMAGE" || docker images
echo "[3] Local container:";   docker ps | grep valkyrie || docker ps
echo "[4] Artifact Registry:"; gcloud artifacts docker images list "${REGION}-docker.pkg.dev/${PROJECT_ID}/${REPO}" --include-tags
echo "[5] K8s pods:";          kubectl get pods
echo "[6] K8s service:";       kubectl get svc valkyrie-dev

echo ""
echo "=== ALL TASKS COMPLETED SUCCESSFULLY! ==="
echo "Now click 'Check my progress' for Task 1, 2, 3, 4 in order."
echo "Verify app: Web Preview (local) OR Kubernetes Engine > Gateways, Services & Ingress > valkyrie-dev LB IP"
