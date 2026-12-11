#!/bin/bash
# GSP345: Build Infrastructure with Terraform on Google Cloud - Challenge Lab
# Usage:
#   bash gsp345.sh          # run or resume from last completed task
#   bash gsp345.sh --reset  # clear saved answers and progress

set -uo pipefail

SCRIPT_PATH=$(readlink -f "$0")
WORKDIR="$HOME/tf-challenge"
VARS_FILE="$WORKDIR/.lab_vars"
PROGRESS_FILE="$WORKDIR/.lab_done"

if [ "${1:-}" = "--reset" ]; then
  rm -f "$VARS_FILE" "$PROGRESS_FILE"
  echo "Cleared saved lab variables and progress."
fi

# ---------- project detection ----------
PROJECT_ID=$(gcloud config get-value project 2>/dev/null || true)
if [ -z "$PROJECT_ID" ] || [ "$PROJECT_ID" = "(unset)" ]; then
  PROJECT_ID="${DEVSHELL_PROJECT_ID:-}"
fi
if [ -z "$PROJECT_ID" ]; then
  read -r -p "Enter your GCP Project ID from the lab panel: " PROJECT_ID
  PROJECT_ID=$(echo "$PROJECT_ID" | xargs)
fi
[ -z "$PROJECT_ID" ] && { echo "ERROR: Project ID is required."; exit 1; }
gcloud config set project "$PROJECT_ID" >/dev/null 2>&1 || true
export GOOGLE_CLOUD_PROJECT="$PROJECT_ID"
echo "Project: $PROJECT_ID"

mkdir -p "$WORKDIR/modules/instances" "$WORKDIR/modules/storage"
cd "$WORKDIR" || exit 1

[ -f "$VARS_FILE" ] && . "$VARS_FILE"
DONE=$(cat "$PROGRESS_FILE" 2>/dev/null || echo 0)
DONE=${DONE:-0}

ask() {
  local ans
  read -r -p "$1 [$2]: " ans
  ans=$(echo "${ans:-$2}" | xargs)
  printf -v "$3" '%s' "$ans"
}

ask_req() {
  local ans=""
  while [ -z "$ans" ]; do
    read -r -p "$1 [$2]: " ans
    ans=$(echo "${ans:-$2}" | xargs)
    [ -z "$ans" ] && echo "  -> Required value. Copy it from the lab instructions."
  done
  printf -v "$3" '%s' "$ans"
}

fail() {
  echo
  echo "FAIL: $1"
  echo "Fix the issue above, then re-run: bash $SCRIPT_PATH"
  exit 1
}

mark() {
  echo "$1" > "$PROGRESS_FILE"
  DONE=$1
}

# ---------- install Terraform (lab prerequisite) ----------
find_tf() {
  TF=""
  for c in /usr/bin/terraform "$HOME/bin/terraform" $(type -ap terraform 2>/dev/null || true); do
    if [ -x "$c" ] && "$c" version 2>/dev/null | head -n 1 | grep -q '^Terraform v'; then
      TF="$c"
      return 0
    fi
  done
  return 1
}

if ! find_tf; then
  echo
  echo "=== Installing Terraform (takes ~1 minute) ==="
  cat <<'EOF' > ~/.customize_environment
# Set up HashiCorp repository and install Terraform
wget -q -O - https://apt.releases.hashicorp.com/gpg | sudo gpg --dearmor --yes -o /usr/share/keyrings/hashicorp-archive-keyring.gpg
echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/hashicorp-archive-keyring.gpg] https://apt.releases.hashicorp.com $(grep -oP '(?<=UBUNTU_CODENAME=).*' /etc/os-release || lsb_release -cs) main" | sudo tee /etc/apt/sources.list.d/hashicorp.list
sudo apt update && sudo apt install -y terraform
EOF
  bash ~/.customize_environment || true
  hash -r
fi

