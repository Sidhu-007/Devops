#!/usr/bin/env bash
# ==============================================================================
# GSP318: Deploy Kubernetes Applications on Google Cloud (Challenge Lab)
# GitHub-ready, auto-fetching, idempotent automation script
#
# Usage:
#   ./gsp318.sh
#   ./gsp318.sh <REPO_NAME> <IMAGE_NAME> <TAG_NAME>
#   ./gsp318.sh --repo <REPO> --image <IMAGE> --tag <TAG> [--zone <ZONE>]
# ==============================================================================
set -eo pipefail

# --- Parse optional CLI flags or positional arguments -------------------------
REPO=""
IMAGE=""
TAG=""
LOCATION_OVERRIDE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    -r|--repo)   REPO="$2"; shift 2 ;;
    -i|--image)  IMAGE="$2"; shift 2 ;;
    -t|--tag)    TAG="$2"; shift 2 ;;
    -z|--zone)   LOCATION_OVERRIDE="$2"; shift 2 ;;
    --region)    LOCATION_OVERRIDE="$2"; shift 2 ;;
    -h|--help)
      echo "Usage: $0 [REPO_NAME IMAGE_NAME TAG_NAME] [--zone ZONE]"
      exit 0
      ;;
    *)
      if [[ -z "$REPO" ]]; then
        REPO="$1"
      elif [[ -z "$IMAGE" ]]; then
        IMAGE="$1"
      elif [[ -z "$TAG" ]]; then
        TAG="$1"
      fi
      shift
      ;;
  esac
done

prompt_input() {
  local prompt_msg="$1"
  local var_value=""
  if [[ -t 0 ]]; then
    read -rp "$prompt_msg" var_value
  elif [[ -e /dev/tty ]]; then
    read -rp "$prompt_msg" var_value </dev/tty
  fi
  echo "$var_value"
}

echo "=============================================================="
echo " STEP 0: AUTO-FETCH PROJECT, ZONE & REGION"
echo "=============================================================="

# 1. Auto-fetch PROJECT_ID
PROJECT_ID="${DEVSHELL_PROJECT_ID:-$(gcloud config get-value project 2>/dev/null | tr -d '[:space:]' || true)}"
if [[ -z "$PROJECT_ID" || "$PROJECT_ID" == "(unset)" ]]; then
  echo "ERROR: PROJECT_ID not found. Run: gcloud config set project <PROJECT_ID>"
  exit 1
fi
gcloud config set project "$PROJECT_ID" --quiet >/dev/null 2>&1 || true

CLUSTER="valkyrie-dev"
LOCATION="${LOCATION_OVERRIDE:-}"
ZONE=""
REGION=""
LOCATION_FLAG=""

parse_location() {
  local loc
  loc="$(echo "$1" | tr -d '[:space:]')"
  if [[ "$loc" =~ ^[a-z]+-[a-z]+[0-9]+-[a-z]$ ]]; then
    ZONE="$loc"
    REGION="${loc%-[a-z]}"
    LOCATION_FLAG="--zone=$ZONE"
  elif [[ "$loc" =~ ^[a-z]+-[a-z]+[0-9]+$ ]]; then
    ZONE=""
    REGION="$loc"
    LOCATION_FLAG="--region=$REGION"
  fi
}

# 2. Multi-source auto-fetch for Zone & Region (never fails if cluster is still booting)
# Source A: Existing GKE cluster
if [[ -z "$LOCATION" ]]; then
  CLUSTER_LINE="$(gcloud container clusters list --project="$PROJECT_ID" --format='value(name,location)' 2>/dev/null | grep -w "$CLUSTER" | head -n 1 || true)"
  [[ -z "$CLUSTER_LINE" ]] && CLUSTER_LINE="$(gcloud container clusters list --project="$PROJECT_ID" --format='value(name,location)' 2>/dev/null | head -n 1 || true)"
  if [[ -n "$CLUSTER_LINE" ]]; then
    CLUSTER="$(echo "$CLUSTER_LINE" | awk '{print $1}')"
    LOCATION="$(echo "$CLUSTER_LINE" | awk '{print $2}')"
  fi
fi

# Source B: Ongoing GKE cluster creation operations
if [[ -z "$LOCATION" ]]; then
  OP_LOC="$(gcloud container operations list --project="$PROJECT_ID" --format='value(zone)' 2>/dev/null | head -n 1 || true)"
  [[ -n "$OP_LOC" ]] && LOCATION="$(basename "$OP_LOC")"
fi

# Source C: Qwiklabs project metadata (google-compute-default-zone / region)
if [[ -z "$LOCATION" ]]; then
  LOCATION="$(gcloud compute project-info describe --project="$PROJECT_ID"     --format="value(commonInstanceMetadata.items[key='google-compute-default-zone'].value)" 2>/dev/null || true)"
