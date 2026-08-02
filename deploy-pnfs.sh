#!/bin/bash
# Copyright (c) 2026 ZettaLane Systems, LLC.
# All Rights Reserved.
#
# deploy-pnfs.sh — Deploy an open pNFS Lattice MDS stack on Azure or GCP,
#                  with MayaNAS as the flex-file data servers.
#
# Topology (kick-the-tires / smoke):
#   • 2-node MayaNAS active-active (NFS)  → 2 VIPs / 2 shares = ds[0], ds[1]
#   • 1 Lattice MDS VM                    → pnfs-mds + single-node RonDB
#   • 1 client VM                         → mounts pNFS, runs a smoke + test suite
#
# ALL THREE deploy by default. Leave one out with --skip-ds / --skip-mds /
# --skip-client, so they compose:
#   full:        (no flags)
#   MDS only:    --skip-ds --skip-client      (reuse the existing storage)
#   client only: --skip-ds --skip-mds         (reuse the existing storage)
#   re-test:     --reuse                      (skip all three applies)
#
# Example (default tier — this is the shape to start with):
#   ./deploy-pnfs.sh --cloud azure  -p <subscription>  -g pnfs-testing -l westus \
#       -n pnfs -k ~/.ssh/mayanas2.pem
#
# Go extreme with MLPerf-class benchmark scale. Same script, ~3x the ultra tier:
# a 90-vCPU storage node with 12 object buckets each
#   ./deploy-pnfs.sh --cloud gcp -p mayanas-testing -z us-central1-f -n peak \
#       -m c3d-standard-90 -b 12 -k ~/.ssh/id_rsa.pub
#
#
# Tear down:
#   ./deploy-pnfs.sh --cloud azure -p <subscription> -g pnfs-testing -l westus \
#       -n peak -k ~/.ssh/mayanas2.pem --destroy
#   ./deploy-pnfs.sh --cloud gcp   -p mayanas-testing -z us-central1-f -n peak --destroy
#
set -e
set -o pipefail

# ---- Defaults -----------------------------------------------------------
CLOUD="gcp"
PROJECT_ID=""          # gcp: project id | azure: subscription id
ZONE=""                # gcp only
REGION=""
RESOURCE_GROUP=""      # azure only
LOCATION=""            # azure only
CLUSTER_NAME="lat"
MACHINE_TYPE=""                         # MayaNAS storage nodes  (per-cloud default below)
MDS_MACHINE_TYPE=""                     # Lattice MDS + single-node RonDB
CLIENT_MACHINE_TYPE=""                  # pNFS client
TIER="standard"                         # basic|standard|performance|ultra (validate-mayanas tables)
BUCKET_COUNT=""                         # empty = from tier
SHARE_NAME="pshare"
# Seconds to "wait for system services to settle" before cluster setup
STARTUP_WAIT=""
# RonDB 26.02.4 (LTS): satisfies Lattice's "RonDB 26.02+" requirement, matches
# pnfs-lab's preferred version, and the glibc2.28 build runs on Ubuntu 24.04.
# Override with --rondb-url only when you want a different version.
RONDB_URL="https://repo.hops.works/master/rondb-26.02.4-linux-glibc2.28-x86_64.tar.gz"
SOURCE_IMAGE="mayanas-community"
# Azure: the free image is a COMMUNITY GALLERY id, not a family. Version-less so it
# resolves to the newest published version. The public gallery name is permanent
# (minted once by azure/create-community-gallery.sh).
AZ_GALLERY="${PNFS_AZ_GALLERY:-zettalane-81d42575-10ae-47f7-9859-d497d576683e}"
AZ_IMAGE_ID=""
AZ_VNET=""; AZ_SUBNET=""    # read from the MayaNAS module after apply
CLIENT_IMAGE=""                         # client-testing default = Ubuntu 24.04 (has pNFS client)
USE_SPOT="false"
ASSIGN_PUBLIC_IP="true"
VPC_ID=""                               # deploy into an existing VPC instead of the default one
SSH_KEY_OVERRIDE=""
DEV_IMAGE_PROJECT=""                    # --dev on gcp: <project>/<family>
DEV_IMAGE_FAMILY=""
MDS_AMI_OVERRIDE=""                     # aws: skip the lattice-mds AMI probe
# Account that owns the published community images. Probes search it FIRST and fall
# back to "self", so a customer finds the public image while a developer's own newer
# build still wins locally. "self" alone would find nothing in a customer's account.
AWS_PUBLISHER="${PNFS_AWS_PUBLISHER:-761780141985}"
AWS_KEY_PAIR="${PNFS_AWS_KEY_PAIR:-}"   # EC2 key-pair name; derived from -k when unset
DESTROY_MODE="false"
SKIP_DEPLOY="false"                     # --skip-ds: reuse the existing DS pair
DEPLOY_MDS="true"                       # --skip-mds to leave it out
DEPLOY_CLIENT="true"                    # --skip-client to leave it out

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RESULTS_DIR="$SCRIPT_DIR/deploy-pnfs-results"
mkdir -p "$RESULTS_DIR"
LOGFILE="$RESULTS_DIR/deploy-pnfs-$(date +%Y%m%d_%H%M%S).log"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; BOLD='\033[1m'; NC='\033[0m'
log()  { echo -e "${BLUE}[$(date +%H:%M:%S)]${NC} $*" | tee -a "$LOGFILE"; }
ok()   { echo -e "${GREEN}✓${NC} $*"   | tee -a "$LOGFILE"; }
warn() { echo -e "${YELLOW}⚠${NC} $*"  | tee -a "$LOGFILE"; }
# Every abnormal exit routes through fail(), so the support contact is attached in one
# place. The log path is not repeated here: the banner prints it at the start of a run,
# and a run that fails before the banner has nothing in the log worth reading.
fail() {
    echo -e "${RED}✗${NC} $*" | tee -a "$LOGFILE"
    echo -e "For support email support@zettalane.com or visit https://www.zettalane.com/contact.html" | tee -a "$LOGFILE"
    exit 1
}

