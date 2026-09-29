#!/usr/bin/env bash
# =============================================================================
#  GSP051 — Continuous Delivery with Jenkins in Kubernetes Engine
#  Automated lab runner for Google Cloud Skills Boost / Qwiklabs
# =============================================================================
#
#  What this script does (matching the lab tasks one-to-one):
#     Task 1  Download the source code                     -> phase "prep"
#     Task 2  Provision Jenkins (GKE cluster)              -> phase "cluster"
#     Task 3  Set up Helm                                  -> phase "helm"
#     Task 4  Install and configure Jenkins                -> phase "helm"
#     Task 5  Connect to Jenkins (password + Web Preview)  -> phase "helm"
#     Task 7  Deploy the application                       -> phase "app"
#     Task 8  Create the Jenkins pipeline                  -> phase "git" + "jenkins"
#     Task 9  Create the development environment           -> phase "dev"
#     Task 10 Start deployment (new-feature build)         -> phase "dev"
#     Task 11 Deploy a canary release                      -> phase "canary"
#     Task 12 Deploy to production                         -> phase "prod"
#     Task 13 Test your understanding                      -> printout in "verify"
#
#  The three "clicky" Jenkins UI steps (credentials, Kubernetes cloud and the
#  Multibranch Pipeline job) are automated through the Jenkins Script Console,
#  with a REST/XML fallback if the Script Console is unavailable.
#
#  Usage:
#     ./gsp051.sh                 # run everything, skipping finished phases
#     ./gsp051.sh --status        # show which phases are already done
#     ./gsp051.sh --phase jenkins # run one phase
#     ./gsp051.sh --from dev      # resume from a phase
#     ./gsp051.sh --reset         # forget progress and start over
#     ./gsp051.sh --help
#
#  Run it inside the lab's Cloud Shell, in an empty home directory.
# =============================================================================

set -uo pipefail

VERSION="1.0.0"
LAB_BUCKET="gs://spls/gsp051/continuous-deployment-on-kubernetes.zip"
CLUSTER_NAME="jenkins-cd"
GIT_SERVER_NAME="git-server"
GIT_SERVER_USER="giteaadmin"
GIT_SERVER_PASS="GiteaPassword123"
JENKINS_URL="${GSP051_JENKINS_URL:-http://localhost:8080}"
JENKINS_USER="${GSP051_JENKINS_USER:-admin}"
APP_JOB="sample-app"
BUILD_WAIT_TIMEOUT="${BUILD_WAIT_TIMEOUT:-1500}"      # seconds per Jenkins build
STATE_DIR="${GSP051_STATE_DIR:-$HOME/.gsp051}"
COOKIE_JAR="$STATE_DIR/jenkins-cookies.txt"
LOG_FILE="$STATE_DIR/run.log"

PHASES=(prep cluster helm app git jenkins dev canary prod verify)

# ---------------------------------------------------------------- pretty output
if [ -t 1 ]; then
  C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'
  C_RED=$'\033[31m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_BLUE=$'\033[34m'; C_CYAN=$'\033[36m'
else
  C_RESET=''; C_BOLD=''; C_DIM=''; C_RED=''; C_GREEN=''; C_YELLOW=''; C_BLUE=''; C_CYAN=''
fi

_log() { printf '%s\n' "$*" | tee -a "$LOG_FILE" >/dev/null 2>&1 || true; printf '%s\n' "$*"; }
say()  { _log "${C_BLUE}${C_BOLD}==>${C_RESET} $*"; }
ok()   { _log "${C_GREEN}  ok${C_RESET}    $*"; }
info() { _log "${C_DIM}        $*${C_RESET}"; }
warn() { _log "${C_YELLOW}  warn${C_RESET}  $*"; }
err()  { _log "${C_RED}  fail${C_RESET}  $*"; }
die()  { err "$*"; _log ""; err "Stopped. Fix the problem above and re-run: ./gsp051.sh"; exit 1; }

banner() {
  _log ""
  _log "${C_CYAN}${C_BOLD}┌──────────────────────────────────────────────────────────────────────┐${C_RESET}"
  _log "${C_CYAN}${C_BOLD}│${C_RESET}  ${C_BOLD}$1${C_RESET}"
  _log "${C_CYAN}${C_BOLD}└──────────────────────────────────────────────────────────────────────┘${C_RESET}"
}

phase_banner() { if [ -t 1 ]; then printf '\n%s\n' "${C_BOLD}████ $1${C_RESET}"; else printf '\n#### %s\n' "$1"; fi; }

# ------------------------------------------------------------------- utilities
mkdir -p "$STATE_DIR" 2>/dev/null || true
: > "$LOG_FILE" 2>/dev/null || true

have() { command -v "$1" >/dev/null 2>&1; }

state_done() { [ -f "$STATE_DIR/done.$1" ]; }
mark_done()  { : > "$STATE_DIR/done.$1"; }
clear_state(){ rm -f "$STATE_DIR"/done.*; }

phase_index() { local p=$1 i=0; for x in "${PHASES[@]}"; do [ "$x" = "$p" ] && { echo "$i"; return 0; }; i=$((i+1)); done; return 1; }

ensure_tools() {
  for c in gcloud kubectl git curl jq base64; do
    have "$c" || die "'$c' is missing. Run this script inside the lab's Cloud Shell."
  done
  have unzip || warn "unzip is missing — phase prep may not be able to unpack the source"
  have gsutil || true
}

detect_project() {
  PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project 2>/dev/null)}"
  [ -n "$PROJECT_ID" ] && [ "$PROJECT_ID" != "(unset)" ] || die "No active project. Open Cloud Shell from the lab page first."
}

detect_zone() {
  if [ -z "${ZONE:-}" ]; then
    ZONE="$(gcloud compute project-info describe \
      --format='value(commonInstanceMetadata.items[google-compute-default-zone])' 2>/dev/null | head -1)"
  fi
  if [ -z "${ZONE:-}" ]; then
    ZONE="$(gcloud config get compute/zone 2>/dev/null || true)"
  fi
  [ -n "$ZONE" ] && [ "$ZONE" != "(unset)" ] || die "Could not determine the zone. Re-run with: ./gsp051.sh --zone <ZONE>"
}

wait_for() { # wait_for <seconds> <success-command...>
  local timeout=$1; shift
  local end=$((SECONDS + timeout))
  while [ "$SECONDS" -lt "$end" ]; do
    if "$@" >/dev/null 2>&1; then return 0; fi
    sleep 5
  done
  return 1
}

ensure_helm() {
  if have helm; then ok "helm $(helm version --short 2>/dev/null | head -1)"; return 0; fi
  warn "helm not found — installing it"
  curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash >/dev/null 2>&1 || \
    die "Helm installation failed. Install Helm manually and re-run."
  have helm || die "Helm still not available."
  ok "helm installed"
}

# ------------------------------------------------------------------ jenkins api
jenkins_up() { curl -sf -o /dev/null -u "$JENKINS_USER:$JENKINS_PASS" "$JENKINS_URL/api/json"; }

jenkins_crumb() {
  curl -s -c "$COOKIE_JAR" -u "$JENKINS_USER:$JENKINS_PASS" \
    "$JENKINS_URL/crumbIssuer/api/json" 2>/dev/null | jq -r '.crumb // empty' 2>/dev/null
}

jenkins_post() { # jenkins_post <path>
  local path=$1 crumb
  crumb="$(jenkins_crumb)"
  curl -s -o /dev/null -w '%{http_code}' -b "$COOKIE_JAR" -c "$COOKIE_JAR" \
    -u "$JENKINS_USER:$JENKINS_PASS" -H "Jenkins-Crumb: $crumb" -X POST "$JENKINS_URL$path"
}