fi
if [[ -z "$LOCATION" ]]; then
  LOCATION="$(gcloud compute project-info describe --project="$PROJECT_ID"     --format="value(commonInstanceMetadata.items[key='google-compute-default-region'].value)" 2>/dev/null || true)"
fi

# Source D: gcloud CLI compute config
if [[ -z "$LOCATION" ]]; then
  LOCATION="$(gcloud config get-value compute/zone 2>/dev/null || true)"
  [[ "$LOCATION" == "(unset)" ]] && LOCATION=""
fi
if [[ -z "$LOCATION" ]]; then
  LOCATION="$(gcloud config get-value compute/region 2>/dev/null || true)"
  [[ "$LOCATION" == "(unset)" ]] && LOCATION=""
fi

# Source E: Compute Engine VM instances (e.g. GKE nodes spinning up)
if [[ -z "$LOCATION" ]]; then
  VM_ZONE="$(gcloud compute instances list --project="$PROJECT_ID" --format='value(zone)' 2>/dev/null | head -n 1 || true)"
  [[ -n "$VM_ZONE" ]] && LOCATION="$(basename "$VM_ZONE")"
fi

# Source F: Prompt only if all automated sources are empty
if [[ -z "$LOCATION" ]]; then
  echo "Lab resources are still initializing; Zone/Region could not be auto-detected yet."
  LOCATION="$(prompt_input "Enter Zone or Region from lab instructions (e.g. us-east1-c): ")"
fi

parse_location "$LOCATION"
if [[ -z "$REGION" ]]; then
  echo "ERROR: Invalid Zone or Region '${LOCATION}'."
  exit 1
fi

echo "PROJECT_ID : $PROJECT_ID"
echo "CLUSTER    : $CLUSTER"
echo "ZONE       : ${ZONE:-N/A (Regional)}"
echo "REGION     : $REGION"
echo ""

# 3. Auto-detect existing Artifact Registry repository or prompt for dynamic lab names
if [[ -z "$REPO" ]]; then
  EXISTING_REPO="$(gcloud artifacts repositories list --location="$REGION" --project="$PROJECT_ID" --format='value(name)' 2>/dev/null | head -n 1 || true)"
  if [[ -n "$EXISTING_REPO" ]]; then
    REPO_INPUT="$(prompt_input "Enter Repository Name [press Enter to use '$EXISTING_REPO']: ")"
    REPO="${REPO_INPUT:-$EXISTING_REPO}"
  else
    REPO="$(prompt_input "Enter Repository Name (from Task 3): ")"
  fi
fi

[[ -z "$IMAGE" ]] && IMAGE="$(prompt_input "Enter Image Name (from Task 1): ")"
[[ -z "$TAG"   ]] && TAG="$(prompt_input "Enter Tag Name (from Task 1): ")"

REPO="$(echo "$REPO" | tr -d '[:space:]')"
IMAGE="$(echo "$IMAGE" | tr -d '[:space:]')"
TAG="$(echo "$TAG" | tr -d '[:space:]')"

if [[ -z "$REPO" || -z "$IMAGE" || -z "$TAG" ]]; then
  echo "ERROR: Repository Name, Image Name, and Tag Name are all required."
  exit 1
fi

FULL_IMAGE="${REGION}-docker.pkg.dev/${PROJECT_ID}/${REPO}/${IMAGE}:${TAG}"
echo ""
echo "FULL_IMAGE : $FULL_IMAGE"
echo ""

