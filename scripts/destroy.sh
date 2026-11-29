#!/usr/bin/env bash
#
# The teardown of docs/runbooks/teardown-aws.md § 3: every stack, leaf to root,
# in one run. Nothing is destroyed until the hand-steps the loop cannot clear
# are done — § 2 (Argo Applications, then the ALB), § 3.4 (deletion protection),
# § 3.5 (images), § 3.6 (the LB controller's security groups) and § 3.9 (the
# OIDC provider other projects trust).
#
# Destroys are the human's: it prints the order, then wants a phrase typed back,
# and refuses without a terminal.
set -euo pipefail
cd "$(dirname "$0")/.."

ORDER=(argocd edge cluster data registry network account alerts bootstrap)

region=${AWS_REGION:-ap-southeast-2}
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

for s in "${scope[@]}"; do
  echo "== $s"
  terraform -chdir="terraform/$s" destroy "${extra[@]}"
done