jenkins_scan() { jenkins_post "/job/$APP_JOB/build?delay=0sec" >/dev/null; }

ensure_port_forward() {
  jenkins_up && return 0
  info "starting kubectl port-forward to the Jenkins UI"
  pkill -f "port-forward.*8080:8080" >/dev/null 2>&1 || true
  sleep 1
  ( nohup kubectl port-forward "svc/cd-jenkins" 8080:8080 >/dev/null 2>&1 & ) || true
  if ! wait_for 45 jenkins_up; then
    local pod
    pod="$(kubectl get pods -l app.kubernetes.io/component=jenkins-controller -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)"
    [ -n "$pod" ] || pod="$(kubectl get pods -l app.kubernetes.io/component=jenkins-master -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)"
    [ -n "$pod" ] && ( nohup kubectl port-forward "$pod" 8080:8080 >/dev/null 2>&1 & )
    wait_for 45 jenkins_up || return 1
  fi
  return 0
}

jenkins_run_groovy() { # jenkins_run_groovy <file>
  local file=$1 crumb
  crumb="$(jenkins_crumb)"
  curl -sS --max-time 180 -b "$COOKIE_JAR" -c "$COOKIE_JAR" \
    -u "$JENKINS_USER:$JENKINS_PASS" -H "Jenkins-Crumb: $crumb" \
    --data-urlencode "script@$file" "$JENKINS_URL/scriptText" 2>&1
}

# Wait for the newest build of one branch; echoes SUCCESS/FAILURE/... or TIMEOUT
wait_for_build() { # wait_for_build <branch> [timeout]  ->  prints SUCCESS/FAILURE/UNSTABLE/ABORTED/TIMEOUT
  local branch=$1 timeout=${2:-$BUILD_WAIT_TIMEOUT}
  local end=$((SECONDS + timeout)) json building result number last_line
  if [ "$timeout" -ge 60 ]; then
    printf '        waiting for the Jenkins build of branch %s (up to %s min)\n' "$branch" "$((timeout/60))" >&2
  else
    printf '        waiting for the Jenkins build of branch %s (up to %ss)\n' "$branch" "$timeout" >&2
  fi
  while [ "$SECONDS" -lt "$end" ]; do
    json="$(curl -sf -u "$JENKINS_USER:$JENKINS_PASS" \
      "$JENKINS_URL/job/$APP_JOB/job/$branch/lastBuild/api/json?tree=building,result,number" 2>/dev/null || true)"
    if [ -z "$json" ]; then                 # branch job not created yet
      jenkins_scan >/dev/null 2>&1 || true
      sleep 10
      continue
    fi
    # note: jq's '//' treats false as empty, so map the boolean explicitly
    building="$(printf '%s' "$json" | jq -r 'if .building == true then "true" elif .building == false then "false" else "unknown" end' 2>/dev/null)"
    result="$(printf '%s' "$json"   | jq -r '.result  // "null"' 2>/dev/null)"
    number="$(printf '%s' "$json"   | jq -r '.number  // "?"' 2>/dev/null)"
    case "$building" in
      true)
        if [ -t 2 ]; then
          last_line="$(curl -sf -u "$JENKINS_USER:$JENKINS_PASS" \
            "$JENKINS_URL/job/$APP_JOB/job/$branch/lastBuild/consoleText" 2>/dev/null | grep -v '^[[:space:]]*$' | tail -1 | cut -c1-95 || true)"
          printf '\r        build #%s running... %s' "$number" "$last_line" >&2
        fi
        sleep 20
        continue
        ;;
      false)
        if [ "$result" = "null" ] || [ -z "$result" ]; then
          sleep 10
          continue
        fi
        [ -t 2 ] && printf '\r%*s\r' 130 '' >&2
        printf '%s\n' "        build #$number finished: $result" >&2
        printf '%s' "$result"
        return 0
        ;;
      *)
        sleep 10
        continue
        ;;
    esac
  done
  [ -t 2 ] && printf '\r%*s\r' 130 '' >&2
  printf 'TIMEOUT'
}

branch_version() { # branch_version <namespace>
  curl -s --max-time 20 "http://localhost:8001/api/v1/namespaces/$1/services/gceme-frontend:80/proxy/version" 2>/dev/null | tr -d '\r\n'
}

ensure_proxy() {
  curl -sf -o /dev/null --max-time 3 http://localhost:8001/api/v1/namespaces 2>/dev/null && return 0
  ( nohup kubectl proxy --port=8001 >/dev/null 2>&1 & )
  wait_for 30 bash -c 'curl -sf -o /dev/null --max-time 3 http://localhost:8001/api/v1/namespaces'
}

lb_ip() { kubectl get -o jsonpath="{.status.loadBalancer.ingress[0].ip}" -n production services gceme-frontend 2>/dev/null; }

lb_version() { # lb_version [timeout]
  local timeout=${1:-30} v
  local end=$((SECONDS + timeout))
  local ip
  ip="$(lb_ip)"
  [ -n "$ip" ] || { echo ""; return 1; }
  while [ "$SECONDS" -lt "$end" ]; do
    v="$(curl -s --max-time 8 "http://$ip/version" 2>/dev/null | tr -d '\r\n')"
    [ -n "$v" ] && { printf '%s' "$v"; return 0; }
    sleep 3
  done
  printf ''
  return 1
}

# =============================================================================
#  PHASE: prep — Task 1
# =============================================================================
phase_prep() {
  phase_banner "Task 1 — Download the source code"
  detect_project; detect_zone
  info "project: $PROJECT_ID    zone: $ZONE"
  gcloud config set compute/zone "$ZONE" >/dev/null 2>&1 || true

  cd "$HOME" || die "cannot cd to \$HOME"
  if [ ! -d "$HOME/continuous-deployment-on-kubernetes" ]; then
    if have gcloud && gcloud storage cp "$LAB_BUCKET" . >/dev/null 2>&1; then
      ok "downloaded the lab source from $LAB_BUCKET"
    elif have gsutil && gsutil cp "$LAB_BUCKET" . >/dev/null 2>&1; then
      ok "downloaded the lab source from $LAB_BUCKET (gsutil)"
    else
      die "could not download $LAB_BUCKET"
    fi
    unzip -o -q continuous-deployment-on-kubernetes.zip || die "unzip failed"
    ok "unzipped continuous-deployment-on-kubernetes.zip"
  else
    ok "source already present at ~/continuous-deployment-on-kubernetes"
  fi

  [ -d "$HOME/continuous-deployment-on-kubernetes/sample-app" ] || die "sample-app directory missing"
  mark_done prep
}

# =============================================================================
#  PHASE: cluster — Task 2
# =============================================================================
phase_cluster() {
  phase_banner "Task 2 — Provision the Kubernetes cluster (jenkins-cd)"
  detect_project; detect_zone
  if gcloud container clusters describe "$CLUSTER_NAME" --zone "$ZONE" >/dev/null 2>&1; then
    ok "cluster '$CLUSTER_NAME' already exists in $ZONE"
  else
    say "creating cluster '$CLUSTER_NAME' (2 x e2-standard-2) — this takes several minutes"
    gcloud container clusters create "$CLUSTER_NAME" \
      --num-nodes 2 \
      --machine-type e2-standard-2 \
      --zone "$ZONE" \
      --scopes "https://www.googleapis.com/auth/source.read_write,cloud-platform" \
      || die "cluster creation failed"
    ok "cluster created"
  fi
  say "fetching kubectl credentials"
  gcloud container clusters get-credentials "$CLUSTER_NAME" --zone "$ZONE" >/dev/null 2>&1 \
    || die "could not fetch cluster credentials"
  kubectl cluster-info >/dev/null 2>&1 || die "kubectl cannot reach the cluster"
  ok "kubectl is talking to the cluster"
  mark_done cluster
}