usage() {
    cat <<EOF
Usage: $0 --cloud <gcp|azure|aws> [cloud args] -k SSH_KEY [options]

Deploy open pNFS (Lattice MDS + single-node RonDB) + 2-node MayaNAS (NFS,
active-active) + client.

Required (gcp):
  --cloud gcp
  -p, --project-id <ID>       GCP project ID. Optional — defaults to the gcloud
                              configured project.
  -z, --zone <ZONE>           GCP zone (e.g. us-central1-f). Optional — defaults
                              to the gcloud configured zone, else us-central1-a.

Required (azure):
  --cloud azure
  -g, --resource-group <RG>   Resource group
  -l, --location <LOC>        Location (e.g. westus)
  -p, --project-id <ID>       Azure SUBSCRIPTION id. Optional — defaults to the
                              subscription the az CLI is logged in to.

Required (aws):
  --cloud aws
  -z, --zone <AZ>             Availability zone (e.g. us-east-1a). Optional —
                              defaults to the aws CLI region with the AZ
                              auto-selected. The region is the AZ minus its
                              trailing letter.

Required (all clouds):
  --vpc-id <ID>               aws: deploy into an existing VPC (default: the account
                              default VPC). Required in practice with --no-public-ip,
                              since that VPC must supply NAT or VPC endpoints.
  --no-public-ip              Deploy storage nodes with no public IPs. Free on gcp
                              (IAP tunnel + Private Google Access); on aws it needs a
                              NAT gateway or VPC endpoints you provide — expert option.
  --dev <IMAGE>               Deploy an internal build instead of the published
                              image; the value's shape picks the cloud:
                                azure  /subscriptions/.../versions/latest
                                aws    ami-0996832d09c19fc85
                                gcp    <project>/<family>
  -k, --ssh-key <path>        SSH pubkey or private key (pubkey derived).
                              On aws this also names the EC2 key pair: the
                              basename without its suffix, so ~/.ssh/foo.pem
                              means key pair "foo". Override with
                              PNFS_AWS_KEY_PAIR.

Components (storage + MDS + client ALL deploy by default):
  --skip-mds                  Leave the Lattice MDS out
  --skip-client               Leave the pNFS client out
  --deploy-mds [TYPE]         Override the MDS machine type
                              (default: $MDS_MACHINE_TYPE)
  --deploy-client [TYPE]      Override the client machine type
                              (default: $CLIENT_MACHINE_TYPE)
  --skip-ds                   Reuse the existing MayaNAS data-server pair
                              (skip its apply). Compose with --skip-mds /
                              --skip-client to add just one component.
  --reuse                     Reuse EVERYTHING already in state: skip all three
                              applies and run only the client smoke, the upstream
                              test suite, and the DS-distribution check.
                              Same as --skip-ds --skip-mds --skip-client.

MDS:
  The MDS normally comes from the prebuilt lattice-mds community image (RonDB,
  the patched pnfs-mds and mds-admin are already in it), so the deploy only
  configures it. On a stock-Ubuntu MDS the build path runs instead and the two
  options below apply to THAT path only.
  --rondb-url <URL>           RonDB binary tarball URL, used only when the MDS
                              has to build (build-setup-lattice-mds.sh).
                              Default: RonDB 26.02.4, which satisfies Lattice's
                              "RonDB 26.02+" requirement.

Optional:
  -n, --cluster-name <NAME>   Name prefix (default: $CLUSTER_NAME)
  -m, --machine-type <TYPE>   MayaNAS storage node type (default: $MACHINE_TYPE)
  -b, --buckets <N>           Object buckets per MayaNAS node (default: from --tier)
  -t, --tier <TIER>           basic|standard|performance|ultra (default: $TIER).
                              Sets storage + client machine type and bucket count;
                              -m/-b override. Community Edition is one DS pair, so
                              basic/standard is the intended shape.
  --share-name <NAME>         NFS share name on each node (default: $SHARE_NAME)
  --startup-wait <SEC>        Seconds cluster_setup2.sh sleeps before starting
                              ("settle"). Default 1 on azure, 60 on gcp; the
                              in-guest default is 90. 0 disables it.
  --source-image <REF>        MayaNAS image. gcp: family in zettalane-public
                              (default: $SOURCE_IMAGE). azure: a full gallery
                              image id (default: the community-gallery CE image).
  --client-image <SPEC>       Client boot image (default: Ubuntu 24.04, has pNFS client)
  -s, --spot                  Use spot/preemptible VMs
  --destroy                   Tear everything down
  -h, --help                  This help

Examples:
  Full stack, default tier (start here — storage + MDS + client all deploy):
    $0 --cloud azure -p <subscription> -g pnfs-testing -l westus -n opnfs \\
       -k ~/.ssh/mayanas2.pem
  Re-run the smoke + test suite against what is already deployed:
    $0 --cloud azure -p <subscription> -g pnfs-testing -l westus -n opnfs \\
       -k ~/.ssh/mayanas2.pem --reuse
  Add just the MDS to an existing MayaNAS:
    $0 --cloud gcp -p mayanas-testing -z us-central1-f -n mlperf --skip-ds \\
       --skip-client -k ~/.ssh/id_rsa.pub
  BENCHMARK scale (MLPerf-class, NOT the default — performance tier, 12 buckets
  per node; Community Edition is limited to one DS pair):
    $0 --cloud gcp -p mayanas-testing -z us-central1-f -n mlperf -m c3d-standard-90 \\
       -b 12 --spot -k ~/.ssh/id_rsa.pub
EOF
    exit 0
}

# ---- Parse args ---------------------------------------------------------
while [[ $# -gt 0 ]]; do
    case "$1" in
        --cloud)                CLOUD="$2"; shift 2 ;;
        -p|--project-id)        PROJECT_ID="$2"; shift 2 ;;
        -z|--zone)              ZONE="$2"; shift 2 ;;
        -g|--resource-group)    RESOURCE_GROUP="$2"; shift 2 ;;
        -l|--location)          LOCATION="$2"; shift 2 ;;
        -n|--cluster-name)      CLUSTER_NAME="$2"; shift 2 ;;
        -m|--machine-type)      MACHINE_TYPE="$2"; shift 2 ;;
        -b|--buckets)           BUCKET_COUNT="$2"; shift 2 ;;
        -t|--tier)              TIER="$2"; shift 2 ;;
        --share-name)           SHARE_NAME="$2"; shift 2 ;;
        --startup-wait)         STARTUP_WAIT="$2"; shift 2 ;;
        --rondb-url)            RONDB_URL="$2"; shift 2 ;;
        --source-image)         SOURCE_IMAGE="$2"; shift 2 ;;
        --mds-ami)              MDS_AMI_OVERRIDE="$2"; shift 2 ;;   # dev/community builds
        --no-public-ip)         ASSIGN_PUBLIC_IP="false"; shift ;;
        --vpc-id)               VPC_ID="$2"; shift 2 ;;
        --dev)
            # Shorthand for an internal build -- one flag, any cloud. The value's shape
            # says which, matching validate-mayanas.sh so the two scripts take the same
            # argument: an /subscriptions/... path is an Azure gallery image id, ami-* is
            # an AWS AMI, project/family is GCP.
            #   --dev /subscriptions/.../galleries/zettalaneDev/images/mayanas19/versions/latest
            #   --dev ami-0996832d09c19fc85
            #   --dev zettalane-dev/mayanas-devel
            case "${2:-}" in
                /*|ami-*) SOURCE_IMAGE="$2" ;;
                */*)      DEV_IMAGE_PROJECT="${2%%/*}"; DEV_IMAGE_FAMILY="${2#*/}" ;;
                *) fail "--dev wants an azure image id (/subscriptions/...), an AWS ami-*, or gcp <project>/<family> (got '${2:-}')" ;;
            esac
            shift 2 ;;
        --client-image)         CLIENT_IMAGE="$2"; shift 2 ;;
        -k|--ssh-key)           SSH_KEY_OVERRIDE="$2"; shift 2 ;;
        -s|--spot)              USE_SPOT="true"; shift ;;
        --skip-ds|--skip-deploy) SKIP_DEPLOY="true"; shift ;;   # --skip-deploy kept as an alias
        --skip-mds)             DEPLOY_MDS="false"; shift ;;
        --skip-client)          DEPLOY_CLIENT="false"; shift ;;
        # Skip all three applies and go straight to the client smoke + tests against the
        # cluster already in state. NOT folded into --skip-deploy: that is a long-standing
        # alias for --skip-ds alone, and redefining it would silently change what existing
        # command lines do.
        --reuse)                SKIP_DEPLOY="true"; DEPLOY_MDS="false"; DEPLOY_CLIENT="false"; shift ;;
        --deploy-mds)
            DEPLOY_MDS="true"
            if [[ -n "${2:-}" && "$2" != -* ]]; then MDS_MACHINE_TYPE="$2"; shift 2; else shift; fi
            ;;
        --deploy-client)
            DEPLOY_CLIENT="true"
            if [[ -n "${2:-}" && "$2" != -* ]]; then CLIENT_MACHINE_TYPE="$2"; shift 2; else shift; fi
            ;;
        --destroy)              DESTROY_MODE="true"; shift ;;
        -h|--help)              usage ;;
        *)                      fail "Unknown option: $1 (run with --help)" ;;
    esac
done

