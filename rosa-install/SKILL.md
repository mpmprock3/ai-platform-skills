---
name: rosa-install
description: >-
  Provision and manage a ROSA Classic cluster on AWS using the rosa CLI with STS authentication.
  Use when the user asks to create, install, deploy, or spin up a ROSA cluster,
  Red Hat OpenShift on AWS, or an OpenShift cluster on Amazon Web Services.
  Also covers: adding GPU nodes, hibernating/resuming clusters, recreating admin
  credentials, and teardown.
---

# ROSA Classic Cluster Installation

## Prerequisites

Before starting, verify the following tools and access:

```
Task Progress:
- [ ] Step 1: Verify prerequisites
- [ ] Step 2: Authenticate CLI tools
- [ ] Step 3: Enable ROSA service
- [ ] Step 4: Create account-wide IAM roles
- [ ] Step 5: Create the ROSA cluster
- [ ] Step 6: Monitor installation
- [ ] Step 7: Create cluster admin
- [ ] Step 8: Verify cluster access
```

### Step 1: Verify prerequisites

Run each command and confirm output is valid:

```bash
aws --version        # AWS CLI v2 required
rosa version         # ROSA CLI required
oc version --client  # OpenShift CLI required
```

If any tool is missing:
- AWS CLI: https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html
- ROSA CLI: `rosa download rosa` or https://console.redhat.com/openshift/downloads
- OpenShift CLI: `rosa download oc`

Verify AWS credentials are configured:

```bash
aws sts get-caller-identity
```

Verify required AWS service quotas (minimum for ROSA Classic):
- EC2: Running On-Demand Standard instances >= 100 vCPUs
- VPC: VPCs per Region >= 5
- EBS: General Purpose SSD (gp3) volume storage >= 300 GiB
- ELB: Application Load Balancers per Region >= 20

### Step 2: Authenticate CLI tools

Log in to the ROSA CLI using a Red Hat offline token from https://console.redhat.com/openshift/token:

```bash
rosa login --token=<offline-access-token>
```

Verify authentication:

```bash
rosa whoami
```

### Step 3: Enable ROSA service

Ensure ROSA is enabled in the AWS account. The user must visit https://console.aws.amazon.com/rosa and click "Enable ROSA" if not already done.

Verify with:

```bash
rosa verify quota
rosa verify permissions
```

Both must report success before proceeding.

### Step 4: Create account-wide IAM roles

Create the required account-wide STS roles and policies:

```bash
rosa create account-roles --classic --mode=auto --yes
```

This creates Installer, Support, Control Plane, and Worker roles with the `ManagedOpenShift` prefix.

### Step 5: Create the ROSA cluster

> **IMPORTANT — GPU nodes:** If the user plans to run OpenShift AI, model inference,
> or any GPU workload, you **MUST** either:
> (a) Use a GPU instance type (g4dn.xlarge, g5.xlarge, etc.) as the compute machine type, OR
> (b) Create the cluster with CPU instances first, then add a GPU machine pool using
> the "Add GPU Nodes to an Existing Cluster" section below.
>
> **Do NOT create a cluster with only CPU instances (m5.xlarge) if the user needs GPUs.**
> Ask the user explicitly if they need GPU support.

**Prompt the user for these parameters (use defaults if not specified):**

| Parameter | Default | Description |
|-----------|---------|-------------|
| Cluster name | (required) | Unique name for the cluster |
| AWS region | From aws config | AWS region for deployment |
| Compute machine type | m5.xlarge | EC2 instance type for workers |
| Compute nodes | 2 | Number of worker nodes (use `--replicas`, NOT `--compute-nodes` which is deprecated) |
| Multi-AZ | No | Deploy across multiple availability zones |

**GPU instance type selection:** If using GPU instances, check availability in the target region first. Not all GPU types are available in all regions.

| Instance Type | GPU | VRAM | vCPUs | Common Regions |
|---------------|-----|------|-------|----------------|
| g5.xlarge | A10G (1) | 24 GB | 4 | us-east-1, us-west-2, eu-west-1 |
| g4dn.xlarge | T4 (1) | 16 GB | 4 | Most regions including ap-southeast-1 |
| g5.2xlarge | A10G (1) | 24 GB | 8 | us-east-1, us-west-2, eu-west-1 |
| g4dn.2xlarge | T4 (1) | 16 GB | 8 | Most regions |