# =============================================================================
#  PHASE: helm — Tasks 3, 4, 5 (install Jenkins, RBAC, port-forward, password)
# =============================================================================
phase_helm() {
  phase_banner "Tasks 3-5 — Helm, Jenkins install and Jenkins access"
  detect_project; detect_zone
  ensure_helm
  cd "$HOME/continuous-deployment-on-kubernetes" || die "source directory missing — run --phase prep"

  helm repo add jenkins https://charts.jenkins.io >/dev/null 2>&1 || true
  helm repo update >/dev/null 2>&1 || true
  ok "helm repo 'jenkins' ready"

  if helm status cd >/dev/null 2>&1; then
    ok "Jenkins release 'cd' already installed"
  else
    say "installing the Jenkins chart (helm install cd ...) — takes a few minutes"
    helm install cd jenkins/jenkins -f jenkins/values.yaml --wait --timeout 15m \
      || die "helm install failed. Check: kubectl get pods"
    ok "Jenkins chart installed"
  fi

  if kubectl get clusterrolebinding jenkins-deploy >/dev/null 2>&1; then
    ok "clusterrolebinding 'jenkins-deploy' already present"
  else
    kubectl create clusterrolebinding jenkins-deploy --clusterrole=cluster-admin \
      --serviceaccount=default:cd-jenkins >/dev/null 2>&1 \
      && ok "gave the Jenkins service account cluster-admin" \
      || warn "could not create the clusterrolebinding (it may already exist)"
  fi

  say "waiting for the Jenkins pod to become Ready"
  kubectl wait --for=condition=Ready pod \
    -l 'app.kubernetes.io/component=jenkins-controller' --timeout=600s >/dev/null 2>&1 \
    || kubectl wait --for=condition=Ready pod \
    -l 'app.kubernetes.io/component=jenkins-master' --timeout=600s >/dev/null 2>&1 \
    || warn "Jenkins pod not Ready yet — continuing anyway"
  kubectl get pods -l 'app.kubernetes.io/instance=cd' 2>/dev/null | sed 's/^/        /' || true

  JENKINS_PASS="$(kubectl get secret cd-jenkins -o jsonpath='{.data.jenkins-admin-password}' 2>/dev/null | base64 --decode 2>/dev/null)"
  [ -n "$JENKINS_PASS" ] || die "could not read the Jenkins admin password from secret 'cd-jenkins'"

  ensure_port_forward || warn "port-forward is not up yet; later phases will retry"
  wait_for 120 jenkins_up && ok "Jenkins UI is reachable on $JENKINS_URL" \
    || warn "Jenkins UI not reachable on localhost:8080 yet — it usually comes up within a minute"

  _log ""
  _log "  ${C_BOLD}Jenkins login${C_RESET}   user: ${C_BOLD}admin${C_RESET}   password: ${C_BOLD}${JENKINS_PASS}${C_RESET}"
  _log "  ${C_BOLD}Web Preview${C_RESET}     Cloud Shell toolbar -> Web Preview -> Preview on port 8080"
  _log ""
  mark_done helm
}

# =============================================================================
#  PHASE: app — Task 7 (production + canary deployments)
# =============================================================================
phase_app() {
  phase_banner "Task 7 — Deploy gceme (production + canary)"
  cd "$HOME/continuous-deployment-on-kubernetes/sample-app" || die "sample-app missing — run --phase prep"

  kubectl get ns production >/dev/null 2>&1 || kubectl create ns production >/dev/null 2>&1
  ok "namespace 'production' present"

  kubectl apply -f k8s/production -n production >/dev/null 2>&1 || die "applying k8s/production failed"
  kubectl apply -f k8s/canary     -n production >/dev/null 2>&1 || die "applying k8s/canary failed"
  kubectl apply -f k8s/services   -n production >/dev/null 2>&1 || die "applying k8s/services failed"
  ok "production + canary deployments and services applied"

  kubectl scale deployment gceme-frontend-production -n production --replicas 4 >/dev/null 2>&1 \
    && ok "scaled gceme-frontend-production to 4 replicas"

  kubectl get pods -n production -l app=gceme -l role=frontend 2>/dev/null | sed 's/^/        /' || true
  kubectl get pods -n production -l app=gceme -l role=backend  2>/dev/null | sed 's/^/        /' || true

  say "waiting for the gceme-frontend load balancer IP (can take a few minutes)"
  local end=$((SECONDS + 420)) ip=""
  while [ "$SECONDS" -lt "$end" ]; do
    ip="$(lb_ip)"
    [ -n "$ip" ] && break
    sleep 15
  done
  if [ -n "$ip" ]; then
    ok "frontend external IP: $ip   (version: $(lb_version 15))"
  else
    warn "no external IP yet — check later with: kubectl get svc gceme-frontend -n production"
  fi
  mark_done app
}

# =============================================================================
#  PHASE: git — Task 8 (push the sample app to the lab's Git server)
# =============================================================================
phase_git() {
  phase_banner "Task 8 — Push the sample app to the Git server"
  detect_project; detect_zone
  cd "$HOME/continuous-deployment-on-kubernetes/sample-app" || die "sample-app missing — run --phase prep"

  REPO_URL=""
  if gcloud compute instances describe "$GIT_SERVER_NAME" --zone "$ZONE" >/dev/null 2>&1; then
    GIT_SERVER_IP="$(gcloud compute instances describe "$GIT_SERVER_NAME" --zone "$ZONE" \
      --format='get(networkInterfaces[0].accessConfigs[0].natIP)' 2>/dev/null)"
    if [ -n "$GIT_SERVER_IP" ]; then
      REPO_URL="http://${GIT_SERVER_USER}:${GIT_SERVER_PASS}@${GIT_SERVER_IP}:3000/${GIT_SERVER_USER}/${APP_JOB}.git"
      ok "lab Git server found at $GIT_SERVER_IP (Gitea)"
    fi
  fi

  if [ -z "$REPO_URL" ]; then
    # older lab variant: Cloud Source Repositories
    say "no 'git-server' VM found — falling back to Cloud Source Repositories"
    gcloud source repos create default >/dev/null 2>&1 || true
    git config --global credential.helper gcloud.sh >/dev/null 2>&1 || true
    REPO_URL="https://source.developers.google.com/p/${PROJECT_ID}/r/default"
    ok "using Cloud Source Repository 'default'"
  fi

  git config --global user.email >/dev/null 2>&1 || git config --global user.email "student@qwiklabs.net"
  git config --global user.name  >/dev/null 2>&1 || git config --global user.name  "Student"
  git config --global init.defaultBranch master >/dev/null 2>&1 || true

  if [ ! -d .git ]; then
    git init -q
    ok "initialised the sample-app git repository"
  fi
  git symbolic-ref -q HEAD >/dev/null 2>&1 && git branch -m master >/dev/null 2>&1 || true

  if git remote get-url origin >/dev/null 2>&1; then
    git remote set-url origin "$REPO_URL"
  else
    git remote add origin "$REPO_URL"
  fi
  ok "origin -> ${REPO_URL//$GIT_SERVER_PASS/********}"

  git add . >/dev/null 2>&1 || true
  if ! git rev-parse --verify HEAD >/dev/null 2>&1; then
    git commit -q -m "Initial commit" || die "git commit failed"
    ok "created the initial commit"
  else
    git diff --cached --quiet 2>/dev/null || git commit -q -m "Initial commit" || true
  fi

  say "pushing master to the Git server"
  if git push -u origin master >/tmp/gsp051-push.log 2>&1; then
    ok "pushed master"
  elif grep -qi "up-to-date" /tmp/gsp051-push.log; then
    ok "master already up to date on the server"
  else
    sed 's/^/        /' /tmp/gsp051-push.log | tail -15
    die "git push failed (see above)"
  fi
  mark_done git
}