declare -A GCP_TIERS=( ["basic"]="n2-standard-4" ["standard"]="n2-standard-8" ["performance"]="n2-standard-16" ["ultra"]="n2-standard-32" )
declare -A AZURE_TIERS=( ["basic"]="Standard_D8as_v6" ["standard"]="Standard_D16as_v6" ["performance"]="Standard_D32as_v6" ["ultra"]="Standard_D48as_v6" )
# c6in: network-optimised, which is what a data server front-ending NFS wants.
declare -A AWS_TIERS=( ["basic"]="c6in.2xlarge" ["standard"]="c6in.4xlarge" ["performance"]="c6in.8xlarge" ["ultra"]="c6in.16xlarge" )
declare -A TIER_BUCKETS=( ["basic"]=1 ["standard"]=2 ["performance"]=4 ["ultra"]=6 )
[[ "$TIER" =~ ^(basic|standard|performance|ultra)$ ]] || fail "--tier must be basic, standard, performance or ultra"
: "${BUCKET_COUNT:=${TIER_BUCKETS[$TIER]}}"

# Validated before the per-cloud arm below, which reaches SSH clouds' APIs and, on aws,
# derives the EC2 key-pair name from this path -- an unset -k would silently yield ".".
# Not needed to tear down: destroy runs `terraform destroy` and never ssh's. Variable
# values come from each module's terraform.tfvars, written at deploy time.
SSH_PUBKEY=""; SSH_PRIVKEY=""
if [ "$DESTROY_MODE" != "true" ] || [ -n "$SSH_KEY_OVERRIDE" ]; then
    [ -n "$SSH_KEY_OVERRIDE" ] || fail "-k/--ssh-key is required (pubkey or private key path)"
    [ -r "$SSH_KEY_OVERRIDE" ] || fail "--ssh-key: cannot read $SSH_KEY_OVERRIDE"
    if SSH_PUBKEY=$(ssh-keygen -y -f "$SSH_KEY_OVERRIDE" 2>/dev/null); then
        SSH_PRIVKEY="$SSH_KEY_OVERRIDE"
    else
        SSH_PUBKEY=$(cat "$SSH_KEY_OVERRIDE")
    fi
fi

# Provisioning without public IPs is correct at the module layer, but this script
# reaches the nodes over direct ssh at every stage and has no IAP/bastion path, so it
# cannot drive such a deployment to completion. Refuse rather than stall.
if [ "$ASSIGN_PUBLIC_IP" = "false" ]; then
    fail "--no-public-ip is not currently supported by this script"
fi

