#!/usr/bin/env bash
#
# The teardown of docs/runbooks/teardown-aws.md § 3: every stack, leaf to root,
# in one run. Nothing is destroyed until the hand-steps the loop cannot clear
# are done — § 2 (Argo Applications, then the ALB), § 3.4 (deletion protection),
# § 3.5 (images), § 3.6 (the LB controller's security groups) and § 3.9 (the
# OIDC provider other projects trust).
#
# Destroys are the human's: it prints the order, then wants a phrase typed back,
# and refuses without a terminal. A manual snapshot the data stack left behind is
# swept once that stack is gone — see sweep_snapshots.
set -euo pipefail
cd "$(dirname "$0")/.."

ORDER=(argocd edge cluster data registry network account alerts bootstrap)

region=${AWS_REGION:-ap-southeast-2}
project=${PROJECT:-foundry}
kubeconfig=${KUBECONFIG:-$HOME/.kube/foundry}
context=${KUBE_CONTEXT:-foundry-staging}

stack=${1:-}
shift || true
extra=("$@")

fail() { echo "refused: $*" >&2; exit 1; }
k() { kubectl --kubeconfig "$kubeconfig" --context "$context" "$@"; }
awsq() { aws --region "$region" "$@"; }
# aws and kubectl both hand back tabs and newlines; one line per list reads better
# in the refusal than a trailing space at every site.
names() { tr '\t\n' '  ' | sed -e 's/  */ /g' -e 's/^ //' -e 's/ $//'; }

if [ -z "$stack" ]; then
  scope=("${ORDER[@]}")
  # A whole teardown cannot be steered by one stack's terraform arguments.
  [ ${#extra[@]} -eq 0 ] || fail "TF_ARGS is per stack; name one: make destroy STACK=edge TF_ARGS=..."
else
  case " ${ORDER[*]} " in
    *" $stack "*) scope=("$stack") ;;
    *) fail "$stack is not a stack; one of: ${ORDER[*]}" ;;
  esac
fi

# § 2 and § 4 are done through the API, so without it three checks cannot run —
# and a check that cannot run is not a check that passed. Unless the cluster has
# already been destroyed, in which case there is no API to ask and nothing to ask
# it about: the namespaces, PVCs and Ingresses went with it, and demanding a
# tunnel to a cluster that no longer exists only blocks the stacks still standing.
cluster_live=0
if terraform -chdir=terraform/cluster state list 2>/dev/null | grep -v '^data\.' | grep -q 'aws_eks_cluster\.'; then
  cluster_live=1
fi

if [ "$cluster_live" = 1 ]; then
  for s in "${scope[@]}"; do
    case $s in argocd | edge | cluster)
      k version --request-timeout=10s >/dev/null 2>&1 \
        || fail "kubectl cannot reach $context; § 2 needs the tunnel (make eks-tunnel, make eks-kubeconfig)"
      ;;
    esac
  done
fi

problems=()
add() { problems+=("$1"); }