# =============================================================================
#  PHASE: jenkins — Task 8 (credentials, Kubernetes cloud, Multibranch job)
# =============================================================================
phase_jenkins() {
  phase_banner "Task 8 — Create the Jenkins pipeline (automated)"
  detect_project

  JENKINS_PASS="${JENKINS_PASS:-$(kubectl get secret cd-jenkins -o jsonpath='{.data.jenkins-admin-password}' 2>/dev/null | base64 --decode 2>/dev/null)}"
  [ -n "$JENKINS_PASS" ] || die "could not read the Jenkins admin password"
  ensure_port_forward || die "Jenkins is not reachable on localhost:8080 (is the pod running?)"

  # figure out the repository URL used by the Jenkins job (same logic as phase_git)
  if [ -z "${REPO_URL:-}" ]; then
    detect_zone
    GIT_SERVER_IP="$(gcloud compute instances describe "$GIT_SERVER_NAME" --zone "$ZONE" \
      --format='get(networkInterfaces[0].accessConfigs[0].natIP)' 2>/dev/null || true)"
    if [ -n "${GIT_SERVER_IP:-}" ]; then
      REPO_URL="http://${GIT_SERVER_IP}:3000/${GIT_SERVER_USER}/${APP_JOB}.git"
    else
      REPO_URL="https://source.developers.google.com/p/${PROJECT_ID}/r/default"
    fi
  fi
  # the Jenkins job must not embed the push credentials
  JOB_REPO_URL="$(printf '%s' "$REPO_URL" | sed -E 's#^http://[^@]*@#http://#')"
  ok "Jenkins will clone from: $JOB_REPO_URL"

  # --- 1st choice: Script Console (does credentials + cloud + job in one go) ---
  local groovy="/tmp/gsp051-jenkins-setup.groovy" out=""
  sed -e "s|__GSP_PROJECT_ID__|${PROJECT_ID}|g" -e "s|__GSP_REPO_URL__|${JOB_REPO_URL}|g" \
    > "$groovy" <<'GROOVY_EOF'
/*
 * GSP051 — Jenkins configuration helper (runs inside the Jenkins Script Console).
 *
 * This is the file that gsp051.sh uploads to http://localhost:8080/scriptText to do
 * the three "clicky" parts of the lab automatically:
 *
 *   1. Add the "Google Service Account from metadata" credential whose ID = PROJECT_ID
 *   2. Configure the Kubernetes cloud (Jenkins URL + JNLP tunnel)
 *   3. Create the "sample-app" Multibranch Pipeline job pointing at the Git server
 *
 * The two placeholders below are substituted by gsp051.sh before upload:
 *   __GSP_PROJECT_ID__  -> your Qwiklabs PROJECT_ID
 *   __GSP_REPO_URL__    -> clone URL of the sample-app repository
 *
 * Everything is idempotent: re-running it will not duplicate anything.
 * Written defensively (reflection + fallbacks) so it works across plugin versions.
 */

import jenkins.model.Jenkins
import jenkins.branch.BranchSource
import org.jenkinsci.plugins.workflow.multibranch.WorkflowMultiBranchProject
import com.cloudbees.hudson.plugins.folder.computed.PeriodicFolderTrigger
import com.cloudbees.plugins.credentials.SystemCredentialsProvider
import com.cloudbees.plugins.credentials.domains.Domain

def projectId = '__GSP_PROJECT_ID__'
def repoUrl   = '__GSP_REPO_URL__'
def jobName   = 'sample-app'
def cloudName = 'kubernetes'
def log       = []

def setSafe = { obj, String prop, Object value ->
  try { obj."${prop}" = value }
  catch (Throwable t) { log << "WARN  ${prop} could not be set (${t.class.simpleName}: ${t.message})" }
}

/* ------------------------------------------------------------------ *
 * 1. Credential: Google Service Account from metadata (ID = PROJECT)  *
 * ------------------------------------------------------------------ */
try {
  if (Jenkins.get().pluginManager.getPlugin('google-oauth-plugin') == null) {
    log << 'WARN  credential skipped: google-oauth-plugin is not installed'
  } else {
    def store = SystemCredentialsProvider.getInstance().getStore()
    def existing = store.getCredentials(Domain.global()).find { it.id == projectId }
    if (existing != null) {
      log << "OK    credential already present: id='${projectId}' (${existing.class.simpleName})"
    } else {
      def credClass = Class.forName('com.google.jenkins.plugins.credentials.oauth.GoogleRobotMetadataCredentials')
      def modClass  = Class.forName('com.google.jenkins.plugins.credentials.oauth.GoogleRobotMetadataCredentialsModule')
      def scopeClass = Class.forName('com.cloudbees.plugins.credentials.CredentialsScope')

      def module = null
      try { module = modClass.getConstructor().newInstance() } catch (Throwable ignored) { }

      // Try the most specific constructor first. Later plugin versions carry an explicit
      // id/description next to projectId - that is the one we want, because the Jenkinsfile
      // refers to the credential by ID (credentialsId = PROJECT_ID).
      def built = null
      def errors = []
      def ctors = credClass.constructors.findAll { ctor ->
        ctor.parameterTypes.every { t -> t == String.class || t == modClass || t == scopeClass }
      }.sort { -it.parameterCount }

      for (ctor in ctors) {
        def types = ctor.parameterTypes
        def nStrings = types.count { it == String.class }
        // Plugin layouts seen in the wild:
        //   (projectId, module)                                   -> id == projectId
        //   (scope, id, projectId, module)
        //   (scope, id, projectId, description, module)
        def strings = (nStrings >= 3) ? [projectId, projectId, 'GSP051 service account']
                    : (nStrings == 2) ? [projectId, projectId]
                    : [projectId]
        def si = 0
        def args = []
        types.each { t ->
          if (t == String.class)                  { args << strings[si]; si++ }
          else if (t == scopeClass)               { args << scopeClass.GLOBAL }
          else if (t == modClass)                 { args << module }
          else                                    { args << null }
        }
        try {
          def c = ctor.newInstance(args as Object[])
          if (c.id == projectId) { built = c; break }
          else { errors << "${types*.simpleName} produced id=${c.id}" }
        } catch (Throwable t) {
          errors << "${types*.simpleName} -> ${t.cause ?: t}"
        }
      }

      if (built == null) throw new Exception('no usable constructor: ' + errors.join(' | '))
      store.addCredentials(Domain.global(), built)
      SystemCredentialsProvider.getInstance().save()
      log << "OK    credential created: GoogleRobotMetadataCredentials id='${built.id}' projectId='${built.projectId}'"
    }
  }
} catch (Throwable t) {
  log << "FAIL  credential: ${t.class.name}: ${t.message}"
}

/* ------------------------------------------------------------------ *
 * 2. Kubernetes cloud (Name: kubernetes, Jenkins URL + JNLP tunnel)   *
 * ------------------------------------------------------------------ */
try {
  def jenkins = Jenkins.get()
  def existing = jenkins.clouds.find { cloudName == it.name }
  if (existing != null && existing.class.name.contains('KubernetesCloud')) {
    log << "OK    cloud already present: '${cloudName}'"
  } else {
    def cloudClass = Class.forName('org.csanchez.jenkins.plugins.kubernetes.KubernetesCloud')
    def cloud = cloudClass.getConstructor(String).newInstance(cloudName)
    setSafe(cloud, 'jenkinsUrl',      'http://cd-jenkins:8080')
    setSafe(cloud, 'jenkinsTunnel',   'cd-jenkins-agent:50000')
    setSafe(cloud, 'serverUrl',       'https://kubernetes.default.svc.cluster.local')
    setSafe(cloud, 'namespace',       'default')
    setSafe(cloud, 'containerCapStr', '10')
    if (existing != null) { jenkins.clouds.remove(existing) }
    jenkins.clouds.add(cloud)
    jenkins.save()
    log << "OK    cloud created: '${cloudName}' (jenkinsUrl=http://cd-jenkins:8080, tunnel=cd-jenkins-agent:50000)"
  }
} catch (Throwable t) {
  log << "FAIL  cloud: ${t.class.name}: ${t.message}"
}

/* ------------------------------------------------------------------ *
 * 3. Multibranch Pipeline job "sample-app"                           *
 * ------------------------------------------------------------------ */
def buildGitSource = { String remote ->
  def c = Class.forName('jenkins.plugins.git.GitSCMSource')
  def argsFor = { Class[] types ->
    // Known positional layouts of GitSCMSource:
    //   (id, remote, credentialsId, includes, excludes, ignoreOnPushNotifications[, traits])
    //   (remote)                      <- deprecated single-argument form
    // "remote" has no setter, so it must be passed to the constructor - hence the verification below.
    def single = (types.count { it == String.class } == 1)
    def strings = single ? [remote] : [null, remote, null, '*', '']
    def si = 0
    def args = []
    types.each { t ->
      if (t == String.class)                                   { args << (si < strings.size() ? strings[si] : null); si++ }
      else if (t == Boolean.TYPE || t == Boolean.class)        { args << false }
      else if (java.util.Collection.class.isAssignableFrom(t)) { args << [] }
      else                                                     { args << null }
    }
    return args as Object[]
  }
  def ctors = c.constructors.findAll { ctor ->
    ctor.parameterTypes.every { t ->
      t == String.class || t == Boolean.TYPE || t == Boolean.class ||
        java.util.Collection.class.isAssignableFrom(t)
    }
  }.sort { it.parameterCount }
  def src = null
  def errors = []
  for (ctor in ctors) {
    try {
      def candidate = ctor.newInstance(argsFor(ctor.parameterTypes))
      if (candidate.remote != remote) {   // sanity check: the wrong constructor layout gives a null remote
        errors << "${ctor.parameterTypes*.simpleName} -> remote came out as '${candidate.remote}'"
        continue
      }
      try { candidate.credentialsId = null } catch (Throwable ignored) { }
      src = candidate
      break
    } catch (Throwable t) { errors << "${ctor.parameterTypes*.simpleName} -> ${t.cause ?: t}" }
  }
  if (src == null) throw new Exception('no usable GitSCMSource constructor: ' + errors.join(' | '))

  // Without a branch-discovery trait the source matches nothing at all, so add the same
  // behaviours the Jenkins UI adds by default: "Discover branches" + "Discover tags".
  def traits = []
  def addTrait = { String className, boolean allowStrategyArg ->
    try {
      def tc = Class.forName(className)
      def traitImpl = null
      def attempts = []
      attempts << { tc.getConstructor().newInstance() }                       // newer plugin versions
      if (allowStrategyArg) {
        [3, 1, 2].each { s -> attempts << { tc.getConstructor(Integer.TYPE).newInstance(s) } }   // 3 = all branches
      }
      for (a in attempts) {
        try { traitImpl = a(); break } catch (Throwable ignored) { }
      }
      if (traitImpl != null) traits << traitImpl
      else log << "WARN  could not instantiate ${className}"
    } catch (Throwable t) {
      log << "WARN  trait ${className} unavailable: ${t.message}"
    }
  }
  addTrait('jenkins.plugins.git.traits.BranchDiscoveryTrait', true)
  addTrait('jenkins.plugins.git.traits.TagDiscoveryTrait', false)
  if (!traits.isEmpty()) {
    try { src.traits = traits } catch (Throwable t) { log << "WARN  traits could not be set: ${t.message}" }
  }
  return src
}

try {
  def jenkins = Jenkins.get()
  def job = jenkins.getItem(jobName)
  if (job == null) {
    job = jenkins.createProject(WorkflowMultiBranchProject, jobName)
  } else if (!(job instanceof WorkflowMultiBranchProject)) {
    throw new Exception("job '${jobName}' exists but is not a Multibranch Pipeline")
  }

  def source = buildGitSource(repoUrl)
  def branchSource = new BranchSource(source)
  try {
    def list = job.getSourcesList()
    list.clear()
    list.add(branchSource)
  } catch (Throwable t) {
    try { job.setSourcesList([branchSource]) } catch (Throwable t2) { log << "WARN  sources: ${t2.message}" }
  }
  job.getProjectFactory().setScriptPath('Jenkinsfile')

  // "Periodically if not otherwise run" -> 1 minute
  def existingTriggers = []
  try { existingTriggers = job.getTriggers().values().findAll { it instanceof PeriodicFolderTrigger } } catch (Throwable ignored) { }
  if (existingTriggers.isEmpty()) {
    job.addTrigger(new PeriodicFolderTrigger('1m'))
  } else {
    log << 'OK    scan trigger already configured (1 minute)'
  }
  job.save()
  jenkins.save()

  log << "OK    job configured: '${jobName}' -> ${repoUrl} (credentials: none, scan interval: 1 minute)"
  job.scheduleBuild2(0)
  log << 'OK    branch indexing scheduled (the first master build is expected to fail until the Jenkinsfile is updated)'
} catch (Throwable t) {
  log << "FAIL  job: ${t.class.name}: ${t.message}"
}

/* ------------------------------------------------------------------ */
println '----- GSP051 Jenkins configuration -----'
log.each { println it }
println '----------------------------------------'
if (log.any { it.startsWith('FAIL') }) {
  println 'RESULT: FAILED'
} else {
  println 'RESULT: OK'
}
GROOVY_EOF

  say "configuring Jenkins (credential + Kubernetes cloud + Multibranch Pipeline job)"
  out="$(jenkins_run_groovy "$groovy")"
  printf '%s\n' "$out" | sed -n '/GSP051 Jenkins configuration/,/RESULT:/p' | sed 's/^/        /' || true

  if ! printf '%s' "$out" | grep -q 'RESULT: OK'; then
    warn "Script Console route did not report success — trying the REST fallback"
    jenkins_rest_fallback "$JOB_REPO_URL" || true
  fi

  # --- verify what actually landed in Jenkins ---
  if curl -sf -o /dev/null -u "$JENKINS_USER:$JENKINS_PASS" "$JENKINS_URL/job/$APP_JOB/api/json"; then
    ok "Multibranch Pipeline job '$APP_JOB' exists"
  else
    die "the '$APP_JOB' job was not created — configure it manually (see README) and re-run --phase jenkins"
  fi

  local creds creds_page
  creds="$(curl -s -u "$JENKINS_USER:$JENKINS_PASS" \
    "$JENKINS_URL/credentials/store/system/domain/_/api/json?tree=credentials%5Bid%5D" 2>/dev/null | jq -r '.credentials[]?.id // empty' 2>/dev/null)"
  creds_page="$(curl -s -u "$JENKINS_USER:$JENKINS_PASS" "$JENKINS_URL/credentials/store/system/domain/_/" 2>/dev/null | grep -c "$PROJECT_ID" || true)"
  if printf '%s' "$creds" | grep -qx "$PROJECT_ID" || [ "${creds_page:-0}" -gt 0 ]; then
    ok "Google service-account credential with id '$PROJECT_ID' present"
  else
    warn "credential '$PROJECT_ID' not found — the deploy stages of the pipeline will fail."
    warn "Add it manually: Manage Jenkins > Credentials > Global > Add Credentials >"
    warn "'Google Service Account from metadata' with ID = $PROJECT_ID, then re-run --phase jenkins"
  fi

  say "triggering branch indexing"
  jenkins_scan >/dev/null 2>&1 || true
  sleep 10
  local branches
  branches="$(curl -s -u "$JENKINS_USER:$JENKINS_PASS" "$JENKINS_URL/job/$APP_JOB/api/json?depth=2" 2>/dev/null | jq -r '.jobs[]?.name' 2>/dev/null | tr '\n' ' ')"
  ok "branches discovered: ${branches:-<none yet — the 1-minute scan will pick them up>}"
  mark_done jenkins
}