case "$CLOUD" in
    gcp)
        command -v gcloud >/dev/null || fail "gcloud not found in PATH"
        # -p and -z are optional: fall back to what gcloud is already configured with, so a
        # normal gcloud session needs neither. Announce the value, because which project and
        # zone a deploy lands in is not something to leave implicit.
        if [ -z "$PROJECT_ID" ]; then
            PROJECT_ID=$(gcloud config get-value project 2>/dev/null || echo "")
            case "$PROJECT_ID" in ""|"(unset)") PROJECT_ID="" ;; esac
            [ -n "$PROJECT_ID" ] || fail "--project-id not given and gcloud has no default project (run: gcloud config set project ...)"
            log "Using default project $PROJECT_ID (-p not specified)"
        fi
        if [ -z "$ZONE" ]; then
            ZONE=$(gcloud config get-value compute/zone 2>/dev/null || echo "")
            case "$ZONE" in ""|"(unset)") ZONE="us-central1-a" ;; esac
            log "Using zone $ZONE (-z not specified)"
        fi
        REGION="${ZONE%-*}"
        : "${MACHINE_TYPE:=${GCP_TIERS[$TIER]}}"
        : "${MDS_MACHINE_TYPE:=n2-standard-8}"
        : "${CLIENT_MACHINE_TYPE:=${GCP_TIERS[$TIER]}}"
        # GCP appears to want a real settle before cluster_setup2.sh touches disks.
        : "${STARTUP_WAIT:=60}"
        ;;
    azure)
        [ -n "$RESOURCE_GROUP" ] || fail "-g/--resource-group is required for azure"
        [ -n "$LOCATION" ]       || fail "-l/--location is required for azure"
        REGION="$LOCATION"
        : "${MACHINE_TYPE:=${AZURE_TIERS[$TIER]}}"
        : "${MDS_MACHINE_TYPE:=Standard_D8as_v6}"
        : "${CLIENT_MACHINE_TYPE:=${AZURE_TIERS[$TIER]}}"
        # Azure does not need the settle; the in-guest default of 90s was pure dead time.
        : "${STARTUP_WAIT:=1}"
        command -v az >/dev/null || fail "az not found in PATH"
        # -p is optional on azure: fall back to the subscription the az CLI is logged in to.
        if [ -z "$PROJECT_ID" ]; then
            PROJECT_ID=$(az account show --query id -o tsv 2>/dev/null || echo "")
            [ -n "$PROJECT_ID" ] || fail "-p/--project-id not given and no default az subscription (run: az login)"
            log "Using default subscription $PROJECT_ID (-p not specified)"
        fi
        # --source-image takes a full gallery image id on azure; otherwise the CE one.
        case "$SOURCE_IMAGE" in
            /*) AZ_IMAGE_ID="$SOURCE_IMAGE" ;;
            *)  AZ_IMAGE_ID="/communityGalleries/$AZ_GALLERY/images/mayanas-community" ;;
        esac
        ;;
    aws)
        command -v aws >/dev/null || fail "aws CLI not found in PATH"
        # -z carries an AVAILABILITY ZONE on aws (us-east-1a), not a region. The region is
        # the zone minus its trailing letter; every aws resource here is regional except
        # the instances, which must share one zone with the data servers.
        if [ -z "$ZONE" ]; then
            AWS_REGION_CFG=$(aws configure get region 2>/dev/null || echo "")
            [ -n "$AWS_REGION_CFG" ] || fail "-z/--zone not given and the aws CLI has no default region (run: aws configure)"
            REGION="$AWS_REGION_CFG"
            ZONE=""
            log "Using region $REGION, letting aws pick the AZ (-z not specified)"
        else
            REGION="${ZONE%[a-z]}"
        fi
        # terraform wants the EC2 key-pair NAME; -k gives a key FILE. The pairing is the
        # one validate-mayanas.sh uses -- key pair "foo" lives at ~/.ssh/foo.pem -- so the
        # name is the basename with its suffix stripped.
        if [ -z "$AWS_KEY_PAIR" ]; then
            AWS_KEY_PAIR=$(basename "$SSH_KEY_OVERRIDE"); AWS_KEY_PAIR="${AWS_KEY_PAIR%.pem}"; AWS_KEY_PAIR="${AWS_KEY_PAIR%.pub}"
        fi
        : "${MACHINE_TYPE:=${AWS_TIERS[$TIER]}}"
        : "${MDS_MACHINE_TYPE:=m6i.2xlarge}"
        : "${CLIENT_MACHINE_TYPE:=${AWS_TIERS[$TIER]}}"
        # Untested on aws. 30s splits the difference between azure (1) and gcp (60) until
        # a real deploy shows which end it belongs at.
        : "${STARTUP_WAIT:=30}"
        # Skipped on teardown: destroy works from existing state, so resolving
        # images would be two API calls that change nothing.
        if [ "$DESTROY_MODE" != "true" ]; then
            # --source-image takes an ami-* id directly; anything else is a name prefix to
            # resolve. AMIs are region-scoped, so this probe re-runs per region and an image
            # published elsewhere simply will not be found.
            case "$SOURCE_IMAGE" in
                ami-*) AWS_AMI="$SOURCE_IMAGE" ;;
                *)  AWS_AMI=$(aws ec2 describe-images --region "$REGION" --owners "$AWS_PUBLISHER" self \
                        --filters "Name=name,Values=${SOURCE_IMAGE}*" "Name=state,Values=available" \
                        --query 'sort_by(Images,&CreationDate)[-1].ImageId' --output text 2>/dev/null || echo "")
                    # No fallback id: a wrong or stale one fails at instance creation, after the
                    # VPC and buckets exist. Refusing here leaves nothing to clean up.
                    case "$AWS_AMI" in
                        ami-*) log "MayaNAS AMI $AWS_AMI (matched ${SOURCE_IMAGE}*)" ;;
                        *)  fail "MayaNAS image ${SOURCE_IMAGE} is not available in $REGION" ;;
                    esac ;;
            esac
            # The prebuilt MDS image, resolved here rather than in the module so a missing
            # image degrades to the Ubuntu build path instead of failing the plan.
            AWS_MDS_AMI="$MDS_AMI_OVERRIDE"
            [ -n "$AWS_MDS_AMI" ] || AWS_MDS_AMI=$(aws ec2 describe-images --region "$REGION" --owners "$AWS_PUBLISHER" self \
                --filters "Name=name,Values=lattice-mds-*" "Name=state,Values=available" \
                --query 'sort_by(Images,&CreationDate)[-1].ImageId' --output text 2>/dev/null || echo "")
            case "$AWS_MDS_AMI" in
                ami-*) log "Prebuilt MDS AMI $AWS_MDS_AMI" ;;
                *)  AWS_MDS_AMI=""   # the aws CLI prints the literal "None" for an empty result
                    [ "$DEPLOY_MDS" = "true" ] && fail "MDS image lattice-mds is not available in $REGION (--skip-mds deploys storage only)" ;;
            esac
        fi
        ;;
    *)  fail "--cloud must be gcp, azure or aws (got: $CLOUD)" ;;
esac
command -v terraform >/dev/null || fail "terraform not found in PATH"

# ---- terraform modules ---------------------------------------------------
# Fetch the terraform modules into the ./terraform subdir that does the actual
# deployment. TF_REF pins a tag or branch; TERRAFORM_DIR points at an existing clone.
TF_REPO="${TF_REPO:-https://github.com/zettalane-systems/zettalane-terraform.git}"
TF_REF="${TF_REF:-}"
# Lattice commit the upstream test suite is fetched from. Keep in step with REPO_REF in
# setup-lattice-mds.sh so the suite matches the MDS binary we built.
LATTICE_REF="${LATTICE_REF:-4521b4b}"
TF="${TERRAFORM_DIR:-$SCRIPT_DIR/terraform}"
if [ ! -d "$TF/$CLOUD/mayanas" ]; then
    command -v git >/dev/null || fail "git needed to clone $TF_REPO into $TF (or clone it there yourself)"
    log "Cloning $TF_REPO${TF_REF:+ @$TF_REF} -> $TF"
    git clone --depth 1 ${TF_REF:+--branch "$TF_REF"} "$TF_REPO" "$TF" \
        || fail "git clone failed -- clone $TF_REPO into $TF manually"
fi

MAYANAS_DIR="$TF/$CLOUD/mayanas"
CLIENT_DIR="$TF/$CLOUD/client-testing"
MDS_DIR="$TF/$CLOUD/lattice-mds"

# terraform destroy EMPTIES terraform.tfstate ("resources": []) rather than removing it,
# so testing -f alone reads a torn-down module as live -- --skip-ds would then sail past
# its guard and feed empty outputs to the MDS and client. Test for actual resources.
tfstate_live() {
    local f="$1/terraform.tfstate" n
    # -s not -f: a 0-byte state file is not live, and jq exits 0 with EMPTY output on one,
    # which would then fail an integer test rather than reporting "not live".
    [ -s "$f" ] || return 1
    n=$(jq -r '.resources | length' "$f" 2>/dev/null)
    # Anything non-numeric (empty, null, malformed json) counts as not live.
    case "$n" in ''|*[!0-9]*) return 1 ;; esac
    [ "$n" -gt 0 ]
}

# A successful destroy leaves an EMPTY terraform.tfstate plus a .backup lying around. They
# describe nothing and only confuse the next run, so drop them -- but ONLY when the state
# is provably empty. A state that still lists resources is the only handle anyone has on
# those resources; deleting it would strand them in the cloud with no way to reach them.
tfstate_clean() {
    local d="$1"
    if tfstate_live "$d"; then
        warn "$d still lists resources — KEEPING terraform.tfstate (do not delete by hand)"
        return
    fi
    rm -f "$d/terraform.tfstate" "$d/terraform.tfstate.backup"
    log "removed emptied tfstate in $d"
}
SETUP_MDS="$TF/setup-lattice-mds.sh"
for d in "$MAYANAS_DIR" "$CLIENT_DIR" "$MDS_DIR"; do [ -d "$d" ] || fail "Missing module dir: $d"; done
[ -r "$SETUP_MDS" ] || fail "Missing $SETUP_MDS (stale terraform clone? remove $TF and re-run)"

# ---- Resolve --ssh-key (pubkey string + optional privkey for direct ssh) ----
[ -n "$SSH_PUBKEY" ] || [ "$DESTROY_MODE" = "true" ] \
    || fail "--ssh-key: derived empty public key"
SSH_I=""; [ -n "$SSH_PRIVKEY" ] && SSH_I="-i $SSH_PRIVKEY"

# ---- Destroy path -------------------------------------------------------
if [ "$DESTROY_MODE" = "true" ]; then
    log "Destroying pNFS stack…"
    for pair in "MDS:$MDS_DIR" "CLIENT:$CLIENT_DIR" "STORAGE:$MAYANAS_DIR"; do
        name="${pair%%:*}"; dir="${pair##*:}"
        if tfstate_live "$dir"; then
            log "Tearing down $name ($dir)…"
            if (cd "$dir" && terraform destroy -auto-approve -input=false) >>"$LOGFILE" 2>&1; then
                ok "$name destroyed"
                tfstate_clean "$dir"
            else
                warn "$name destroy had errors — see $LOGFILE"
            fi
        fi
    done
    if [ "$CLOUD" != "azure" ] && tfstate_live "$MAYANAS_DIR"; then
        # A non-empty bucket blocks destroy on both GCS and S3. Azure needs no equivalent:
        # it uses a storage account whose containers go with the resource group.
        warn "Retrying MayaNAS destroy after emptying buckets (if any)…"
        if [ "$CLOUD" = "aws" ]; then
            (cd "$MAYANAS_DIR" && terraform output -json s3_bucket_names 2>/dev/null) | jq -r '.[]?' 2>/dev/null \
                | while read -r b; do [ -n "$b" ] && aws s3 rm "s3://$b" --recursive >/dev/null 2>&1 || true; done
        else
            (cd "$MAYANAS_DIR" && terraform output -json gcs_bucket_names 2>/dev/null) | jq -r '.[]?' 2>/dev/null \
                | while read -r b; do [ -n "$b" ] && gsutil -m rm -r "gs://$b/**" >/dev/null 2>&1 || true; done
        fi
        if (cd "$MAYANAS_DIR" && terraform destroy -auto-approve -input=false) >>"$LOGFILE" 2>&1; then
            ok "MayaNAS destroyed"
            tfstate_clean "$MAYANAS_DIR"
        else
            warn "MayaNAS destroy still failing — see $LOGFILE"
        fi
    fi
    ok "Teardown complete"; echo "Log: $LOGFILE"; exit 0
fi

# ---- Banner -------------------------------------------------------------
echo
echo -e "${BOLD}Open pNFS (Lattice) + MayaNAS — Deploy${NC}"
echo "  Log:        $LOGFILE"
case "$CLOUD" in
gcp)
echo "  Project:    $PROJECT_ID   Zone/Region: $ZONE / $REGION"
echo "  Image:      ${DEV_IMAGE_PROJECT:-zettalane-public}/${DEV_IMAGE_FAMILY:-$SOURCE_IMAGE}"
;;
aws)
echo "  Region:     $REGION   AZ: ${ZONE:-auto-select}"
echo "  Key pair:   $AWS_KEY_PAIR"
echo "  Image:      $AWS_AMI   MDS: ${AWS_MDS_AMI:-none}"
;;
azure)
echo "  Subscription: $PROJECT_ID"
echo "  Resource grp: $RESOURCE_GROUP   Location: $LOCATION"
echo "  Image:        $AZ_IMAGE_ID"
;;
esac
echo "  Cluster:    $CLUSTER_NAME   Share: $SHARE_NAME"
echo "  Storage:    $([ "$SKIP_DEPLOY" = "true" ] && echo "reuse existing" || echo "$MACHINE_TYPE · buckets $BUCKET_COUNT · active-active")"
echo "  MDS:        $([ "$DEPLOY_MDS" = "true" ] && echo "$MDS_MACHINE_TYPE (pnfs-mds + RonDB)" || echo "skip")"
echo "  Client:     $([ "$DEPLOY_CLIENT" = "true" ] && echo "$CLIENT_MACHINE_TYPE" || echo "skip")"
[ "$DEPLOY_MDS" = "true" ] && echo "  RonDB:      $RONDB_URL"
echo "  Spot:       $USE_SPOT"
echo

# ---- 1. MayaNAS (NFS active-active) -------------------------------------
if [ "$SKIP_DEPLOY" = "true" ]; then
    log "--skip-ds: reusing the existing MayaNAS data-server pair"
    tfstate_live "$MAYANAS_DIR" || fail "No live MayaNAS state in $MAYANAS_DIR (destroyed or never deployed) — run without --skip-ds first"
else
    log "Writing $MAYANAS_DIR/terraform.tfvars (NFS active-active)"
    # NFS shares are identical on both clouds. no_root_squash lets the MDS create
    # stripe files as root and capture their file handles for the flex-file layout.
    SHARES_BLOCK='shares = [
  {
    name        = "'"$SHARE_NAME"'"
    recordsize  = "1024K"
    export      = "nfs"
    nfs_options = "*(rw,sync,no_subtree_check,no_root_squash)"
    smb_options = ""
  }
]'
    if [ "$CLOUD" = "aws" ]; then
    cat > "$MAYANAS_DIR/terraform.tfvars" <<EOF
# Auto-generated by deploy-pnfs.sh — $(date)
ami_id                = "$AWS_AMI"
key_pair_name         = "$AWS_KEY_PAIR"
$([ -n "$VPC_ID" ] && echo "vpc_id                = \"$VPC_ID\"")
$([ -n "$ZONE" ] && echo "availability_zone     = \"$ZONE\"")
cluster_name          = "$CLUSTER_NAME"
instance_type         = "$MACHINE_TYPE"
bucket_count          = $BUCKET_COUNT
deployment_type       = "active-active"
ssh_public_key        = "$SSH_PUBKEY"
use_spot_instance     = $USE_SPOT
# Defaults to FALSE in the aws module, unlike gcp/azure -- and it is not cosmetic here.
# The nodes need outbound reach even though the cluster is internal: S3 for the object
# vdevs, the EC2 API to assign each VIP as a secondary private IP, and package repos at
# setup. Without a public address there is no path through the internet gateway, so a
# private-only deploy needs a NAT gateway or VPC endpoints -- billed services this
# module does not create. (The symptom when it is missing is indirect: the readiness
# gate sits on "ssh to  failed" for its full timeout against an empty host.)
assign_public_ip      = $ASSIGN_PUBLIC_IP
ssh_cidr_blocks       = ["0.0.0.0/0"]
force_destroy_buckets = true
mayanas_startup_wait  = $STARTUP_WAIT

$SHARES_BLOCK
EOF
    elif [ "$CLOUD" = "gcp" ]; then
    cat > "$MAYANAS_DIR/terraform.tfvars" <<EOF
# Auto-generated by deploy-pnfs.sh — $(date)
project_id           = "$PROJECT_ID"
region               = "$REGION"
zones                = ["$ZONE"]
enable_iap           = $([ "$ASSIGN_PUBLIC_IP" = "false" ] && echo true || echo false)
cluster_name         = "$CLUSTER_NAME"
machine_type         = "$MACHINE_TYPE"
bucket_count         = $BUCKET_COUNT
deployment_type      = "active-active"
source_image_project = "${DEV_IMAGE_PROJECT:-zettalane-public}"
source_image_family  = "${DEV_IMAGE_FAMILY:-$SOURCE_IMAGE}"
ssh_public_key       = "$SSH_PUBKEY"
use_spot_vms         = $USE_SPOT
assign_public_ip     = $ASSIGN_PUBLIC_IP
force_destroy_buckets = true
mayanas_startup_wait = $STARTUP_WAIT

$SHARES_BLOCK
EOF
    else
    # Azure: the free image is a COMMUNITY GALLERY id, not a family+project. The
    # version-less form resolves to the newest version, so a republish needs no edit
    # here. segments must stay lowercase -- azurerm parses communityGalleries/
    # images/versions case-SENSITIVELY, while az and the portal show them capitalised.
    cat > "$MAYANAS_DIR/terraform.tfvars" <<EOF
# Auto-generated by deploy-pnfs.sh — $(date)
subscription_id     = "$PROJECT_ID"
resource_group_name = "$RESOURCE_GROUP"
location            = "$LOCATION"
cluster_name        = "$CLUSTER_NAME"
vm_size             = "$MACHINE_TYPE"
bucket_count        = $BUCKET_COUNT
deployment_type     = "active-active"
vm_image_id         = "$AZ_IMAGE_ID"
ssh_public_key      = "$SSH_PUBKEY"
use_spot_instance   = $USE_SPOT
assign_public_ip    = $ASSIGN_PUBLIC_IP
mayanas_startup_wait = $STARTUP_WAIT

$SHARES_BLOCK
EOF
    fi
    log "terraform apply MayaNAS (~2 min)…"
    (cd "$MAYANAS_DIR" && terraform init -input=false) >>"$LOGFILE" 2>&1 || fail "MayaNAS init failed (see $LOGFILE)"
    (cd "$MAYANAS_DIR" && terraform apply -auto-approve -input=false) 2>&1 | tee -a "$LOGFILE" | awk '/Apply complete|Error|error/{print}'
    [ "${PIPESTATUS[0]}" -eq 0 ] || fail "MayaNAS apply failed — see $LOGFILE"
    ok "MayaNAS deployed"
fi

# DS endpoints from the module's nfs_test_shares output (active-active = 2 entries)
DS0=$(cd "$MAYANAS_DIR" && terraform output -json nfs_test_shares 2>/dev/null | jq -r '.[0] // empty')
DS1=$(cd "$MAYANAS_DIR" && terraform output -json nfs_test_shares 2>/dev/null | jq -r '.[1] // empty')
[ -n "$DS0" ] && [ -n "$DS1" ] || fail "Could not read 2 NFS shares from nfs_test_shares output"
if [ "$CLOUD" = "aws" ]; then
    # The MDS must land in the STORAGE VPC and subnet: the DS VIPs are secondary private
    # addresses inside that subnet's CIDR, so nothing outside it can route to them.
    AWS_VPC=$(cd "$MAYANAS_DIR" && terraform output -raw vpc_id 2>/dev/null || echo "")
    AWS_SUBNET=$(cd "$MAYANAS_DIR" && terraform output -raw primary_subnet_id 2>/dev/null || echo "")
    [ -n "$AWS_VPC" ] && [ -n "$AWS_SUBNET" ] \
        || fail "Could not read vpc_id/primary_subnet_id from the MayaNAS module"
    log "VPC = $AWS_VPC / $AWS_SUBNET"
fi
if [ "$CLOUD" = "azure" ]; then
    # The MDS and client must land in the STORAGE VNet to reach the DS VIPs.
    AZ_VNET=$(cd "$MAYANAS_DIR" && terraform output -raw vnet_name 2>/dev/null || echo "")
    AZ_SUBNET=$(cd "$MAYANAS_DIR" && terraform output -raw subnet_name 2>/dev/null || echo "")
    [ -n "$AZ_VNET" ] && [ -n "$AZ_SUBNET" ] \
        || fail "Could not read vnet_name/subnet_name from the MayaNAS module"
    log "VNet = $AZ_VNET / $AZ_SUBNET"
fi
VIP1=$(cd "$MAYANAS_DIR" && terraform output -raw vip_address 2>/dev/null || echo "")
VIP2=$(cd "$MAYANAS_DIR" && terraform output -raw vip_address_2 2>/dev/null || echo "")
log "DS0 = $DS0"
log "DS1 = $DS1"


# ---- 2. Client VM (opt-in) ---------------------------------------------
if [ "$DEPLOY_CLIENT" = "true" ]; then
    log "Writing $CLIENT_DIR/terraform.tfvars"
    if [ "$CLOUD" = "aws" ]; then
    # No vpc/subnet vars here: the client module resolves the default VPC and filters
    # subnets by AZ, which lands it beside the data servers for the default-VPC case
    # this deploy uses.
    cat > "$CLIENT_DIR/terraform.tfvars" <<EOF
key_pair_name  = "$AWS_KEY_PAIR"
$([ -n "$ZONE" ] && echo "availability_zone = \"$ZONE\"")
client_name    = "${CLUSTER_NAME}-client"
instance_type  = "$CLIENT_MACHINE_TYPE"
ssh_public_key = "$SSH_PUBKEY"
use_spot       = $USE_SPOT
EOF
    elif [ "$CLOUD" = "gcp" ]; then
    cat > "$CLIENT_DIR/terraform.tfvars" <<EOF
project_id     = "$PROJECT_ID"
zone           = "$ZONE"
client_name    = "${CLUSTER_NAME}-client"
machine_type   = "$CLIENT_MACHINE_TYPE"
ssh_public_key = "$SSH_PUBKEY"
use_spot       = $USE_SPOT
EOF
    [ -n "$CLIENT_IMAGE" ] && echo "source_image   = \"$CLIENT_IMAGE\"" >> "$CLIENT_DIR/terraform.tfvars"
    else
    # The client must share the storage VNet to reach the DS VIPs and the MDS.
    cat > "$CLIENT_DIR/terraform.tfvars" <<EOF
subscription_id     = "$PROJECT_ID"
resource_group_name = "$RESOURCE_GROUP"
location            = "$LOCATION"
vnet_name           = "$AZ_VNET"
subnet_name         = "$AZ_SUBNET"
client_name         = "${CLUSTER_NAME}-client"
vm_size             = "$CLIENT_MACHINE_TYPE"
ssh_public_key      = "$SSH_PUBKEY"
use_spot            = $USE_SPOT
EOF
    fi
    log "terraform apply client…"
    (cd "$CLIENT_DIR" && terraform init -input=false) >>"$LOGFILE" 2>&1 || fail "client init failed"
    (cd "$CLIENT_DIR" && terraform apply -auto-approve -input=false) 2>&1 | tee -a "$LOGFILE" | awk '/Apply complete|Error|error/{print}'
    [ "${PIPESTATUS[0]}" -eq 0 ] || fail "client apply failed — see $LOGFILE"
    ok "Client deployed"
fi

# ---- 3. MDS VM (opt-in) — deploy + build + wire ------------------------
if [ "$DEPLOY_MDS" = "true" ]; then
    log "Writing $MDS_DIR/terraform.tfvars"
    if [ "$CLOUD" = "aws" ]; then
    cat > "$MDS_DIR/terraform.tfvars" <<EOF
region         = "$REGION"
$([ -n "$ZONE" ] && echo "availability_zone = \"$ZONE\"")
vpc_id         = "$AWS_VPC"
subnet_id      = "$AWS_SUBNET"
mds_name       = "${CLUSTER_NAME}-mds"
instance_type  = "$MDS_MACHINE_TYPE"
key_pair_name  = "$AWS_KEY_PAIR"
ssh_public_key = "$SSH_PUBKEY"
use_spot       = $USE_SPOT
source_ami     = "$AWS_MDS_AMI"
EOF
    elif [ "$CLOUD" = "gcp" ]; then
    cat > "$MDS_DIR/terraform.tfvars" <<EOF
project_id     = "$PROJECT_ID"
zone           = "$ZONE"
mds_name       = "${CLUSTER_NAME}-mds"
machine_type   = "$MDS_MACHINE_TYPE"
ssh_public_key = "$SSH_PUBKEY"
use_spot       = $USE_SPOT
EOF
    else
    cat > "$MDS_DIR/terraform.tfvars" <<EOF
subscription_id     = "$PROJECT_ID"
resource_group_name = "$RESOURCE_GROUP"
vnet_name           = "$AZ_VNET"
subnet_name         = "$AZ_SUBNET"
mds_name            = "${CLUSTER_NAME}-mds"
vm_size             = "$MDS_MACHINE_TYPE"
ssh_public_key      = "$SSH_PUBKEY"
use_spot            = $USE_SPOT
EOF
    fi
    log "terraform apply MDS…"
    (cd "$MDS_DIR" && terraform init -input=false) >>"$LOGFILE" 2>&1 || fail "MDS init failed"
    (cd "$MDS_DIR" && terraform apply -auto-approve -input=false) 2>&1 | tee -a "$LOGFILE" | awk '/Apply complete|Error|error/{print}'
    [ "${PIPESTATUS[0]}" -eq 0 ] || fail "MDS apply failed — see $LOGFILE"
    MDS_IP=$(cd "$MDS_DIR" && terraform output -raw mds_public_ip 2>/dev/null || echo "")
    MDS_PRIV=$(cd "$MDS_DIR" && terraform output -raw mds_private_ip 2>/dev/null || echo "")
    MDS_USER=$(cd "$MDS_DIR" && terraform output -raw ssh_user 2>/dev/null || echo "mayanas")
    ok "MDS VM deployed ($MDS_IP)"

    [ -r "$SETUP_MDS" ] || fail "Missing $SETUP_MDS"
    log "Waiting for MDS SSH + cloud-init…"
    for i in 1 2 3 4 5 6 7 8; do ssh $SSH_I -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "$MDS_USER@$MDS_IP" "cloud-init status --wait 2>/dev/null || true; echo ready" >/dev/null 2>&1 && break; sleep 20; done

# ---- Wait for the MayaNAS cluster to actually be ALIVE -------------------
# Runs whether or not this invocation deployed the storage. --skip-ds reuses a cluster
# whose state this run knows nothing about, which is MORE reason to check it than less:
# skipping the gate there let an MDS configure against data servers that were not
# exporting yet, and the failure surfaced later as NFS4ERR_NOSPC on the client.
if [ "$DEPLOY_MDS" = "true" ] || [ "$DEPLOY_CLIENT" = "true" ]; then
    N1=$(cd "$MAYANAS_DIR" && terraform output -raw node1_public_ip 2>/dev/null || echo "")
    N2=$(cd "$MAYANAS_DIR" && terraform output -raw node2_public_ip 2>/dev/null || echo "")
    # The storage module exposes no ssh_user output, so the account is a per-cloud
    # constant mapped as follows. It differs from the MDS and client account.
    case "$CLOUD" in
        azure) STORAGE_USER="${STORAGE_SSH_USER:-azureuser}" ;;
        aws)   STORAGE_USER="${STORAGE_SSH_USER:-ec2-user}"  ;;
        *)     STORAGE_USER="${STORAGE_SSH_USER:-mayanas}"   ;;
    esac
    _node_ssh() {
        ssh $SSH_I -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
            -o ConnectTimeout=10 -o BatchMode=yes "$STORAGE_USER@$1" "$2" >/dev/null 2>&1
    }
    # cluster_setup2.sh writes .cluster-configured on node1 only, and only once it has
    # finished, so that marker is the completion signal.
    #
    # Readiness must not require node1 to hold a pool. Either node can own either pool:
    # during setup, and after a failover, one node can hold both while the other holds
    # none. Check only that the pools are imported somewhere.
    marker_ready() { [ -n "$1" ] || return 1
        _node_ssh "$1" 'sudo test -f /opt/mayastor/config/.cluster-configured'; }
    pools_imported() {   # count DISTINCT pools across both nodes
        local n=0 p
        for p in "$@"; do
            [ -n "$p" ] || continue
            n=$((n + $(ssh $SSH_I -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
                -o ConnectTimeout=10 -o BatchMode=yes "$STORAGE_USER@$p" \
                'sudo zpool list -H -o name 2>/dev/null | wc -l' 2>/dev/null || echo 0)))
        done
        [ "$n" -ge 1 ]
    }
    # 600s matches MAX_WAIT in validate-mayanas.sh. cluster_setup2.sh runs 7-8 min on
    # Azure with spot and dynamic disk attach. Override with MAYANAS_MAX_WAIT.
    log "Watching setup log of the MayaNAS cluster (node1 setup marker + pools imported; up to 10 min)…"
    # Echo node1's latest cluster-setup log line while waiting, the way
    # validate-mayanas.sh reports progress. Two jobs, and the second is the real one:
    # it shows setup ADVANCING, and it proves SSH to the storage node still works. A bare
    # elapsed counter proves neither -- minutes of silence look identical whether setup is
    # progressing, wedged, or simply unreachable because of a key/NSG problem.
    CLUSTER_WAIT=0
    # Last line of node1's cluster-setup log, printed while waiting and once on success.
    # Shows how far setup has got and confirms ssh to the storage node works. Printing it
    # on success too covers the case where setup finished before this check ran.
    _setup_tail() {
        local _l
        _l=$(ssh $SSH_I -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
                 -o ConnectTimeout=10 -o BatchMode=yes "$STORAGE_USER@$1" \
                 'sudo tail -1 /opt/mayastor/logs/cluster-setup-background.log 2>/dev/null' \
                 2>/dev/null) || _l="(ssh to $1 failed — key/NSG/booting?)"
        [ -n "$_l" ] || _l="(no cluster-setup log yet)"
        echo "$_l" | cut -c1-90
    }
    _last_line=""
    while [ "$CLUSTER_WAIT" -lt "${MAYANAS_MAX_WAIT:-600}" ]; do
        if marker_ready "$N1" && pools_imported "$N1" "$N2"; then
            ok "MayaNAS cluster ready after ${CLUSTER_WAIT}s"
            log "  node1 setup log: $(_setup_tail "$N1")"
            break
        fi
        _line=$(_setup_tail "$N1")
        # Same line repeatedly is itself a signal: setup is stuck on that step.
        if [ "$_line" = "$_last_line" ]; then
            log "  ${CLUSTER_WAIT}s — still: $_line"
        else
            log "  ${CLUSTER_WAIT}s — $_line"
            _last_line="$_line"
        fi
        sleep 15; CLUSTER_WAIT=$((CLUSTER_WAIT + 15))
    done
    if [ "$CLUSTER_WAIT" -ge "${MAYANAS_MAX_WAIT:-600}" ]; then
        fail "MayaNAS cluster not ready after ${MAYANAS_MAX_WAIT:-600}s.
       Check cluster_setup2.sh on the storage nodes:
         ssh $STORAGE_USER@$N1 'sudo zpool list; ls -l /opt/mayastor/config/.cluster-configured'
       Deploying the MDS now would leave it with no mountable DS, and clients would then
       see 'No space left on device' on every write."
    fi
fi

    log "Copying setup-lattice-mds.sh to MDS"
    scp $SSH_I -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "$SETUP_MDS" "$MDS_USER@$MDS_IP:/tmp/setup-lattice-mds.sh"
    log "Configuring MDS — RonDB + wiring ds[] (under a minute on the prebuilt image)…"
    ssh $SSH_I -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "$MDS_USER@$MDS_IP" \
        "sudo bash /tmp/setup-lattice-mds.sh --ds0 '$DS0' --ds1 '$DS1' --mds-ip '$MDS_PRIV' --rondb-url '$RONDB_URL'" \
        2>&1 | tee -a "$LOGFILE" | tail -30
    [ "${PIPESTATUS[0]}" -eq 0 ] || fail "MDS setup failed — see $LOGFILE (ssh in and re-run /tmp/setup-lattice-mds.sh)"
    ok "MDS built + pnfs-mds running"
fi

# Resolve current MDS/client info from state (whether just-deployed or pre-existing)
MDS_IP=${MDS_IP:-$(cd "$MDS_DIR" && terraform output -raw mds_public_ip 2>/dev/null || echo "")}
MDS_PRIV=${MDS_PRIV:-$(cd "$MDS_DIR" && terraform output -raw mds_private_ip 2>/dev/null || echo "")}
MDS_USER=${MDS_USER:-$(cd "$MDS_DIR" && terraform output -raw ssh_user 2>/dev/null || echo "mayanas")}
CLIENT_IP=$(cd "$CLIENT_DIR" && terraform output -raw client_public_ip 2>/dev/null || echo "")
CLIENT_USER=$(cd "$CLIENT_DIR" && terraform output -raw ssh_user 2>/dev/null || echo "mayanas")

# mds-admin is installed to /usr/local/bin by the image build.
MDS_ADMIN_CMD='sudo mds-admin'

# ---- 3c. DS registry as the MDS sees it ---------------------------------
# The MDS is the authority on which DSes are registered and ONLINE -- mds.conf is only
# the seed. Printing it here catches a DS that registered but never came up, which the
# smoke below would otherwise hide behind a working mount.
if [ -n "$MDS_IP" ]; then
    # Retry: this runs seconds after pnfs-mds starts and its cluster port takes a moment
    # to accept connections. USED/TOTAL also serves as a mount check, because a DS whose
    # /mnt/dsN is not mounted reports the MDS root disk size instead of the pool size.
    log "DS registry (mds-admin ds list)…"
    for _i in 1 2 3 4 5 6; do
        DS_LIST=$(ssh $SSH_I -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
            "$MDS_USER@$MDS_IP" "$MDS_ADMIN_CMD ds list --mds-port 50051 2>/dev/null" 2>/dev/null || true)
        [ -n "$DS_LIST" ] && break
        sleep 5
    done
    if [ -n "${DS_LIST:-}" ]; then
        echo "$DS_LIST" | tee -a "$LOGFILE"
    else
        warn "mds-admin ds list unavailable (MDS still starting? try: mds-admin ds list --mds-port 50051)"
    fi
fi

# ---- 4. Client smoke (only when both client + MDS are available) --------
if [ -n "$CLIENT_IP" ] && [ -n "$MDS_PRIV" ]; then
    log "Mounting pNFS on client + smoke…"
    ssh $SSH_I -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "$CLIENT_USER@$CLIENT_IP" "
        set -e
        sudo mkdir -p /mnt/pnfs
        sudo mount -t nfs4 -o vers=4.2,sec=sys,nconnect=8 $MDS_PRIV:/ /mnt/pnfs
        echo '--- mount ---'; mount | grep /mnt/pnfs
        sudo mkdir -p /mnt/pnfs/smoke
        echo '--- write 4 files (should scatter across both VIPs) ---'
        for i in 0 1 2 3; do sudo dd if=/dev/zero of=/mnt/pnfs/smoke/f\$i bs=1M count=256 oflag=direct status=none; done
        sync; echo 3 | sudo tee /proc/sys/vm/drop_caches >/dev/null
        echo '--- read back ---'
        for i in 0 1 2 3; do sudo dd if=/mnt/pnfs/smoke/f\$i of=/dev/null bs=1M iflag=direct status=none && echo \"f\$i ok\"; done
        echo '--- nfsstat mounts (expect traffic to $VIP1 and $VIP2) ---'; nfsstat -m 2>/dev/null | head -20 || true
        ls -la /mnt/pnfs/smoke
    " 2>&1 | tee -a "$LOGFILE" | tail -30 || warn "Client smoke had issues — inspect manually"

    # Upstream's own functional suite (17 tests, ~1 min): namespace ops, chown, cross-dir
    # rename, links, truncate, lock conflict, concurrent writes, layout-advertised.
    # COMPLEMENTS the dd smoke above -- it does NOT replace it. Its largest write is 4 MB,
    # so it never exercises the real data path; the 4x256 MB O_DIRECT write + drop_caches
    # + read-back above is what proves FH capture and bandwidth at size. Run both.
    # Fetched from raw github at the SAME commit the MDS was built from, so the suite can
    # never drift from the binary, then scp'd to the client (no client egress needed).
    log "Running upstream pnfs-test-suite.sh @$LATTICE_REF (functional, ~1 min)…"
    SUITE_TMP=$(mktemp)
    if curl -fsSL --retry 2 --max-time 60 -o "$SUITE_TMP" \
         "https://raw.githubusercontent.com/PEAK-AIO/pnfs-lattice/$LATTICE_REF/scripts/pnfs-test-suite.sh" \
       && [ -s "$SUITE_TMP" ]; then
        scp $SSH_I -q -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
            "$SUITE_TMP" "$CLIENT_USER@$CLIENT_IP:/tmp/pnfs-test-suite.sh" \
          && ssh $SSH_I -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "$CLIENT_USER@$CLIENT_IP" \
              "sudo PNFS_MNT=/mnt/pnfs PNFS_CHOWN_UID=1000 PNFS_CHOWN_GID=1000 bash /tmp/pnfs-test-suite.sh smoke" \
              2>&1 | tee -a "$LOGFILE" | tail -32 || warn "upstream suite reported failures — see $LOGFILE"
    else
        warn "Could not fetch pnfs-test-suite.sh from raw.githubusercontent — skipping upstream suite"
    fi
    rm -f "$SUITE_TMP"

    # DS DISTRIBUTION ASSERTION -- the one thing neither our dd loop nor upstream's suite
    # checks. Their nfs_stripe_test.sh only asserts "at least 1 DS file exists", which
    # passes happily when every file lands on one DS; that is exactly how the peek/pop
    # RR-parity bug survived. A DS holding zero backing files means half the cluster is
    # idle, so fail loudly here rather than discover it in a benchmark.
    log "Asserting DS distribution (both data servers must hold backing files)…"
    ssh $SSH_I -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "$MDS_USER@$MDS_IP" '
        empty=""; n=0
        for d in /mnt/ds*; do
            [ -d "$d" ] || continue
            n=$((n+1))
            c=$(sudo find "$d" -type f -size +1M 2>/dev/null | wc -l)
            echo "  $d: $c backing files >1M"
            [ "$c" -eq 0 ] && empty="$empty $d"
        done
        if [ -n "$empty" ]; then
            echo "DS-SKEW:$empty"
        elif [ "$n" -gt 1 ]; then
            echo "DS-OK"
        fi
    ' 2>&1 | tee -a "$LOGFILE" | while read -r line; do
        case "$line" in
            DS-OK)      ok "DS distribution OK — every DS holds data" ;;
            DS-SKEW:*)  warn "DS SKEW — no data on:${line#DS-SKEW:} (placement pinned? see PATCH 2 in setup-lattice-mds.sh)" ;;
            *)          echo "$line" ;;
        esac
    done

    # Counters after the smoke, from the metrics endpoint the daemon already exposes
    # (metrics_http_port, default 9090 -- ENABLE_OP_METRICS is ON, so this is free).
    # Reading these is how you tell WHICH path served the run: layoutget>0 proves clients
    # got layouts rather than falling back to MDS-proxy I/O, prealloc_pops_ok stays 0 on
    # the CE synchronous path, and ds_prepare_sync_fallback shows FH capture going the
    # slow way. grep -a because the exposition contains a stray binary byte.
    log "MDS counters after smoke (localhost:9090/metrics)…"
    ssh $SSH_I -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "$MDS_USER@$MDS_IP" '
        curl -s --max-time 5 localhost:9090/metrics 2>/dev/null \
          | grep -aE "^pnfs_mds_(nfs_op\{op=\"(open|create|write|read|layoutget)\"\}|nfs_ops_total|cat_commits_(ok|fail)|prealloc_pops_(ok|empty)|ds_prepare_(async_ok|sync_fallback)|layoutget_(delay_count|sync_fallback)|placement_degraded_total) " \
          | sed "s/^/  /"
    ' 2>/dev/null | tee -a "$LOGFILE" || warn "metrics endpoint unavailable (metrics_http_port disabled?)"
else
    [ "$DEPLOY_CLIENT" = "true" ] || [ "$DEPLOY_MDS" = "true" ] && \
        warn "Skipping smoke — need both a client and an MDS (deploy both, or --skip-ds and add the missing one)"
fi

# ---- Summary ------------------------------------------------------------
echo
echo -e "${BOLD}${GREEN}=== Deploy complete ===${NC}"
echo -e "${BOLD}MayaNAS (flex-file data servers)${NC}"
echo "  VIP1 / DS0:  $DS0"
echo "  VIP2 / DS1:  $DS1"
if [ -n "$MDS_IP" ]; then
    echo -e "${BOLD}Lattice MDS${NC}"
    echo "  Name/IP:     ${CLUSTER_NAME}-mds  ·  $MDS_IP (priv $MDS_PRIV)"
    echo "  SSH:         ssh $SSH_I $MDS_USER@$MDS_IP"
    echo "  Service:     sudo systemctl status pnfs-mds   ·   RonDB: /opt/rondb/bin/ndb_mgm -e show"
fi
if [ -n "$CLIENT_IP" ]; then
    echo -e "${BOLD}Client${NC}"
    echo "  Name/IP:     ${CLUSTER_NAME}-client  ·  $CLIENT_IP"
    echo "  SSH:         ssh $SSH_I $CLIENT_USER@$CLIENT_IP"
    [ -n "$MDS_PRIV" ] && echo "  Mount:       sudo mount -t nfs4 -o vers=4.2,sec=sys,nconnect=8 $MDS_PRIV:/ /mnt/pnfs"
fi
echo
# Mirror the flags this run actually used, so the teardown line is copy-pasteable.
case "$CLOUD" in
    gcp)   echo "Tear down:  $0 --cloud gcp -p $PROJECT_ID -z $ZONE -n $CLUSTER_NAME --destroy" ;;
    aws)   echo "Tear down:  $0 --cloud aws${ZONE:+ -z $ZONE} -n $CLUSTER_NAME -k $SSH_KEY_OVERRIDE --destroy" ;;
    azure) echo "Tear down:  $0 --cloud azure -p $PROJECT_ID -g $RESOURCE_GROUP -l $LOCATION -n $CLUSTER_NAME -k $SSH_KEY_OVERRIDE --destroy" ;;
esac
echo "Log:        $LOGFILE"