if ! find_tf; then
  echo "apt install failed; downloading Terraform binary directly to ~/bin..."
  mkdir -p "$HOME/bin"
  TF_VER=$(curl -fsSL https://checkpoint-api.hashicorp.com/v1/check/terraform 2>/dev/null \
    | grep -oP '"current_version":"\K[0-9.]+' || echo "1.10.5")
  curl -fsSL -o /tmp/terraform.zip \
    "https://releases.hashicorp.com/terraform/${TF_VER}/terraform_${TF_VER}_linux_amd64.zip" \
    && unzip -o -q /tmp/terraform.zip -d "$HOME/bin" \
    && chmod +x "$HOME/bin/terraform"
  export PATH="$HOME/bin:$PATH"
fi

find_tf || fail "Terraform installation failed. Install manually from Prerequisites and re-run."
terraform() { "$TF" "$@"; }
echo "Using $TF ($(terraform version | head -n 1))"

# ---------- auto-detect existing VM details ----------
DET_ZONE=$(gcloud compute instances list --filter="name=tf-instance-1" --format="value(zone.basename())" 2>/dev/null </dev/null | head -n 1 || true)
if [ -z "$DET_ZONE" ]; then
  DET_ZONE=$(gcloud config get-value compute/zone 2>/dev/null || true)
  [ "$DET_ZONE" = "(unset)" ] && DET_ZONE=""
fi
DET_REGION=""
[ -n "$DET_ZONE" ] && DET_REGION="${DET_ZONE%-*}"

DET_IMAGE=""; DET_MT1=""; DET_MT2=""
if [ -n "$DET_ZONE" ]; then
  DISK=$(gcloud compute instances describe tf-instance-1 --zone="$DET_ZONE" --format="value(disks[0].source.basename())" 2>/dev/null </dev/null || true)
  if [ -n "$DISK" ]; then
    IMG=$(gcloud compute disks describe "$DISK" --zone="$DET_ZONE" --format="value(sourceImage)" 2>/dev/null </dev/null || true)
    [ -n "$IMG" ] && DET_IMAGE="projects/${IMG#*/projects/}"
  fi
  DET_MT1=$(gcloud compute instances describe tf-instance-1 --zone="$DET_ZONE" --format="value(machineType.basename())" 2>/dev/null </dev/null || true)
  DET_MT2=$(gcloud compute instances describe tf-instance-2 --zone="$DET_ZONE" --format="value(machineType.basename())" 2>/dev/null </dev/null || true)
else
  echo "WARNING: Could not find tf-instance-1. Make sure the lab has finished provisioning."
fi

[ -z "${ORIG_MT1:-}" ] && ORIG_MT1="${DET_MT1:-e2-micro}"
[ -z "${ORIG_MT2:-}" ] && ORIG_MT2="${DET_MT2:-e2-micro}"

echo
echo "=== Enter the lab values (press ENTER to accept detected defaults) ==="
ask_req "Region      (Task 1, step 2)" "${REGION:-$DET_REGION}" REGION
ZDEF="${ZONE:-$DET_ZONE}"
case "$ZDEF" in "${REGION}"-*) ;; *) ZDEF="${REGION}-a" ;; esac
ask_req "Zone        (Task 1, step 2)" "$ZDEF" ZONE
case "$ZONE" in "${REGION}"-*) ;; *) echo "WARNING: Zone $ZONE does not match Region $REGION." ;; esac
echo "  (Press ENTER for Boot image to keep the exact disk image on tf-instance-1 and avoid VM recreation)"
ask_req "Boot image  (Task 2, step 2)" "${IMAGE:-$DET_IMAGE}" IMAGE
ask_req "Bucket name (Task 3, step 1)" "${BUCKET:-}" BUCKET
ask_req "3rd VM name (Task 4, step 3)" "${THIRD_VM:-}" THIRD_VM
ask_req "VPC name    (Task 6, step 2)" "${VPC:-}" VPC
ask     "Pause after each task to click 'Check my progress'? (y/n)" "${PAUSE:-y}" PAUSE

BUCKET=$(echo "$BUCKET" | tr 'A-Z' 'a-z')

{
  for v in REGION ZONE IMAGE BUCKET THIRD_VM VPC PAUSE ORIG_MT1 ORIG_MT2; do
    printf '%s=%q\n' "$v" "${!v}"
  done
} > "$VARS_FILE"