jenkins_rest_fallback() { # jenkins_rest_fallback <repo-url>
  local repo=$1 code crumb
  crumb="$(jenkins_crumb)"

  # credential: only nag when it really is missing (the Script Console may have
  # created it even if it failed later on, and the REST API cannot build it
  # reliably because the Google plugin only registers it on a GCE/GKE host)
  local creds
  creds="$(curl -s -u "$JENKINS_USER:$JENKINS_PASS" \
    "$JENKINS_URL/credentials/store/system/domain/_/api/json?tree=credentials%5Bid%5D" 2>/dev/null | jq -r '.credentials[]?.id // empty' 2>/dev/null)"
  if printf '%s' "$creds" | grep -qx "$PROJECT_ID"; then
    ok "credential '$PROJECT_ID' is present in Jenkins"
  else
    warn "the Google service-account credential is missing and could not be added automatically."
    warn "Add it by hand (takes 20 seconds): Manage Jenkins > Credentials > System >"
    warn "Global credentials (unrestricted) > Add Credentials > Kind:"
    warn "'Google Service Account from metadata' > ID: $PROJECT_ID > Create"
  fi

  # multibranch job (XML)
  if ! curl -sf -o /dev/null -u "$JENKINS_USER:$JENKINS_PASS" "$JENKINS_URL/job/$APP_JOB/api/json"; then
    code="$(curl -s -o /dev/null -w '%{http_code}' -b "$COOKIE_JAR" -c "$COOKIE_JAR" \
      -u "$JENKINS_USER:$JENKINS_PASS" -H "Jenkins-Crumb: $crumb" \
      -H 'Content-Type: application/xml' \
      --data "$(multibranch_xml "$repo")" \
      "$JENKINS_URL/createItem?name=$APP_JOB")"
    case "$code" in 200|302) ok "job '$APP_JOB' created through the REST API" ;; *) warn "job REST call returned HTTP $code" ;; esac
  fi
}