# Each of these is a step the runbook does by hand, and none is cleared by the
# destroy loop passing over the stack that owns it.
check() {
  case $1 in
  argocd)
    [ "$cluster_live" = 1 ] || return 0
    local apps
    apps=$(k get applications -n argocd -o name 2>/dev/null | names)
    [ -z "$apps" ] || add "§ 2: Argo Applications still exist — $apps"
    ;;
  edge)
    # The ALB is checked through the API either way: it outlives the cluster and
    # keeps billing, so it is the one thing here that does not stop mattering.
    local albs ings=""
    albs=$(awsq elbv2 describe-load-balancers --query 'length(LoadBalancers)' --output text)
    if [ "$cluster_live" = 1 ]; then
      ings=$(k get ingress -A -o name 2>/dev/null | names)
    fi
    [ -z "$ings" ] && [ "$albs" = 0 ] \
      || add "§ 2: ${albs:-?} load balancer(s) still up${ings:+ and $ings} — the ALB outlives this stack and bills hourly"
    ;;
  cluster)
    [ "$cluster_live" = 1 ] || return 0
    local pvcs
    pvcs=$(k get pvc -A -o name 2>/dev/null | names)
    [ -z "$pvcs" ] || add "§ 4: PVCs still bound — $pvcs (the EBS volumes they hold outlive the cluster)"
    ;;
  data)
    local protected
    protected=$(awsq rds describe-db-instances \
      --query 'DBInstances[?DeletionProtection==`true`].DBInstanceIdentifier' --output text | names)
    [ -z "$protected" ] \
      || add "§ 3.4: deletion protection is on for $protected — the throwaway-branch edit has not landed"
    ;;
  registry)
    local repos total=0 r n
    repos=$(awsq ecr describe-repositories --query 'repositories[].repositoryName' --output text | names)
    for r in $repos; do
      n=$(awsq ecr describe-images --repository-name "$r" \
        --query 'length(imageDetails)' --output text 2>/dev/null || echo 0)
      total=$((total + n))
    done
    [ "$total" = 0 ] \
      || add "§ 3.5: $total images remain in $repos — empty them first, and per § 4a with delete-repository --force, because batch-delete leaves the image indexes behind"
    ;;
  network)
    local vpc sgs
    vpc=$(terraform -chdir=terraform/network output -raw vpc_id 2>/dev/null || true)
    [ -n "$vpc" ] || return 0
    # Only the LB controller's groups: the stack's own are named $-nodes and
    # $-ssm-bastion, and the NAT's ENI is in this VPC too, so an ENI check here
    # would fail on the resources the destroy is about to remove.
    sgs=$(awsq ec2 describe-security-groups \
      --filters "Name=vpc-id,Values=$vpc" 'Name=group-name,Values=k8s-*' \
      --query 'SecurityGroups[].[GroupId,GroupName]' --output text | names || true)
    [ -z "$sgs" ] || add "§ 3.6: the VPC will not delete while these exist — $sgs"
    ;;
  bootstrap)
    # Only a managed provider is destroyed by the stack. Where the rebuild adopted
    # an existing one it appears as data.aws_iam_openid_connect_provider, and then
    # there is nothing to take out of state and nothing for the destroy to remove.
    if terraform -chdir=terraform/bootstrap state list | grep -v '^data\.' |
      grep -q aws_iam_openid_connect_provider; then
      # One call, not one get-role per role: this account has 79 of them, and at a
      # second each the check sat silent for a minute and a half and read as a hang.
      local shared
      shared=$(aws iam list-roles --output text --query \
        'Roles[?contains(to_string(AssumeRolePolicyDocument), `token.actions.githubusercontent.com`) && !starts_with(RoleName, `foundry-`)].RoleName' | names)
      [ -z "$shared" ] \
        || add "§ 3.9: the GitHub OIDC provider is trusted by $shared — state rm it before bootstrap, or their CI breaks"
    fi
    ;;
  esac
}

echo "checking the hand-steps before § 3; nothing is destroyed until they are clear" >&2
for s in "${scope[@]}"; do check "$s"; done

