# Runbook — take the whole platform down

**Use when** foundry is being retired, or torn down to be rebuilt from scratch.
**Time** one to two hours, most of it waiting on EKS node-group deletion, RDS
deletion and S3 bucket emptying.
**Status** followed end to end once, on 2026-11-28, which is where the sections
marked "in practice" come from. Four steps were added after that run because
nothing else in the document predicted them.
**Authority** the destroys are the human's. An agent may prepare this, plan it
and report what it would delete; it does not run a destroy on this platform.
**Reversible?** No. Snapshots and KMS keys are the only things that survive, and
both have expiry.

Read [§ 4 What Terraform does not own](#4-what-terraform-does-not-own) before
starting: several resources keep billing after every stack is destroyed.

To bring it back up afterwards, [`bootstrap-platform.md`](bootstrap-platform.md)
is the other half of this document and has the four steps a rebuild needs that a
first build does not.

## 1. What exists

Nine stacks, one S3 state bucket, and resources inside the cluster that AWS
bills for but Terraform never created.

| stack | state key | resources | what it is |
|---|---|---|---|
| `bootstrap` | *local* | 12 | state bucket, GitHub OIDC provider |
| `account` | `account/terraform.tfstate` | 13 | GuardDuty, CloudTrail + its bucket |
| `network` | `network/terraform.tfstate` | 24 | VPC, subnets, NAT, flow logs, node SGs |
| `data` | `data/terraform.tfstate` | 7 | one RDS instance per environment |
| `cluster` | `cluster/terraform.tfstate` | 39 | EKS, node group, addons, bastion |
| `registry` | `registry/terraform.tfstate` | 15 | ECR repos, push role, resolve role |
| `edge` | `edge/terraform.tfstate` | 31 | ACM cert, WAF, ALB logs, LBC, Cloudflare records |
| `alerts` | `alerts/terraform.tfstate` | 6 | SNS topic + email subscription, monthly budget |
| `argocd` | `argocd/terraform.tfstate` | 1 | the Argo CD Helm release |

State lives in `foundry-terraform-state-619071335809` (`ap-southeast-2`), except
`bootstrap`, whose state is `terraform/bootstrap/terraform.tfstate` **in the
working tree** — keep that file until the very end, and never delete it while the
bucket it describes still exists.

Every command below runs from the repo root with credentials for account
`619071335809` in `ap-southeast-2`:

```bash
export AWS_PROFILE=…   # or however you are authenticated
```

The destroys in § 3 go through `make destroy`, which refuses without a terminal
and wants the stack name — or, for the whole run, `destroy foundry` — typed
back. Commands that are not destroys still say `terraform -chdir=…`, and they
run from the repo root too.

## 2. Freeze the things that would fight you

Argo recreates what you delete, and CI republishes images that a later `destroy`
then refuses to delete. Stop both first.

```bash
gh workflow disable ci          --repo saxeum/app1
gh workflow disable ci          --repo saxeum/foundry-argo
gh workflow disable resolve     --repo saxeum/foundry-argo
```

Then remove the Argo Applications **before** touching the cluster stack, top of
the tree first so nothing re-syncs from below:

```bash
kubectl -n argocd delete applications --all
kubectl -n argocd delete applicationset --all
kubectl -n argocd delete application root
```

Deleting an Application cascades to its resources (Deployments, Ingresses,
StatefulSets). Wait for the Ingresses to go:

```bash
kubectl get ingress -A          # expect none
```

The AWS Load Balancer Controller deletes the ALB and its target groups when the
last Ingress is gone. Confirm before destroying `edge`, or you will orphan an ALB
that bills hourly:

```bash
aws elbv2 describe-load-balancers --region ap-southeast-2 \
  --query 'LoadBalancers[].LoadBalancerName'      # expect []
aws elbv2 describe-target-groups --region ap-southeast-2 \
  --query 'TargetGroups[].TargetGroupName'        # expect []
```

**If one is left behind, this is why.** The chart sets
`deletion_protection.enabled=true` on the ALB, so the controller's delete call is
rejected on every retry and the Ingress finalizers never clear — the Ingresses
sit in `Terminating` with `group.ingress.k8s.aws/...` and nothing tells you the
ALB is the reason. Turn the protection off first:

```bash
ARN=$(aws elbv2 describe-load-balancers --region ap-southeast-2 \
  --query 'LoadBalancers[0].LoadBalancerArn' --output text)
aws elbv2 modify-load-balancer-attributes --region ap-southeast-2 \
  --load-balancer-arn "$ARN" \
  --attributes Key=deletion_protection.enabled,Value=false
aws elbv2 delete-load-balancer --region ap-southeast-2 --load-balancer-arn "$ARN"
```

Then delete the target groups that were attached to its listeners — they refuse
while the load balancer is still being removed, so retry after a minute:

```bash
for arn in $(aws elbv2 describe-target-groups --region ap-southeast-2 \
  --query 'TargetGroups[].TargetGroupArn' --output text); do
  aws elbv2 delete-target-group --region ap-southeast-2 --target-group-arn "$arn"
done
```

Finally strip the controller's finalizer so the Ingress objects go:

```bash
for ns in app1-dev app1-staging; do
  for ing in app1-api app1-web; do
    kubectl -n $ns patch ingress $ing --type=merge -p '{"metadata":{"finalizers":null}}'
  done
done
```

## 3. Destroy the stacks, leaf to root

Never one `terraform destroy -target`. Each stack reads remote state from those
below it, and a targeted destroy leaves the readers pointing at nothing.

`make destroy` with no `STACK` runs § 3.1–3.9 in exactly this order, in one go.
It stops before destroying anything if a step below is still outstanding — § 2's
Argo Applications and ALB, § 4's bound PVCs, § 3.4's deletion protection, § 3.5's
images, § 3.6's leftover security groups, § 3.9's shared OIDC provider — and
prints all of them at once with the section that clears each. The per-stack
commands below are the same sequence taken one at a time.

### 3.1 `argocd`

```bash
make destroy STACK=argocd
```

### 3.2 `edge`

```bash
make destroy STACK=edge TF_ARGS="-var zone=foonix.net -var alb_hostname=<the ALB hostname you applied with>"
```

If the ALB is already gone, leave `alb_hostname` out of `TF_ARGS`: the two app
records are destroyed either way, which is what a teardown wants.

This removes the ACM certificate, the WAF ACL and its log group, the ALB log
bucket (lifecycle-expired objects may need emptying), the LBC Helm release, the
Alertmanager role, and the two Cloudflare records it created
(`app1.foonix.net`, `dev-app1.foonix.net`). If the certificate is in use by
anything else the destroy is refused — that refusal is correct; find the user.

Set `CLOUDFLARE_API_TOKEN` first, or the provider fails before deleting
anything.

### 3.3 `cluster`

```bash
make destroy STACK=cluster
```

Order inside the stack is node group → addons → control plane → launch template
→ bastion. It fails if pods with EBS volumes are still bound: the CSI driver's
volumes must be reclaimed first (see § 6).

### 3.4 `data`

Deletion protection is on, and staging takes a final snapshot, so this is a
deliberate two-step. The change goes on a **throwaway** branch and never on
`main`: the databases are about to be destroyed, so the weakening has no merge
to be reviewed by and would silently leave the next rebuild unprotected.

```bash
# throwaway branch, not merged:
#   deletion_protection = false
#   skip_final_snapshot = false     (it is already false for staging, true for dev)
make apply STACK=data
make destroy STACK=data
git checkout main -- terraform/data/main.tf
```

Do not open a PR for that branch. `terraform/data/main.tf` is the one file in
this procedure that is edited and then reverted, and a docs branch that carried
the edit once rebuilt a platform whose databases had no deletion protection and
no final snapshot.

`dev` is destroyed with `skip_final_snapshot = true` on purpose; if you want a
copy, change it in the same branch before the destroy.

The snapshot staging leaves behind does not survive the teardown: once this stack
has gone, `make destroy` deletes every manual snapshot tagged `Project=foundry`,
which is also how it verifies the snapshot was taken at all. A database is the one
thing here this repository cannot rebuild, so if you want to keep one, copy it and
strip that tag before the destroy — the sweep skips anything not tagged foundry,
and it never touches automated snapshots, which AWS refuses to delete directly.

### 3.5 `registry`

```bash
for r in app1-api app1-web; do
  aws ecr batch-delete-image --region ap-southeast-2 --repository-name "$r" \
    --image-ids "$(aws ecr list-images --region ap-southeast-2 \
      --repository-name "$r" --query 'imageIds' --output json)"
done
make destroy STACK=registry
```

An ECR repository with images in it refuses to delete. Empty it first; the
lifecycle policy keeps the 20 most recent tagged images and expires untagged
ones after 7 days, which is plenty to block you.

### 3.6 `network`

```bash
make destroy STACK=network
```

Two things block this, and the second one is invisible to Terraform.

**Security groups the LB controller created are not in Terraform's state.** They
are named `k8s-foundry-*` and `k8s-traffic-foundrystaging-*`, they outlive the
ALB, and a VPC delete fails with `DependencyViolation` because of them while the
plan shows nothing left to destroy. Delete them:

```bash
aws ec2 describe-security-groups --region ap-southeast-2 \
  --filters Name=vpc-id,Values=<vpc> \
  --query 'SecurityGroups[?GroupName!=`default`].[GroupId,GroupName]' --output table
aws ec2 delete-security-group --region ap-southeast-2 --group-id <sg>
```

**Leftover ENIs**, nearly always the VPC CNI's `aws-K8S-i-…` interfaces after a
stuck EKS deletion, or the RDS ENI if 3.4 did not finish:

```bash
aws ec2 describe-network-interfaces --region ap-southeast-2 \
  --query 'NetworkInterfaces[].[NetworkInterfaceId,Description,Status]' --output table
```

The default VPC (`172.31.0.0/16`, `IsDefault: true`) is not foundry's and is the
one VPC that legitimately survives this step.

The NAT gateway and its EIP must be gone before the VPC: an EIP still attached
keeps billing monthly.

### 3.7 `account`

```bash
make destroy STACK=account
```

Two decisions here, both about retention rather than money:

- **CloudTrail's bucket is versioned and `force_destroy = false`.** Destroying it
  means emptying every version first — a deliberate act, and the reason this
  stack is destroyed last of the AWS ones.
- **GuardDuty stops when its detector is deleted.** Delete it or keep paying and
  keep the findings; there is no middle state.

If audit retention is a requirement, skip this step and record why.

### 3.8 `alerts`

```bash
make destroy STACK=alerts
```

Removes the SNS topic, its subscription and the monthly budget. Do this after
`account` so nothing alerts during the teardown.

### 3.9 `bootstrap`, last

```bash
make destroy STACK=bootstrap
```

This deletes the S3 state bucket every other stack wrote to, and the **GitHub
OIDC provider**, which is account-wide. On this account, at the time of the
teardown, six roles outside foundry trusted it:

```
app1-github-push, bauth-ci-ecr-push, foundry-argo-resolve,
ghetto-kube-apply-dev, ghetto-kube-apply-prod, ghetto-kube-plan, ghetto-kube-smoke-ci
```

So find out before you type it:

```bash
aws iam list-roles --query 'Roles[].RoleName' --output text | tr '\t' '\n' | while read -r r; do
  aws iam get-role --role-name "$r" --query 'Role.AssumeRolePolicyDocument' --output json 2>/dev/null \
    | grep -q token.actions.githubusercontent.com && echo "$r"
done
```

If anything outside foundry is in that list, take the provider out of state and
destroy the rest — this is what was actually done, and it leaves foundry gone
with the other projects still able to assume their roles:

```bash
terraform -chdir=bootstrap state rm aws_iam_openid_connect_provider.github
make destroy STACK=bootstrap
```

Only the state bucket and its KMS key are destroyed then; the provider stays,
unmanaged, and belongs to whoever still trusts it.

After a rebuild the provider may already be unmanaged, adopted by the bootstrap
stack as `data.aws_iam_openid_connect_provider.github` rather than as a managed
resource. Then `state rm` fails with “No matching objects found” and there is
nothing to remove — `terraform -chdir=bootstrap state list | grep
aws_iam_openid_connect_provider` shows which you have, and a `data.` prefix means
the destroy cannot delete the provider at all.

Deleting a versioned bucket needs its versions removed first; `force_destroy`
is false there too.

Emptying it in advance does not work, and `make destroy` no longer tries: the
other eight stacks each rewrite their state object into this bucket on every
`terraform destroy`, including the runs where they have nothing left to delete,
so a bucket emptied before an all-stack run refills as the loop passes over them.
CloudTrail's bucket has the same shape, and that trail keeps writing until its own
stack deletes it.

So the target treats `BucketNotEmpty` as a retry: it empties the bucket named in
the error and runs that one stack again, which converges because by then nothing
is left to write to it. By hand, the same thing — empty the bucket after the
failure and repeat the single stack:

```bash
make destroy STACK=bootstrap
```

## 4. What Terraform does not own

| what | where it comes from | how to remove |
|---|---|---|
| ALB, target groups, listeners, its SGs | created by the LBC from Ingresses | § 2 — delete Ingresses and wait |
| EBS volumes from PVCs | Prometheus/Alertmanager StatefulSets | `kubectl delete pvc -A --all`, wait for CSI reclaim, or delete the EBS volumes by hand |
| Image contents of ECR | CI pushes | § 3.5 — empty before destroy |
| `app1/oauth` (Google client id + secret) | created out of band in Secrets Manager | `aws secretsmanager delete-secret --secret-id app1/oauth --force-delete-without-recovery` |
| `app1-api`, `app1-owner`… Kubernetes Secrets | created out of band in each namespace | they die with the namespaces |
| GitHub repo variables | `AWS_PUSH_ROLE_ARN`, `ECR_REGISTRY`, `AWS_RESOLVE_ROLE_ARN` | `gh variable delete NAME --repo saxeum/…` |
| KMS keys | `bootstrap`, `account`, `cluster` | destroyed with their stacks, then sit in `PendingDeletion` for 7–30 days (free) |
| Cloudflare zone and other projects' records | not this platform's | leave alone |
| local files | `terraform/bootstrap/terraform.tfstate`, `.env`, `.kubeconfig-*` | delete after § 3.9 succeeds |

## 4a. What survived a clean destroy, in practice

From an actual teardown of this platform: every stack reached `0 resources` and
the cluster and databases were gone, and these were still billing or still in
AWS.

**Versioned buckets keep refilling.** `foundry-cloudtrail-…` held 1,439 object
versions, and new ones arrived *during* the pass, so a single `aws s3 rm
--recursive` followed by `destroy` fails with `BucketNotEmpty` while
`list-objects` insists the bucket is empty. Empty in a loop until a pass deletes
nothing:

```bash
python3 - <<'EOF'
import boto3
s3 = boto3.client("s3", region_name="ap-southeast-2")
b = "<bucket>"
for attempt in range(6):
    batch = []
    for page in s3.get_paginator("list_object_versions").paginate(Bucket=b):
        batch += [{"Key": v["Key"], "VersionId": v["VersionId"]} for v in page.get("Versions", [])]
        batch += [{"Key": m["Key"], "VersionId": m["VersionId"]} for m in page.get("DeleteMarkers", [])]
        while len(batch) >= 900:
            s3.delete_objects(Bucket=b, Delete={"Objects": batch[:900], "Quiet": True}); batch = batch[900:]
    if batch:
        s3.delete_objects(Bucket=b, Delete={"Objects": batch, "Quiet": True})
    if not any(p.get("Versions") or p.get("DeleteMarkers") for p in s3.get_paginator("list_object_versions").paginate(Bucket=b)):
        break
EOF
```

**ECR needs `--force`, not a batch delete.** `batch-delete-image` removes the
listed manifests and leaves the image indexes behind: 75 images became 50 ids and
the repository delete still said `RepositoryNotEmptyException`. Two repositories
and 108 image ids went away with `--force` in one call each.

**Two EBS volumes and three log groups outlive everything else.** The
Prometheus/Alertmanager PVCs are 5 Gi and 20 Gi and are not deleted by removing
the Application, so the volumes must go by hand. And RDS **recreates** its
`/aws/rds/instance/…/postgresql` log groups while it is being deleted — delete
log groups *after* the data stack finishes, not before, or you do it twice.

**Automated RDS snapshots cannot be deleted directly.** The four that existed at
teardown were system-managed (`delete-db-snapshot` is refused); they disappear
with the instance's own cleanup, and `describe-db-snapshots` is the check that
they did.

**EKS creates its own KMS key** for secrets encryption that is not in the cluster
stack's state; it appears in `list-keys` as `dev cluster encryption key` and sits
in `PendingDeletion` like the Terraform-owned ones.

## 5. Verify it is actually gone

Each of these should print `[]` or nothing. Run them after 3.9; a leftover row is
a bill.

```bash
R=ap-southeast-2
aws eks list-clusters            --region $R --query 'clusters'          --output text
aws rds describe-db-instances    --region $R --query 'DBInstances[].DBInstanceIdentifier' --output text
aws rds describe-db-snapshots    --region $R --query 'DBSnapshots[].DBSnapshotIdentifier' --output text
aws ecr describe-repositories    --region $R --query 'repositories[].repositoryName' --output text
aws ec2 describe-vpcs            --region $R --query 'Vpcs[].VpcId'      --output text
aws ec2 describe-addresses       --region $R --query 'Addresses[].PublicIp' --output text
aws ec2 describe-volumes         --region $R --query 'Volumes[].VolumeId' --output text
aws elbv2 describe-load-balancers --region $R --query 'LoadBalancers[].LoadBalancerName' --output text
aws s3api list-buckets           --query "Buckets[?starts_with(Name,'foundry-')].Name" --output text
aws kms list-keys                --region $R --query 'Keys[].KeyId'      --output text
aws secretsmanager list-secrets  --region $R --query 'SecretList[].Name' --output text
aws sns list-topics              --region $R --query 'Topics[].TopicArn' --output text
aws logs describe-log-groups     --region $R --query 'logGroups[].logGroupName' --output text
aws wafv2 list-web-acls          --region $R --scope REGIONAL --query 'WebACLs[].Name' --output text
aws guardduty list-detectors     --region $R --query 'DetectorIds'       --output text
aws cloudtrail describe-trails   --region $R --query 'trailList[].Name'  --output text
aws iam list-roles               --query "Roles[?starts_with(RoleName,'foundry-')].RoleName" --output text
```

`aws kms list-keys` will keep listing keys that are pending deletion — they are
free, and `aws kms describe-key` shows the deletion date. Snapshots and any
CloudWatch log groups left with `infinity` retention are the two things most
likely to keep a small monthly charge alive.

## 6. What to do when a destroy refuses

| symptom | cause | fix |
|---|---|---|
| `DependencyViolation` on a subnet or VPC | an ENI survives — CNI, RDS, or the ALB | list ENIs (§ 3.6), delete the owner first |
| EKS node group delete hangs | `DeletionProtection` or a scaling activity | wait; it retries. Do not delete the ASG by hand while the node group exists |
| `BucketNotEmpty` with **zero objects listed** | versions, or objects still arriving | see below — `list-objects` shows nothing while `list-object-versions` shows thousands |
| `DBInstance … deletion protection` | § 3.4's first apply never landed | apply the branch, then destroy |
| Cloudflare provider `403` | no token in the environment | export `CLOUDFLARE_API_TOKEN`; `plan` needs it too |
| Argo recreates a namespace after you delete it | Applications were deleted but their ApplicationSet was not | § 2, in that order |

## 6a. What it costs, per the teardown that produced this document

Cost Explorer, month to date at the time of the teardown: **$76.25**, against a
pre-platform baseline of about $3.04/day on the same account. The two days of
build-out were $6.85 and $4.51.

```
Amazon Elastic Compute Cloud - Compute   $16.29
Amazon Elastic Container Service          $13.06
Amazon Virtual Private Cloud               $9.04
Amazon Elastic Load Balancing              $8.45
AWS WAF                                    $6.98
Tax                                        $6.93
EC2 - Other                                $4.77
Amazon EKS                                 $3.42
AWS Secrets Manager                        $2.30
AmazonCloudWatch                           $2.08
Amazon Relational Database Service         $1.52
AWS Key Management Service                 $0.99
```

Two things worth knowing before reading a bill after a teardown:

- **Cost Explorer lags about a day.** The day of the teardown still shows the
  platform's spend; the drop is visible the day after.
- **Tags did not help attribute it.** The stacks set `Project = foundry` via
  `default_tags`, but the cost allocation tag was never activated, so
  `group-by Type=TAG,Key=Project` returned one untagged bucket. Activate the tag
  in Billing before the next teardown if you want per-project numbers rather than
  a subtraction.

What remains billable afterwards, on this account: four foundry KMS keys in
`PendingDeletion` (the deletion window runs to 2026-12-29), the account's default
VPC (free), and Cost Explorer itself. Everything else measured zero.

## 7. Do not delete

- **Legacy project residue** (`10.42.0.0/16`, `PendingDeletion` KMS keys tagged
  for the old project, old NAT tombstones). Not foundry's, and the runbook's
  coexistence rules apply until 2026-12-28.
- **Other projects' Cloudflare records** in `foonix.net`. The edge stack owns two
  names; the zone has more than two.
- **The GitHub OIDC provider** if any other repository in the account trusts it
  (§ 3.9).
- **Volumes and snapshots you have not decided about.** Everything else here can
  be rebuilt from this repository in two to three hours; a database cannot.
  `make destroy` deletes the manual snapshots foundry's own data stack left,
  because they carry the `Project=foundry` tag § 3.4 describes. A snapshot you
  want to keep is therefore a snapshot you must copy and untag first — the sweep
  is deliberately tag-scoped so that another project's snapshots are out of
  reach.