pause() {
  if [ "$PAUSE" = "y" ] || [ "${2:-}" = "force" ]; then
    echo
    read -r -p ">>> Click 'Check my progress' for [$1], then press ENTER to continue... " _
  fi
}

gcloud config set compute/region "$REGION" >/dev/null 2>&1 || true
gcloud config set compute/zone "$ZONE" >/dev/null 2>&1 || true

# ---------- state flags per completed task ----------
STORAGE_ON=0; BACKEND_ON=0; THIRD_ON=0; VPC_ON=0; NET_ON=0; FW_ON=0
MT1="$ORIG_MT1"; MT2="$ORIG_MT2"
[ "$DONE" -ge 3 ] && { STORAGE_ON=1; BACKEND_ON=1; }
[ "$DONE" -ge 4 ] && { MT1="e2-standard-2"; MT2="e2-standard-2"; }
[ "$DONE" -eq 4 ] && THIRD_ON=1
[ "$DONE" -ge 6 ] && { VPC_ON=1; NET_ON=1; }
[ "$DONE" -ge 7 ] && FW_ON=1

write_variables() {
  for f in variables.tf modules/instances/variables.tf modules/storage/variables.tf; do
    cat > "$f" <<EOF
variable "region" {
  description = "Region for resources"
  type        = string
  default     = "$REGION"
}

variable "zone" {
  description = "Zone for resources"
  type        = string
  default     = "$ZONE"
}

variable "project_id" {
  description = "Google Cloud Project ID"
  type        = string
  default     = "$PROJECT_ID"
}
EOF
  done
}

write_main() {
  {
    echo 'terraform {'
    if [ "$BACKEND_ON" = 1 ]; then
      cat <<EOF
  backend "gcs" {
    bucket = "$BUCKET"
    prefix = "terraform/state"
  }

EOF
    fi
    cat <<'EOF'
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 6.0"
    }
  }
}

provider "google" {
  project = var.project_id
  region  = var.region
  zone    = var.zone
}

module "instances" {
  source = "./modules/instances"
}
EOF
    if [ "$STORAGE_ON" = 1 ]; then
      cat <<'EOF'

module "storage" {
  source = "./modules/storage"
}
EOF
    fi
    if [ "$VPC_ON" = 1 ]; then
      cat <<EOF

module "vpc" {
  source  = "terraform-google-modules/network/google"
  version = "10.0.0"

  project_id   = var.project_id
  network_name = "$VPC"
  routing_mode = "GLOBAL"

  subnets = [
    {
      subnet_name   = "subnet-01"
      subnet_ip     = "10.10.10.0/24"
      subnet_region = var.region
    },
    {
      subnet_name   = "subnet-02"
      subnet_ip     = "10.10.20.0/24"
      subnet_region = var.region
    }
  ]
}
EOF
    fi
    if [ "$FW_ON" = 1 ]; then
      cat <<'EOF'

resource "google_compute_firewall" "tf-firewall" {
  name      = "tf-firewall"
  network   = module.vpc.network_self_link
  direction = "INGRESS"

  allow {
    protocol = "tcp"
    ports    = ["80"]
  }

  source_ranges = ["0.0.0.0/0"]
}
EOF
    fi
  } > main.tf
}

instance_block() {
  # instance_block RESOURCE_LABEL VM_NAME MACHINE_TYPE SUBNET
  local res_name="$1" vm_name="$2" mt="$3" sub="${4:-}"
  cat <<EOF
resource "google_compute_instance" "$res_name" {
  name         = "$vm_name"
  machine_type = "$mt"
  zone         = var.zone

  boot_disk {
    initialize_params {
      image = "$IMAGE"
    }
  }

  network_interface {
EOF
  if [ "$NET_ON" = 1 ] && [ -n "$sub" ]; then
    echo "    network    = \"$VPC\""
    echo "    subnetwork = \"$sub\""
  else
    echo "    network = \"default\""
  fi
  cat <<'EOF'
  }

  metadata_startup_script = <<-EOT
        #!/bin/bash
    EOT
  allow_stopping_for_update = true
}

EOF
}