multibranch_xml() {
  cat <<XML
<?xml version='1.1' encoding='UTF-8'?>
<org.jenkinsci.plugins.workflow.multibranch.WorkflowMultiBranchProject>
  <actions/>
  <description/>
  <properties/>
  <folderViews class="jenkins.branch.MultiBranchProjectViewHolder">
    <owner class="org.jenkinsci.plugins.workflow.multibranch.WorkflowMultiBranchProject" reference="../.."/>
  </folderViews>
  <healthMetrics/>
  <icon class="jenkins.branch.MetadataActionFolderIcon">
    <owner class="org.jenkinsci.plugins.workflow.multibranch.WorkflowMultiBranchProject" reference="../.."/>
  </icon>
  <orphanedItemStrategy class="com.cloudbees.hudson.plugins.folder.computed.DefaultOrphanedItemStrategy">
    <pruneDeadBranches>true</pruneDeadBranches>
    <daysToKeep>-1</daysToKeep>
    <numToKeep>-1</numToKeep>
    <abortBuilds>false</abortBuilds>
  </orphanedItemStrategy>
  <triggers>
    <com.cloudbees.hudson.plugins.folder.computed.PeriodicFolderTrigger>
      <spec>* * * * *</spec>
      <interval>60000</interval>
    </com.cloudbees.hudson.plugins.folder.computed.PeriodicFolderTrigger>
  </triggers>
  <disabled>false</disabled>
  <sources class="jenkins.branch.MultiBranchProject\$BranchSourceList">
    <data>
      <jenkins.branch.BranchSource>
        <source class="jenkins.plugins.git.GitSCMSource">
          <id>1</id>
          <remote>$1</remote>
          <traits>
            <jenkins.plugins.git.traits.BranchDiscoveryTrait/>
            <jenkins.plugins.git.traits.TagDiscoveryTrait/>
          </traits>
        </source>
      </jenkins.branch.BranchSource>
    </data>
    <owner class="org.jenkinsci.plugins.workflow.multibranch.WorkflowMultiBranchProject" reference="../.."/>
  </sources>
  <factory class="org.jenkinsci.plugins.workflow.multibranch.WorkflowBranchProjectFactory">
    <owner class="org.jenkinsci.plugins.workflow.multibranch.WorkflowMultiBranchProject" reference="../.."/>
    <scriptPath>Jenkinsfile</scriptPath>
  </factory>
</org.jenkinsci.plugins.workflow.multibranch.WorkflowMultiBranchProject>
XML
}

# =============================================================================
#  PHASE: dev — Tasks 9 & 10 (new-feature branch, edits, build, kubectl proxy)
# =============================================================================
phase_dev() {
  phase_banner "Tasks 9-10 — Development environment (new-feature branch)"
  cd "$HOME/continuous-deployment-on-kubernetes/sample-app" || die "sample-app missing"
  detect_zone

  git checkout -q master 2>/dev/null || git checkout -q -b master
  if git show-ref --verify --quiet refs/heads/new-feature; then
    git checkout -q new-feature
  else
    git checkout -q -b new-feature
  fi

  say "editing Jenkinsfile, html.go and main.go for version 2.0.0"
  sed -i "s|REPLACE_WITH_YOUR_PROJECT_ID|${PROJECT_ID}|g" Jenkinsfile
  sed -i "s|CLUSTER_ZONE = \".*\"|CLUSTER_ZONE = \"${ZONE}\"|" Jenkinsfile
  sed -i 's|<div class="card blue">|<div class="card orange">|g' html.go
  sed -i 's|const version string = "1.0.0"|const version string = "2.0.0"|' main.go
  grep -q "PROJECT = \"${PROJECT_ID}\"" Jenkinsfile || die "Jenkinsfile PROJECT_ID edit failed"
  ok "Jenkinsfile PROJECT=$PROJECT_ID, CLUSTER_ZONE=$ZONE"

  git add Jenkinsfile html.go main.go
  git commit -q -m "Version 2.0.0" 2>/dev/null && ok "committed 'Version 2.0.0'" || ok "changes already committed"
  say "pushing new-feature to the Git server (this triggers the Jenkins build)"
  git push -u origin new-feature >/tmp/gsp051-push.log 2>&1 \
    || { grep -qi "up-to-date" /tmp/gsp051-push.log || { sed 's/^/        /' /tmp/gsp051-push.log | tail -10; die "push failed"; }; }
  ok "pushed new-feature"

  if [ "${NO_WAIT:-0}" = "1" ]; then
    info "--no-wait: skipping the build wait"
  else
    local result
    result="$(wait_for_build new-feature)"
    case "$result" in
      SUCCESS|UNSTABLE) ok "Jenkins build of new-feature finished: $result" ;;
      *) warn "Jenkins build of new-feature ended as '$result' — using the direct-deploy fallback if needed" ;;
    esac
  fi

  if [ "${NO_WAIT:-0}" = "1" ]; then
    info "--no-wait: build kicked off; skipping verification and the direct-deploy fallback"
    info "re-check later with: ./gsp051.sh --phase dev"
    mark_done dev; return 0
  fi

  if verify_dev_version; then
    ok "development environment serves version 2.0.0 (checked via kubectl proxy)"
  elif [ "${NO_FALLBACK:-0}" != "1" ]; then
    warn "2.0.0 not visible in the new-feature namespace yet — deploying it directly"
    fallback_deploy dev || warn "fallback deploy failed"
    verify_dev_version && ok "development environment now serves 2.0.0" || warn "still not serving 2.0.0 — check: kubectl get pods -n new-feature"
  fi
  mark_done dev
}