if [ ${#problems[@]} -gt 0 ]; then
  echo "not destroying anything; these come first:" >&2
  printf '  %s\n' "${problems[@]}" >&2
  exit 1
fi

if [ -z "$stack" ]; then
  echo "This destroys, in this order: ${ORDER[*]}"
  echo "  § 3.7 account: CloudTrail's versioned bucket and the GuardDuty detector go with it."
  echo "  § 3.9 bootstrap: the state bucket, and the OIDC provider unless § 3.9 says otherwise."
  phrase="destroy foundry"
else
  phrase=$stack
fi

[ -t 0 ] || fail "no terminal to confirm in"
printf '%s — type "%s" to confirm: ' "${stack:-the whole teardown}" "$phrase"
read -r answer
[ "$answer" = "$phrase" ] || fail "aborted"

# Versioned buckets cannot be emptied in advance of a run: CloudTrail keeps
# writing to its own, and the eight finished stacks rewrite their state object
# into the state bucket on every destroy, including the ones with nothing left to
# do. So empty-on-failure is the only thing that converges — the destroy empties
# the bucket that refused and runs the same stack again.
empty_bucket() {
  local bucket=$1
  echo "== emptying $bucket"
  python3 - "$bucket" "$region" <<'PY'
import sys
import boto3

s3 = boto3.client("s3", region_name=sys.argv[2])
bucket = sys.argv[1]
for attempt in range(6):
    batch = []
    for page in s3.get_paginator("list_object_versions").paginate(Bucket=bucket):
        batch += [{"Key": v["Key"], "VersionId": v["VersionId"]} for v in page.get("Versions", [])]
        batch += [{"Key": m["Key"], "VersionId": m["VersionId"]} for m in page.get("DeleteMarkers", [])]
        while len(batch) >= 900:
            s3.delete_objects(Bucket=bucket, Delete={"Objects": batch[:900], "Quiet": True})
            batch = batch[900:]
    if batch:
        s3.delete_objects(Bucket=bucket, Delete={"Objects": batch, "Quiet": True})
    left = [v for p in s3.get_paginator("list_object_versions").paginate(Bucket=bucket)
            for v in p.get("Versions", []) + p.get("DeleteMarkers", [])]
    if not left:
        sys.exit(0)
    print(f"   attempt {attempt + 1}: {len(left)} left")
sys.exit(1)
PY
}

# Output streams as it happens and is also kept, because the one thing worth
# reading afterwards is the name of the bucket that refused.
destroy_stack() {
  local s=$1 attempt log rc bucket
  for attempt in 1 2 3; do
    log=$(mktemp)
    # errexit off for the pipeline: its status is the thing being inspected, and
    # under set -e a failed destroy would end the script before rc is read.
    set +e
    terraform -chdir="terraform/$s" destroy -auto-approve "${extra[@]}" 2>&1 | tee "$log"
    rc=${PIPESTATUS[0]}
    set -e
    if [ "$rc" = 0 ]; then
      rm -f "$log"
      return 0
    fi
    bucket=$(sed -n 's/.*deleting S3 Bucket (\([^)]*\)).*/\1/p' "$log" | head -1)
    if [ -z "$bucket" ] || [ "$attempt" -ge 3 ]; then
      rm -f "$log"
      echo "$s failed and there is nothing to retry: see above" >&2
      return "$rc"
    fi
    echo "== $s: $bucket refused to delete; emptying it and retrying" >&2
    empty_bucket "$bucket" || { echo "could not empty $bucket; $s is still standing" >&2; rm -f "$log"; return 1; }
    rm -f "$log"
  done
}

# § 3.4's staging destroy takes a final snapshot on purpose, and a snapshot is the
# one thing here a rebuild cannot recover (the runbook's § 7). This teardown does
# not keep it, so delete it as soon as the stack that made it has gone. They are
# found by the Project tag the stacks set and copy_tags_to_snapshot carries, so
# nothing belonging to another project is touched; automated snapshots are left
# alone because AWS refuses to delete those directly (§ 4a).
sweep_snapshots() {
  local ids id
  ids=$(awsq rds describe-db-snapshots --snapshot-type manual --output json |
    python3 -c 'import json, sys
project = sys.argv[1]
snapshots = json.load(sys.stdin)["DBSnapshots"]
# A zero here has to mean "none left", not "the field is not called Status".
if snapshots and not any("Status" in s for s in snapshots):
    sys.exit("describe-db-snapshots has no Status field; the snapshot filter is wrong")
for snapshot in snapshots:
    tags = snapshot.get("TagList") or []
    if snapshot.get("Status") != "available":
        continue
    if any(t.get("Key") == "Project" and t.get("Value") == project for t in tags):
        print(snapshot["DBSnapshotIdentifier"])' "$project")
  if [ -z "$ids" ]; then
    echo "== no $project snapshots to delete"
    return 0
  fi
  for id in $ids; do
    if awsq rds delete-db-snapshot --db-snapshot-identifier "$id" >/dev/null; then
      echo "== deleted snapshot $id"
    else
      echo "!! could not delete snapshot $id — it outlives the teardown, check it by hand" >&2
    fi
  done
}

for s in "${scope[@]}"; do
  echo "== $s"
  destroy_stack "$s"
  if [ "$s" = data ]; then sweep_snapshots; fi
done