To check availability: `rosa list instance-types -s --region=<REGION> | grep g[45]`

**Important:** GPU instances like g4dn.xlarge/g5.xlarge have only **4 vCPUs**. OpenShift AI control plane workloads (dashboard, pipelines, etc.) need additional CPU capacity. **Always add a general-purpose machine pool** alongside GPU workers. Use **m5.2xlarge** for RHOAI 3.4+ (dashboard pod has 9 containers needing ~3.4 CPU and 7.5Gi memory):

```bash
rosa create machinepool --cluster=<CLUSTER_NAME> --name=general --instance-type=m5.2xlarge --replicas=1 --yes
```

Create the cluster:

```bash
rosa create cluster \
  --cluster-name=<CLUSTER_NAME> \
  --sts \
  --mode=auto \
  --machine-cidr=10.0.0.0/16 \
  --service-cidr=172.30.0.0/16 \
  --pod-cidr=10.128.0.0/14 \
  --compute-machine-type=<MACHINE_TYPE> \
  --replicas=<NODE_COUNT> \
  --region=<REGION> \
  --yes
```

For multi-AZ, add `--multi-az` and set replicas to a multiple of 3.

### Step 6: Monitor installation

Watch the installation progress:

```bash
rosa logs install -c <CLUSTER_NAME> --watch
```

Check cluster status:

```bash
rosa describe cluster -c <CLUSTER_NAME> | grep State
```