write_instances() {
  {
    instance_block "tf-instance-1" "tf-instance-1" "$MT1" "subnet-01"
    instance_block "tf-instance-2" "tf-instance-2" "$MT2" "subnet-02"
    if [ "$THIRD_ON" = 1 ]; then
      instance_block "tf-instance-3" "$THIRD_VM" "e2-standard-2" ""
    fi
  } > modules/instances/instances.tf

  cat > modules/instances/outputs.tf <<'EOF'
output "instance_1_id" {
  value = google_compute_instance.tf-instance-1.instance_id
}

output "instance_2_id" {
  value = google_compute_instance.tf-instance-2.instance_id
}
EOF
}

write_storage() {
  cat > modules/storage/storage.tf <<EOF
resource "google_storage_bucket" "storage-bucket" {
  name                        = "$BUCKET"
  location                    = "US"
  force_destroy               = true
  uniform_bucket_level_access = true
}
EOF
  cat > modules/storage/outputs.tf <<'EOF'
output "bucket_name" {
  value = google_storage_bucket.storage-bucket.name
}
EOF
}

tf_init()  { terraform init -input=false "$@" || fail "terraform init failed"; }
tf_apply() { terraform apply -auto-approve -input=false || fail "terraform apply failed"; }

write_variables
write_main
write_instances
write_storage

[ "$DONE" -gt 0 ] && echo && echo ">>> Resuming: Tasks 1-$DONE already completed."

# ---------- TASK 1 ----------
if [ "$DONE" -lt 1 ]; then
  echo; echo "=== TASK 1: Initialize Terraform configuration ==="
  tf_init
  mark 1
fi

# ---------- TASK 2 ----------
if [ "$DONE" -lt 2 ]; then
  echo; echo "=== TASK 2: Import tf-instance-1 and tf-instance-2 ==="
  tf_init
  for n in tf-instance-1 tf-instance-2; do
    if terraform state list 2>/dev/null | grep -qx "module.instances.google_compute_instance.$n"; then
      echo "$n is already in state."
    else
      terraform import -input=false "module.instances.google_compute_instance.$n" \
        "projects/$PROJECT_ID/zones/$ZONE/instances/$n" || fail "Failed to import $n"
    fi
  done
  tf_apply
  mark 2
  pause "Task 2: Import infrastructure"
fi

# ---------- TASK 3 ----------
if [ "$DONE" -lt 3 ]; then
  echo; echo "=== TASK 3: Create bucket $BUCKET and migrate state ==="
  STORAGE_ON=1; write_main
  tf_init
  tf_apply
  BACKEND_ON=1; write_main
  terraform init -input=false -migrate-state -force-copy || fail "Failed to migrate state to gs://$BUCKET"
  mark 3
  pause "Task 3: Configure a remote backend"
fi

# ---------- TASK 4 ----------
if [ "$DONE" -lt 4 ]; then
  echo; echo "=== TASK 4: Upgrade VMs to e2-standard-2 and create $THIRD_VM ==="
  MT1="e2-standard-2"; MT2="e2-standard-2"; THIRD_ON=1; write_instances
  tf_init
  tf_apply
  mark 4
  echo
  echo "IMPORTANT: Verify Task 4 NOW before continuing! Task 5 deletes $THIRD_VM."
  pause "Task 4: Modify and update infrastructure" force
fi

# ---------- TASK 5 ----------
if [ "$DONE" -lt 5 ]; then
  echo; echo "=== TASK 5: Destroy $THIRD_VM ==="
  THIRD_ON=0; write_instances
  tf_init
  tf_apply
  mark 5
  pause "Task 5: Destroy resources"
fi

# ---------- TASK 6 ----------
if [ "$DONE" -lt 6 ]; then
  echo; echo "=== TASK 6: Create VPC $VPC + subnets and reattach VMs ==="
  VPC_ON=1; write_main
  tf_init
  tf_apply
  echo "--- Connecting tf-instance-1 -> subnet-01 and tf-instance-2 -> subnet-02 ---"
  NET_ON=1; write_instances
  tf_apply
  mark 6
  pause "Task 6: Use a module from the Registry"
