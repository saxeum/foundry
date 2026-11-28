# Runbook — take the whole platform down

**Use when** foundry is being retired, or torn down to be rebuilt from scratch.
**Time** one to two hours, most of it waiting on RDS snapshots, EKS deletion and
S3 bucket emptying.
**Authority** the destroys are the human's. An agent may prepare this, plan it
and report what it would delete; it does not run a destroy on this platform.
**Reversible?** No. Snapshots and KMS keys are the only things that survive, and
both have expiry.

Read [§ 4 What Terraform does not own](#4-what-terraform-does-not-own) before
starting: several resources keep billing after every stack is destroyed.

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
cd terraform
```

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

If one is left behind, it is because the controller is already gone; delete the
ALB and its target groups in the console or with `aws elbv2 delete-…`, then
re-check the security groups it made (`k8s-foundry-*` in `network`'s SG list).

## 3. Destroy the stacks, leaf to root

Never one `terraform destroy -target`. Each stack reads remote state from those
below it, and a targeted destroy leaves the readers pointing at nothing.

### 3.1 `argocd`

```bash
terraform -chdir=argocd destroy
```

### 3.2 `edge`

```bash
terraform -chdir=edge destroy -var zone=foonix.net \
  -var alb_hostname=<the ALB hostname you applied with>
```

If the ALB is already gone, pass nothing for `alb_hostname`: the two app records
are destroyed either way, which is what a teardown wants.

This removes the ACM certificate, the WAF ACL and its log group, the ALB log
bucket (lifecycle-expired objects may need emptying), the LBC Helm release, the
Alertmanager role, and the two Cloudflare records it created
(`app1.foonix.net`, `dev-app1.foonix.net`). If the certificate is in use by
anything else the destroy is refused — that refusal is correct; find the user.

Set `CLOUDFLARE_API_TOKEN` first, or the provider fails before deleting
anything.

### 3.3 `cluster`

```bash
terraform -chdir=cluster destroy
```

Order inside the stack is node group → addons → control plane → launch template
→ bastion. It fails if pods with EBS volumes are still bound: the CSI driver's
volumes must be reclaimed first (see § 6).

### 3.4 `data`

Deletion protection is on, and staging takes a final snapshot, so this is
deliberate two-step:

```bash
# in a branch, and merged like any other change:
#   deletion_protection = false
#   skip_final_snapshot = false     (it is already false for staging, true for dev)
terraform -chdir=data apply
terraform -chdir=data destroy
```

`dev` is destroyed with `skip_final_snapshot = true` on purpose; if you want a
copy, change it in the same branch before the destroy.

### 3.5 `registry`

```bash
for r in app1-api app1-web; do
  aws ecr batch-delete-image --region ap-southeast-2 --repository-name "$r" \
    --image-ids "$(aws ecr list-images --region ap-southeast-2 \
      --repository-name "$r" --query 'imageIds' --output json)"
done
terraform -chdir=registry destroy
```

An ECR repository with images in it refuses to delete. Empty it first; the
lifecycle policy keeps the 20 most recent tagged images and expires untagged
ones after 7 days, which is plenty to block you.

### 3.6 `network`

```bash
terraform -chdir=network destroy
```

Refuses while any ENI still exists in a subnet — nearly always the VPC CNI's
leftover `aws-K8S-i-…` interfaces after a stuck EKS deletion, or the RDS ENI if
3.4 did not finish. Find them:

```bash
aws ec2 describe-network-interfaces --region ap-southeast-2 \
  --query 'NetworkInterfaces[].[NetworkInterfaceId,Description,Status]' --output table
```

The NAT gateway and its EIP must be gone before the VPC: an EIP still attached
keeps billing monthly.

### 3.7 `account`

```bash
terraform -chdir=account destroy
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
terraform -chdir=alerts destroy
```

Removes the SNS topic, its subscription and the monthly budget. Do this after
`account` so nothing alerts during the teardown.

### 3.9 `bootstrap`, last

```bash
terraform -chdir=bootstrap destroy
```

This deletes the S3 state bucket every other stack wrote to, and the **GitHub
OIDC provider**, which is account-wide: every other repository in this account
that assumes a role via GitHub Actions trusts that provider. Deleting it breaks
them. If foundry is not the only thing here, keep the provider
(`-target` is fine for this single resource) and delete only the bucket.

Deleting a versioned bucket needs its versions removed first; `force_destroy`
is false there too.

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
| `BucketNotEmpty` | versions, not objects | `aws s3api delete-objects` over `list-object-versions`, or flip `force_destroy` in a branch |
| `DBInstance … deletion protection` | § 3.4's first apply never landed | apply the branch, then destroy |
| Cloudflare provider `403` | no token in the environment | export `CLOUDFLARE_API_TOKEN`; `plan` needs it too |
| Argo recreates a namespace after you delete it | Applications were deleted but their ApplicationSet was not | § 2, in that order |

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