> **Timing:** ROSA Classic typically takes **30-45 minutes**, but can take **up to
> 60+ minutes** in busy regions or during high-demand periods. The cluster goes through:
> `pending` → `installing` (bootstrap ~30min) → `installing` (post-bootstrap config ~15min) → `ready`.
> Transient errors during bootstrap (DNS "no such host", "connection to workload cluster
> is down", "etcd operator retrying") are **normal** — do not abort unless the cluster
> has been installing for more than 90 minutes.

Wait until `State` shows `ready`. Do NOT proceed until the cluster is ready.

### Step 7: Create cluster admin and get console URL

Create an admin user for cluster access:

```bash
rosa create admin -c <CLUSTER_NAME>
```

Save the output — it contains the admin credentials and API URL. The admin user takes ~1-2 minutes to provision.

Get the OpenShift Console URL and API URL:

```bash
rosa describe cluster -c <CLUSTER_NAME> -o json | python3 -c "
import sys, json
d = json.load(sys.stdin)
print('API URL:    ', d.get('api', {}).get('url', ''))
print('Console URL:', d.get('console', {}).get('url', ''))
"
```

**Present these credentials to the user:**

| Field | Value |
|-------|-------|
| Console URL | `https://console-openshift-console.apps.<CLUSTER_NAME>.<DOMAIN>` |
| API URL | `https://api.<CLUSTER_NAME>.<DOMAIN>:6443` |
| Username | `cluster-admin` |
| Password | *(from `rosa create admin` output)* |

The Console URL opens the OpenShift web dashboard. The API URL is used for `oc login`.

### Step 8: Verify cluster access

Wait ~1-2 minutes for admin user propagation, then log in:

```bash
oc login <API_URL> --username cluster-admin --password <PASSWORD> --insecure-skip-tls-verify=true
```

> **Note:** `--insecure-skip-tls-verify=true` is needed because ROSA clusters use
> self-signed certificates by default. You'll see a warning — this is expected.

Verify access:

```bash
oc get nodes
oc get clusterversion
```

Confirm all nodes are `Ready` and the cluster version matches expectations.

---

## Recreate Cluster Admin

If you lose the admin password or need fresh credentials (e.g., for a new terminal session), delete and recreate the admin user:

```bash
rosa delete admin -c <CLUSTER_NAME> --yes
```

Wait ~1 minute, then create a new admin:

```bash
rosa create admin -c <CLUSTER_NAME>
```

The new password takes ~1-2 minutes to become active. The old password is immediately invalidated.

---

## Add GPU Nodes to an Existing Cluster

> **When to use:** The cluster was created with CPU-only instances (e.g., m5.xlarge)
> and now needs GPU capacity for OpenShift AI / model inference. This is also the
> correct approach when the initial cluster creation used CPU nodes — add GPUs as a
> separate machine pool rather than recreating the cluster.

### Step 1: Check available GPU instance types in the cluster's region

```bash
REGION=$(rosa describe cluster -c <CLUSTER_NAME> -o json | python3 -c "import sys,json; print(json.load(sys.stdin)['region']['id'])")
rosa list instance-types -s --region="$REGION" 2>&1 | grep -E "^g[45]"
```

**GPU instance type reference:**

| Instance Type | GPU | VRAM | vCPUs | RAM | Best For |
|---------------|-----|------|-------|-----|----------|
| g4dn.xlarge | T4 (1) | 16 GB | 4 | 16 GB | Small models (7-8B params), widest regional availability |
| g4dn.2xlarge | T4 (1) | 16 GB | 8 | 32 GB | Small models with more CPU headroom |
| g5.xlarge | A10G (1) | 24 GB | 4 | 16 GB | Medium models, faster inference than T4 |
| g5.2xlarge | A10G (1) | 24 GB | 8 | 32 GB | Medium models with more CPU headroom |
| g5.4xlarge | A10G (1) | 24 GB | 16 | 64 GB | Models needing more CPU/RAM alongside GPU |
| g5.12xlarge | A10G (4) | 96 GB | 48 | 192 GB | Large models (70B params) |
| p4d.24xlarge | A100 (8) | 320 GB | 96 | 1152 GB | Very large models, training workloads |

If the preferred type is not listed, use the fallback: **g4dn.xlarge** (available in most regions).

### Step 2: Create a GPU machine pool

```bash
rosa create machinepool \
  --cluster=<CLUSTER_NAME> \
  --name=gpu \
  --instance-type=<GPU_INSTANCE_TYPE> \
  --replicas=<GPU_NODE_COUNT> \
  --yes
```

Example for 2 nodes with NVIDIA T4:

```bash
rosa create machinepool --cluster=<CLUSTER_NAME> --name=gpu --instance-type=g4dn.xlarge --replicas=2 --yes
```

### Step 3: Also add a general-purpose machine pool (if not present)

GPU instances have limited vCPUs (4 on xlarge). OpenShift AI control plane pods
(dashboard, pipelines, model controller) need CPU capacity. **Without this, pods
will be stuck in Pending with "Insufficient cpu".**

```bash
# Check if a general-purpose pool already exists
rosa list machinepools --cluster=<CLUSTER_NAME>

# If only GPU and default pools exist, add one:
# Use m5.2xlarge for RHOAI 3.4+ (dashboard needs ~3.4 CPU and 7.5Gi)
rosa create machinepool --cluster=<CLUSTER_NAME> --name=general --instance-type=m5.2xlarge --replicas=1 --yes
```

### Step 4: Wait for GPU nodes to join and verify

```bash
# Watch for new nodes (takes 3-5 minutes)
oc get nodes -w

# Verify GPU nodes are labeled (after NFD and GPU Operator are installed)
oc get nodes -l nvidia.com/gpu.present=true

# Check GPU capacity
oc get nodes -l nvidia.com/gpu.present=true -o custom-columns='NAME:.metadata.name,GPU:.status.capacity.nvidia\.com/gpu,INSTANCE:.metadata.labels.node\.kubernetes\.io/instance-type'
```

### Step 5: Manage GPU machine pools

```bash
# List all machine pools
rosa list machinepools --cluster=<CLUSTER_NAME>

# Scale GPU nodes up/down
rosa edit machinepool --cluster=<CLUSTER_NAME> --replicas=<COUNT> gpu

# Delete the GPU machine pool
rosa delete machinepool --cluster=<CLUSTER_NAME> gpu --yes
```

---

## Hibernate and Resume Cluster

> **When to use:** To stop incurring compute charges when the cluster is not in use
> (e.g., overnight, weekends, between demos). Hibernation stops all EC2 instances
> but preserves the cluster configuration, storage, and network resources.
> **Note:** EBS volumes and Elastic IPs still incur charges during hibernation.

### Hibernate (stop the cluster)

```bash
rosa hibernate cluster -c <CLUSTER_NAME> --yes
```

Verify the cluster enters hibernating state:

```bash
rosa describe cluster -c <CLUSTER_NAME> | grep State
# Should show: hibernating → eventually "hibernating"
```

Hibernation takes ~5 minutes. All nodes are stopped and the API server becomes unreachable.

### Resume (start the cluster)

```bash
rosa resume cluster -c <CLUSTER_NAME> --yes
```

Monitor the resume process:

```bash
rosa describe cluster -c <CLUSTER_NAME> | grep State
# States: resuming → waiting → ready
```

Resume takes ~10-15 minutes. The cluster admin credentials remain valid — no need
to recreate them. After resume, verify access:

```bash
oc login <API_URL> --username cluster-admin --password <PASSWORD>
oc get nodes
# All nodes should return to Ready
```

### Important notes on hibernation

- **Admin credentials persist** across hibernate/resume — no need to recreate
- **Persistent volumes (EBS) are preserved** — data is not lost
- **EBS and Elastic IP charges continue** during hibernation — only EC2 compute stops
- **DNS records remain** — same API URL and Console URL after resume
- **Long hibernation (>30 days)** may cause certificate expiry issues; resume periodically
- **Do NOT hibernate during cluster upgrades** or operator installations

---

## Teardown

### Step 1: Get the cluster ID (needed for IAM cleanup later)

```bash
CLUSTER_ID=$(rosa describe cluster -c <CLUSTER_NAME> -o json | python3 -c "import sys,json; print(json.load(sys.stdin)['id'])")
echo "Cluster ID: $CLUSTER_ID"
```

Save this ID — you'll need it after the cluster is deleted.

### Step 2: Delete the cluster

```bash
rosa delete cluster -c <CLUSTER_NAME> --yes
```

Monitor deletion (takes ~10-15 minutes):

```bash
rosa logs uninstall -c <CLUSTER_NAME> --watch
```

Or check status periodically:

```bash
rosa describe cluster -c <CLUSTER_NAME> | grep State
# uninstalling → eventually the cluster disappears
```

### Step 3: Clean up IAM resources (AFTER cluster is fully deleted)

> **IMPORTANT:** These commands will **fail** if the cluster is still in `uninstalling`
> state. Wait until `rosa describe cluster -c <CLUSTER_NAME>` returns "no cluster with
> identifier" before running them.

```bash
rosa delete operator-roles -c <CLUSTER_ID> --mode=auto --yes
rosa delete oidc-provider -c <CLUSTER_ID> --mode=auto --yes
```

### Step 4: Remove account-wide roles (only if no other ROSA clusters exist)

```bash
# Check for other clusters first
rosa list clusters

# Only if no clusters remain:
rosa delete account-roles --mode=auto --yes
```

---

## Troubleshooting

| Issue | Resolution |
|-------|-----------|
| `rosa verify quota` fails | Request quota increase via AWS Service Quotas console |
| Cluster stuck in `installing` | Check `rosa logs install -c <name>` for errors; common cause is insufficient quota or VPC conflicts |
| `oc login` fails after admin create | Wait 2-3 minutes for admin user propagation |
| Permission errors during create | Ensure `rosa verify permissions` passes; check AWS IAM policies |
| Machine type not found in region | GPU types vary by region. Use `rosa list instance-types -s --region=<REGION>` to check. Fallback: g4dn.xlarge is available in most regions |
| Dashboard/AI pods Pending (insufficient CPU) | GPU instances have few vCPUs. Add a general-purpose machine pool: `rosa create machinepool --cluster=<NAME> --name=general --instance-type=m5.xlarge --replicas=1 --yes` |
| `oc login` TLS handshake timeout | Cluster may still be starting. Wait and retry. Use `--insecure-skip-tls-verify=true` flag |
| Operator roles/OIDC delete fails ("cluster is uninstalling") | These can only be cleaned up AFTER the cluster is fully deleted. Wait until `rosa describe cluster` returns "no cluster with identifier" |
| List all clusters | `rosa list clusters` — shows all clusters with their state |