fi

# ---------- TASK 7 ----------
if [ "$DONE" -lt 7 ]; then
  echo; echo "=== TASK 7: Create tf-firewall (INGRESS tcp:80 from 0.0.0.0/0) ==="
  FW_ON=1; write_main
  tf_init
  tf_apply
  mark 7
  pause "Task 7: Configure a firewall"
fi

# ---------- FINAL SELF-CHECK ----------
echo
echo "=================== SELF-CHECK ==================="
ok()  { echo "  [PASS] $1"; }
bad() { echo "  [FAIL] $1"; }

STATE=$(terraform state list 2>/dev/null || true)
for n in tf-instance-1 tf-instance-2; do
  echo "$STATE" | grep -qx "module.instances.google_compute_instance.$n" \
    && ok "Task 2: $n in Terraform state" || bad "Task 2: $n missing from state"
done

gcloud storage ls "gs://$BUCKET/terraform/state/default.tfstate" >/dev/null 2>&1 </dev/null \
  && ok "Task 3: Remote state exists at gs://$BUCKET/terraform/state/default.tfstate" \
  || bad "Task 3: State file not found in gs://$BUCKET/terraform/state"

for n in tf-instance-1 tf-instance-2; do
  mt=$(gcloud compute instances describe "$n" --zone="$ZONE" --format="value(machineType.basename())" 2>/dev/null </dev/null || true)
  [ "$mt" = "e2-standard-2" ] && ok "Task 4: $n is e2-standard-2" || bad "Task 4: $n is '$mt'"
done

gcloud compute instances describe "$THIRD_VM" --zone="$ZONE" >/dev/null 2>&1 </dev/null \
  && bad "Task 5: $THIRD_VM still exists" || ok "Task 5: $THIRD_VM is destroyed"

mode=$(gcloud compute networks describe "$VPC" --format="value(routingConfig.routingMode)" 2>/dev/null </dev/null || true)
[ "$mode" = "GLOBAL" ] && ok "Task 6: VPC $VPC has GLOBAL routing" || bad "Task 6: VPC $VPC missing or mode='$mode'"

for s in subnet-01:10.10.10.0/24 subnet-02:10.10.20.0/24; do
  r=$(gcloud compute networks subnets describe "${s%%:*}" --region="$REGION" --format="value(ipCidrRange)" 2>/dev/null </dev/null || true)
  [ "$r" = "${s#*:}" ] && ok "Task 6: ${s%%:*} (${s#*:})" || bad "Task 6: ${s%%:*} range='$r'"
done

for p in tf-instance-1:subnet-01 tf-instance-2:subnet-02; do
  sn=$(gcloud compute instances describe "${p%%:*}" --zone="$ZONE" --format="value(networkInterfaces[0].subnetwork.basename())" 2>/dev/null </dev/null || true)
  [ "$sn" = "${p#*:}" ] && ok "Task 6: ${p%%:*} attached to ${p#*:}" || bad "Task 6: ${p%%:*} on '$sn'"
done

FW=$(gcloud compute firewall-rules describe tf-firewall --format=json 2>/dev/null </dev/null || true)
fwnet=$(gcloud compute firewall-rules describe tf-firewall --format="value(network.basename())" 2>/dev/null </dev/null || true)
fwdir=$(gcloud compute firewall-rules describe tf-firewall --format="value(direction)" 2>/dev/null </dev/null || true)
if [ -n "$FW" ] && [ "$fwnet" = "$VPC" ] && [ "$fwdir" = "INGRESS" ] && echo "$FW" | grep -q '"80"' && echo "$FW" | grep -q '0.0.0.0/0'; then
  ok "Task 7: tf-firewall allows INGRESS tcp:80 from 0.0.0.0/0 on $VPC"
else
  bad "Task 7: tf-firewall missing or misconfigured"
fi
echo "=================================================="