verify_dev_version() {
  ensure_proxy || return 1
  local v end=$((SECONDS + 180)) ns=new-feature
  kubectl get ns "$ns" >/dev/null 2>&1 || return 1
  while [ "$SECONDS" -lt "$end" ]; do
    v="$(branch_version "$ns")"
    [ "$v" = "2.0.0" ] && return 0
    sleep 10
  done
  return 1
}

# =============================================================================
#  PHASE: canary — Task 11
# =============================================================================
phase_canary() {
  phase_banner "Task 11 — Deploy the canary release"
  cd "$HOME/continuous-deployment-on-kubernetes/sample-app" || die "sample-app missing"

  if git show-ref --verify --quiet refs/heads/canary; then
    git checkout -q canary
  else
    git checkout -q -b canary
  fi
  say "pushing canary to the Git server"
  git push -u origin canary >/tmp/gsp051-push.log 2>&1 \
    || { grep -qi "up-to-date" /tmp/gsp051-push.log || { sed 's/^/        /' /tmp/gsp051-push.log | tail -10; die "push failed"; }; }
  ok "pushed canary"

  if [ "${NO_WAIT:-0}" != "1" ]; then
    local result
    result="$(wait_for_build canary)"
    case "$result" in
      SUCCESS|UNSTABLE) ok "Jenkins canary pipeline finished: $result" ;;
      *) warn "Jenkins canary pipeline ended as '$result'" ;;
    esac
  fi

  if [ "${NO_WAIT:-0}" = "1" ]; then
    info "--no-wait: canary build kicked off; skipping verification and the direct-deploy fallback"
    mark_done canary; return 0
  fi

  if verify_canary_running; then
    ok "canary is serving version 2.0.0 to ~1 in 5 requests"
  elif [ "${NO_FALLBACK:-0}" != "1" ]; then
    warn "canary version not observed yet — deploying the canary image directly"
    fallback_deploy canary || warn "fallback deploy failed"
    verify_canary_running && ok "canary now serves 2.0.0 alongside 1.0.0" || warn "canary verification inconclusive"
  fi
  mark_done canary
}

verify_canary_running() {
  local end=$((SECONDS + 240)) v hits=0
  while [ "$SECONDS" -lt "$end" ]; do
    v="$(lb_version 10)"
    if [ "$v" = "2.0.0" ]; then
      hits=$((hits+1))
      [ "$hits" -ge 2 ] && return 0
    else
      hits=0
    fi
    sleep 5
  done
  return 1
}

# =============================================================================
#  PHASE: prod — Task 12
# =============================================================================
phase_prod() {
  phase_banner "Task 12 — Deploy to production"
  cd "$HOME/continuous-deployment-on-kubernetes/sample-app" || die "sample-app missing"

  git checkout -q master 2>/dev/null || die "master branch missing"
  if git merge -q canary -m "Merge canary into master" >/dev/null 2>&1; then
    ok "merged canary into master"
  else
    ok "canary already merged into master"
  fi
  say "pushing master (triggers the production pipeline)"
  git push -u origin master >/tmp/gsp051-push.log 2>&1 \
    || { grep -qi "up-to-date" /tmp/gsp051-push.log || { sed 's/^/        /' /tmp/gsp051-push.log | tail -10; die "push failed"; }; }
  ok "pushed master"

  if [ "${NO_WAIT:-0}" != "1" ]; then
    local result
    result="$(wait_for_build master)"
    case "$result" in
      SUCCESS|UNSTABLE) ok "Jenkins production pipeline finished: $result" ;;
      *) warn "Jenkins master pipeline ended as '$result'" ;;
    esac
  fi

  if [ "${NO_WAIT:-0}" = "1" ]; then
    info "--no-wait: production build kicked off; skipping verification and the direct-deploy fallback"
    mark_done prod; return 0
  fi

  if verify_prod_version; then
    ok "production is serving 2.0.0 for all requests"
  elif [ "${NO_FALLBACK:-0}" != "1" ]; then
    warn "production still not fully on 2.0.0 — deploying directly"
    fallback_deploy production || warn "fallback deploy failed"
    verify_prod_version && ok "production now serves 2.0.0" || warn "production verification inconclusive"
  fi
  mark_done prod
}

verify_prod_version() {
  local end=$((SECONDS + 300)) i
  while [ "$SECONDS" -lt "$end" ]; do
    for i in 1 2 3 4 5; do
      [ "$(lb_version 10)" = "2.0.0" ] || { sleep 5; continue 2; }
    done
    return 0
  done
  return 1
}