# ==============================================================================
echo "=============================================================="
echo " TASK 1: Download source, create Dockerfile & build image"
echo "=============================================================="
set +e
source <(gcloud storage cat gs://spls/gsp318/script.sh 2>/dev/null) 2>/dev/null
set -e

cd ~
docker rm -f valkyrie-test valkyrie-dev-test valkyrie-dev 2>/dev/null || true
rm -rf ~/valkyrie-app ~/valkyrie-app.tgz

gcloud storage cp gs://spls/gsp318/valkyrie-app.tgz . || gsutil cp gs://spls/gsp318/valkyrie-app.tgz .
tar -xzf valkyrie-app.tgz
cd ~/valkyrie-app

cat > Dockerfile <<'DOCKERFILE'
FROM golang:1.10
WORKDIR /go/src/app
COPY source .
RUN go install -v
ENTRYPOINT ["app","-single=true","-port=8080"]
DOCKERFILE

docker build -t "${IMAGE}:${TAG}" .
docker images "${IMAGE}:${TAG}"

# ==============================================================================
echo "=============================================================="
echo " TASK 2: Test the Docker image locally on port 8080"
echo "=============================================================="
docker run -d --name valkyrie-dev -p 8080:8080 "${IMAGE}:${TAG}"
for i in $(seq 1 10); do
  if curl -fsS http://localhost:8080/ >/dev/null 2>&1; then
    echo "Local container is responding on http://localhost:8080/"
    break
  fi
  sleep 1
done
docker ps --filter "name=valkyrie-dev"

# ==============================================================================
echo "=============================================================="
echo " TASK 3: Create Artifact Registry repo & push image"
echo "=============================================================="
if ! gcloud artifacts repositories describe "$REPO" --location="$REGION" --project="$PROJECT_ID" >/dev/null 2>&1; then
  gcloud artifacts repositories create "$REPO"     --repository-format=docker     --location="$REGION"     --project="$PROJECT_ID"     --description="Docker repository for Valkyrie app"
else
  echo "Repository '$REPO' already exists in $REGION."
fi

gcloud auth configure-docker "${REGION}-docker.pkg.dev" --quiet

docker tag "${IMAGE}:${TAG}" "${FULL_IMAGE}"
docker push "${FULL_IMAGE}"

echo "--- Artifact Registry image verification ---"
gcloud artifacts docker images list "${REGION}-docker.pkg.dev/${PROJECT_ID}/${REPO}" --include-tags

# ==============================================================================
echo "=============================================================="
echo " TASK 4: Deploy & expose in Kubernetes"
echo "=============================================================="
echo "Checking GKE cluster '$CLUSTER'..."
CLUSTER_READY=false
for i in $(seq 1 36); do
  CLUSTER_LINE="$(gcloud container clusters list --project="$PROJECT_ID" --format='value(name,location,status)' 2>/dev/null | grep -w "$CLUSTER" | head -n 1 || true)"
  [[ -z "$CLUSTER_LINE" ]] && CLUSTER_LINE="$(gcloud container clusters list --project="$PROJECT_ID" --format='value(name,location,status)' 2>/dev/null | head -n 1 || true)"

  if [[ -n "$CLUSTER_LINE" ]]; then
    CLUSTER="$(echo "$CLUSTER_LINE" | awk '{print $1}')"
    REAL_LOC="$(echo "$CLUSTER_LINE" | awk '{print $2}')"
    STATUS="$(echo "$CLUSTER_LINE" | awk '{print $3}')"
    parse_location "$REAL_LOC"

    if [[ "$STATUS" == "RUNNING" ]]; then
      echo "Cluster '$CLUSTER' is RUNNING in $REAL_LOC."
      CLUSTER_READY=true
      break
    fi
    echo "  Cluster '$CLUSTER' status: $STATUS ($REAL_LOC)... waiting ($i/36)"
  else
    echo "  Cluster '$CLUSTER' still provisioning in background... waiting ($i/36)"
  fi
  sleep 10
done

if [[ "$CLUSTER_READY" != "true" ]]; then
  echo "Cluster did not appear after 6 minutes. Creating '$CLUSTER' ($LOCATION_FLAG)..."
  gcloud container clusters create "$CLUSTER" "$LOCATION_FLAG" --num-nodes=2 --project="$PROJECT_ID" || true
  CLUSTER_LINE="$(gcloud container clusters list --project="$PROJECT_ID" --format='value(name,location)' 2>/dev/null | head -n 1 || true)"
  if [[ -n "$CLUSTER_LINE" ]]; then
    CLUSTER="$(echo "$CLUSTER_LINE" | awk '{print $1}')"
    parse_location "$(echo "$CLUSTER_LINE" | awk '{print $2}')"
  fi
fi

gcloud container clusters get-credentials "$CLUSTER" "$LOCATION_FLAG" --project="$PROJECT_ID"

cd ~/valkyrie-app/k8s

sed -i.bak -E "s#(^[[:space:]]*image:).*#\1 ${FULL_IMAGE}#" deployment.yaml
rm -f deployment.yaml.bak

echo "--- Updated deployment.yaml ---"
cat deployment.yaml

grep -qF "${FULL_IMAGE}" deployment.yaml || { echo "ERROR: Failed to update image in deployment.yaml"; exit 1; }

kubectl apply -f deployment.yaml
kubectl apply -f service.yaml

echo "--- Waiting for deployment rollout ---"
kubectl rollout status deployment/valkyrie-dev --timeout=240s

echo "--- Waiting for External LoadBalancer IP ---"
for i in $(seq 1 30); do
  LB_IP="$(kubectl get svc valkyrie-dev -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"
  [[ -z "$LB_IP" ]] && LB_IP="$(kubectl get svc valkyrie-dev -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)"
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
echo "You can now click 'Check my progress' on Tasks 1, 2, 3, and 4."