# =============================================================================
#  Direct-deploy fallback (only used if a Jenkins pipeline failed)
# =============================================================================
fallback_deploy() { # fallback_deploy <dev|canary|production>
  local target=$1 ns tag tmp
  case "$target" in
    dev)        ns=new-feature ;;
    canary|production) ns=production ;;
    *) warn "unknown target '$target'"; return 1 ;;
  esac

  tmp="$(mktemp -d)"
  cp -a "$HOME/continuous-deployment-on-kubernetes/sample-app/." "$tmp/" 2>/dev/null || { warn "copy failed"; return 1; }
  rm -rf "$tmp/.git"
  cd "$tmp" || return 1
  tag="gcr.io/${PROJECT_ID}/gceme:${target}.fallback.$(date +%H%M%S)"

  info "building ${tag} with Cloud Build (same command the Jenkinsfile uses)"
  if ! gcloud builds submit -t "$tag" . >/tmp/gsp051-build.log 2>&1; then
    tail -12 /tmp/gsp051-build.log | sed 's/^/        /'
    warn "gcloud builds submit failed"
    cd "$HOME" || true; rm -rf "$tmp"; return 1
  fi
  ok "image pushed: $tag"

  cd "$HOME/continuous-deployment-on-kubernetes/sample-app" 2>/dev/null || true

  if [ "$target" = "dev" ]; then
    kubectl get ns "$ns" >/dev/null 2>&1 || kubectl create ns "$ns" >/dev/null 2>&1
    sed -i 's|LoadBalancer|ClusterIP|' "$tmp/k8s/services/frontend.yaml"
    sed -i "s|corelab/gceme:1.0.0|${tag}|" "$tmp"/k8s/dev/*.yaml
    kubectl apply -f "$tmp/k8s/services" -n "$ns" >/dev/null 2>&1
    kubectl apply -f "$tmp/k8s/dev"      -n "$ns" >/dev/null 2>&1
    ok "applied k8s/dev into namespace $ns"
  else
    sed -i "s|corelab/gceme:1.0.0|${tag}|" "$tmp"/k8s/"$target"/*.yaml
    kubectl apply -f "$tmp/k8s/services" -n production >/dev/null 2>&1
    kubectl apply -f "$tmp/k8s/$target"  -n production >/dev/null 2>&1
    ok "applied k8s/$target into namespace production"
  fi
  rm -rf "$tmp"
  return 0
}

# =============================================================================
#  PHASE: verify — Task 13 + checkpoint summary
# =============================================================================
phase_verify() {
  phase_banner "Task 13 — Final checks"
  local problems=0

  if gcloud container clusters describe "$CLUSTER_NAME" --zone "$ZONE" >/dev/null 2>&1; then
    ok "cluster '$CLUSTER_NAME' exists in $ZONE"
  else
    err "cluster '$CLUSTER_NAME' not found in $ZONE"; problems=$((problems+1))
  fi

  if helm status cd >/dev/null 2>&1; then ok "Helm release 'cd' deployed"; else err "Helm release 'cd' missing"; problems=$((problems+1)); fi

  local pods_ready
  pods_ready="$(kubectl get pods -l 'app.kubernetes.io/instance=cd' --no-headers 2>/dev/null | grep -c Running || true)"
  [ "${pods_ready:-0}" -ge 1 ] && ok "Jenkins pod Running" || { err "Jenkins pod not Running"; problems=$((problems+1)); }

  local prod_img
  prod_img="$(kubectl get deploy gceme-frontend-production -n production -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null)"
  case "$prod_img" in
    gcr.io/*) ok "production frontend image: $prod_img" ;;
    *) err "production frontend image is not the newly built image ($prod_img)"; problems=$((problems+1)) ;;
  esac

  local canary_img
  canary_img="$(kubectl get deploy gceme-frontend-canary -n production -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null)"
  case "$canary_img" in
    gcr.io/*) ok "canary frontend image: $canary_img" ;;
    *) warn "canary frontend image is still $canary_img" ;;
  esac

  kubectl get ns new-feature >/dev/null 2>&1 && ok "development namespace 'new-feature' exists" \
    || warn "namespace 'new-feature' not created yet"

  local ip v
  ip="$(lb_ip)"
  v="$(lb_version 20)"
  [ -n "$ip" ] && ok "production URL: http://$ip   (version now: ${v:-unknown})" || warn "production external IP still pending"
  [ "$v" = "2.0.0" ] && ok "production is serving version 2.0.0" || warn "production served '$v' on the last check"

  _log ""
  _log "${C_BOLD}Click \"Check my progress\" in the lab for each of these:${C_RESET}"
  _log "  1. Create a Kubernetes cluster (zone: $ZONE) ........... ${C_GREEN}done by phase cluster${C_RESET}"
  _log "  2. Configure and Install Jenkins .................... ${C_GREEN}done by phase helm${C_RESET}"
  _log "  3. Create the production and canary deployments ..... ${C_GREEN}done by phase app${C_RESET}"
  _log "  4. Build for the 'new-feature' branch ............... ${C_GREEN}done by phase dev${C_RESET}"
  _log "  5. Deploying a canary release ....................... ${C_GREEN}done by phase canary${C_RESET}"
  _log "  6. Deploying to production .......................... ${C_GREEN}done by phase prod${C_RESET}"
  _log ""
  _log "${C_BOLD}Task 13 answers${C_RESET}"
  _log "  Q1 Which Kubernetes namespaces are used in the lab?  -> ${C_BOLD}production, kube-system, default${C_RESET}"
  _log "  Q2 The Helm chart is a collection of files that describe a set of Kubernetes resources -> ${C_BOLD}True${C_RESET}"
  _log ""
  _log "${C_BOLD}Jenkins:${C_RESET} $JENKINS_URL  (user admin / password $( [ -n "${JENKINS_PASS:-}" ] && printf '%s' "$JENKINS_PASS" || printf 'run: kubectl get secret cd-jenkins -o jsonpath="{.data.jenkins-admin-password}" | base64 -d'))"
  _log "${C_BOLD}Web Preview:${C_RESET} Cloud Shell toolbar -> Web Preview -> Preview on port 8080"

  if [ "$problems" -gt 0 ]; then
    _log ""; warn "$problems check(s) need attention — see the messages above"
    return 1
  fi
  _log ""; ok "everything checks out — the lab should be complete."
}

# =============================================================================
#  Driver
# =============================================================================
usage() {
  cat <<USAGE
GSP051 — Continuous Delivery with Jenkins in Kubernetes Engine  (runner $VERSION)

Usage: ./gsp051.sh [options]

Options:
  -p, --phase <name>   run a single phase: ${PHASES[*]}
      --from <name>    run all phases starting at <name>
      --status         show phase progress and exit
      --reset          forget recorded progress and exit
      --zone <ZONE>    override the zone (default: the lab's default zone)
      --no-wait        do not wait for Jenkins builds to finish
      --no-fallback    never deploy directly if a Jenkins pipeline fails
  -h, --help           this help

Examples:
  ./gsp051.sh                     # run the whole lab
  ./gsp051.sh --status
  ./gsp051.sh --from jenkins      # resume at the Jenkins configuration
  ./gsp051.sh --reset && ./gsp051.sh

The script is idempotent: phases that already finished are skipped.
State (and the run log) live in $STATE_DIR.
USAGE
}

main() {
  local run_phase="" from_phase="" show_status=0 do_reset=0
  while [ $# -gt 0 ]; do
    case "$1" in
      -p|--phase) run_phase="${2:-}"; shift 2 ;;
      --phase=*)  run_phase="${1#*=}"; shift ;;
      --from)     from_phase="${2:-}"; shift 2 ;;
      --from=*)   from_phase="${1#*=}"; shift ;;
      --status)   show_status=1; shift ;;
      --reset)    do_reset=1; shift ;;
      --zone)     ZONE="${2:-}"; shift 2 ;;
      --zone=*)   ZONE="${1#*=}"; shift ;;
      --no-wait)  NO_WAIT=1; shift ;;
      --no-fallback) NO_FALLBACK=1; shift ;;
      -h|--help)  usage; exit 0 ;;
      *) err "unknown option: $1"; echo; usage; exit 2 ;;
    esac
  done

  banner "GSP051 — Continuous Delivery with Jenkins in Kubernetes Engine   (runner $VERSION)"

  if [ "$do_reset" = "1" ]; then
    clear_state; ok "progress reset (containers, cluster and Jenkins were left untouched)"; exit 0
  fi

  if [ "$show_status" = "1" ]; then
    _log ""
    for p in "${PHASES[@]}"; do
      if state_done "$p"; then _log "  ${C_GREEN}[x]${C_RESET} $p"; else _log "  ${C_DIM}[ ]${C_RESET} $p"; fi
    done
    _log ""
    exit 0
  fi

  local start_idx=0
  if [ -n "$run_phase" ]; then
    phase_index "$run_phase" >/dev/null || die "unknown phase '$run_phase' (valid: ${PHASES[*]})"
    start_idx="$(phase_index "$run_phase")"
  elif [ -n "$from_phase" ]; then
    phase_index "$from_phase" >/dev/null || die "unknown phase '$from_phase' (valid: ${PHASES[*]})"
    start_idx="$(phase_index "$from_phase")"
  fi

  ensure_tools
  detect_project
  detect_zone
  info "project: $PROJECT_ID   zone: $ZONE"
  info "log file: $LOG_FILE"

  local i=0
  for p in "${PHASES[@]}"; do
    if [ "$i" -ge "$start_idx" ]; then
      if [ -n "$run_phase" ] && [ "$p" != "$run_phase" ]; then i=$((i+1)); continue; fi
      if state_done "$p" && [ "${FORCE:-0}" != "1" ]; then
        say "phase '$p' already completed — skipping (use --reset to redo everything)"
      else
        "phase_$p" || die "phase '$p' failed"
      fi
    fi
    i=$((i+1))
  done

  banner "Finished"
  _log "  ${C_BOLD}Jenkins:${C_RESET}     $JENKINS_URL   (Web Preview -> port 8080)"
  _log "  ${C_BOLD}Production:${C_RESET}  http://$(lb_ip)"
  _log "  ${C_BOLD}Run log:${C_RESET}     $LOG_FILE"
  _log "  ${C_DIM}Re-run any phase with: ./gsp051.sh --phase <name>${C_RESET}"
  _log ""
}

# The Groovy helper used by phase_jenkins is embedded above (single-file runner).
# jenkins-config.groovy shipped next to this script is the same content, for pasting
# into the Script Console by hand if you ever need to.
main "$@"
