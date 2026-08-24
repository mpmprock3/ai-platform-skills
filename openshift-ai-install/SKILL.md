---
name: openshift-ai-install
description: >-
  Install Red Hat OpenShift AI with all dependencies (cert-manager, Connectivity Link,
  NFD, NVIDIA GPU Operator) on an existing OpenShift or ROSA cluster. Use when the user
  asks to install OpenShift AI, RHOAI, Red Hat AI platform, or set up AI/ML capabilities
  on their OpenShift cluster.
---

# OpenShift AI Installation

Installs OpenShift AI Self-Managed 3.x (latest stable) with GPU support on an existing OpenShift 4.19+ cluster.

> **Channel:** This skill uses `stable-3.x` which always installs the **latest stable
> 3.x release**. To check the current version: `oc get csv -n redhat-ods-operator | grep rhods`

## Prerequisites

Verify before starting:

```bash
oc whoami                    # Must be cluster-admin
oc get clusterversion        # Must be 4.19+
oc get sc                    # Must have a default StorageClass
```

If not connected to a cluster, use the `rosa-install` skill first.

### Ensure GPU nodes exist

**MANDATORY if deploying AI models or GPU workloads.** Check for GPU machine pools:

```bash
rosa list machinepools --cluster=<CLUSTER_NAME> | grep -iE "g4dn|g5|p4d|gpu"
```

If no GPU machine pool exists, add one **before proceeding**:

```bash
# Check available GPU types in the region
REGION=$(rosa describe cluster -c <CLUSTER_NAME> -o json | python3 -c "import sys,json; print(json.load(sys.stdin)['region']['id'])")
rosa list instance-types -s --region="$REGION" 2>&1 | grep -E "^g[45]"

# Add GPU machine pool (g4dn.xlarge works in most regions)
rosa create machinepool --cluster=<CLUSTER_NAME> --name=gpu --instance-type=g4dn.xlarge --replicas=2 --yes
```

### Ensure a general-purpose machine pool exists

> **CRITICAL:** GPU instances (g4dn.xlarge, g5.xlarge) have only **4 vCPUs**. OpenShift
> AI deploys many control plane pods (dashboard, pipelines, model controller, kserve,
> trustyai, etc.) that need CPU. Without a general-purpose machine pool, these pods
> will be **stuck in Pending with "Insufficient cpu"** — especially the `rhods-dashboard`
> pod which runs up to **9 containers per replica** in RHOAI 3.4+ (requiring ~3.4 CPU
> and 7.5Gi memory).

```bash
# Check if a general-purpose pool already exists
rosa list machinepools --cluster=<CLUSTER_NAME>

# If only GPU (or default small) pools exist, add one:
# Use m5.2xlarge for RHOAI 3.4+ (dashboard needs ~3.4 CPU and 7.5Gi)
rosa create machinepool --cluster=<CLUSTER_NAME> --name=general --instance-type=m5.2xlarge --replicas=1 --yes
```

**If pods are already stuck in Pending**, apply the immediate fix while the new node joins:

```bash
# Immediate fix: scale dashboard to 1 replica (frees scheduling pressure)
oc scale deployment rhods-dashboard -n redhat-ods-applications --replicas=1
```

---

## Installation Workflow

```
Task Progress:
- [ ] Phase 1: Install core operators (cert-manager, Connectivity Link, RHOAI)
- [ ] Phase 2: Install GPU support (NFD, NVIDIA GPU Operator, LeaderWorkerSet)
- [ ] Phase 2.5: Deploy MaaS gateway (MUST happen before Phase 3 if modelsAsService is Managed)
- [ ] Phase 3: Configure OpenShift AI (DSCInitialization, DataScienceCluster)
- [ ] Phase 4: Verify deployment
```

> **CRITICAL ORDERING:** If you plan to enable `modelsAsService: Managed` in the
> DataScienceCluster, the MaaS gateway (`maas-default-gateway` in `openshift-ingress`)
> **must exist first**. The DSC controller checks for the gateway and will report
> `ModelsAsServiceReady: Error` if it's missing, blocking the DSC from reaching Ready.

---

## Phase 1: Install Core Operators

> **Parallel installation:** All operator subscriptions can be applied at once — OLM
> handles dependencies automatically. However, wait for all CSVs to reach `Succeeded`
> before creating operator instances (Kuadrant, NFD, ClusterPolicy).
>
> **CSV verification:** Multiple CSVs exist per namespace (e.g., authorino, limitador
> appear everywhere). Always grep for the **specific operator name** when checking:
> `oc get csv -n <ns> | grep <operator-name>` — do NOT use `items[0]` or `-w` alone.

### 1.1 cert-manager Operator

```bash
oc apply -f - <<'EOF'
apiVersion: v1
kind: Namespace
metadata:
  name: cert-manager-operator
---
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: cert-manager-operator
  namespace: cert-manager-operator
spec:
  targetNamespaces: []
  upgradeStrategy: Default
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: openshift-cert-manager-operator
  namespace: cert-manager-operator
spec:
  channel: stable-v1
  installPlanApproval: Automatic
  name: openshift-cert-manager-operator
  source: redhat-operators
  sourceNamespace: openshift-marketplace
EOF
```

**Wait and verify:**

```bash
oc get csv -n cert-manager-operator -w
# Wait until PHASE shows "Succeeded"
oc get pods -n cert-manager
# All pods must be Running
```

### 1.2 Red Hat Connectivity Link (Kuadrant)

```bash
oc apply -f - <<'EOF'
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: rhcl-operator
  namespace: openshift-operators
spec:
  channel: stable
  installPlanApproval: Automatic
  name: rhcl-operator
  source: redhat-operators
  sourceNamespace: openshift-marketplace
EOF
```

**Wait for operator, then create Kuadrant instance:**

```bash
oc get csv -n openshift-operators | grep rhcl
# Wait until Succeeded

oc apply -f - <<'EOF'
apiVersion: v1
kind: Namespace
metadata:
  name: kuadrant-system
---
apiVersion: kuadrant.io/v1beta1
kind: Kuadrant
metadata:
  name: kuadrant
  namespace: kuadrant-system
spec:
  observability: {}
EOF
```

**Verify:**

```bash
oc get kuadrant -n kuadrant-system
oc get pods -n kuadrant-system
```

### 1.3 Red Hat OpenShift AI Operator

```bash
oc apply -f - <<'EOF'
apiVersion: v1
kind: Namespace
metadata:
  name: redhat-ods-operator
---
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: rhods-operator
  namespace: redhat-ods-operator
spec:
  targetNamespaces: []
  upgradeStrategy: Default
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: rhods-operator
  namespace: redhat-ods-operator
spec:
  channel: stable-3.x
  installPlanApproval: Automatic
  name: rhods-operator
  source: redhat-operators
  sourceNamespace: openshift-marketplace
EOF
```

**Verify:**

```bash
oc get csv -n redhat-ods-operator -w
# Wait until PHASE shows "Succeeded"
```

---

## Phase 2: Install GPU Support

### 2.1 Node Feature Discovery (NFD)

```bash
oc apply -f - <<'EOF'
apiVersion: v1
kind: Namespace
metadata:
  name: openshift-nfd
---
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: nfd-operator
  namespace: openshift-nfd
spec:
  targetNamespaces:
  - openshift-nfd
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: nfd
  namespace: openshift-nfd
spec:
  channel: stable
  installPlanApproval: Automatic
  name: nfd
  source: redhat-operators
  sourceNamespace: openshift-marketplace
EOF
```

**Wait for operator, then create NFD instance:**

```bash
oc get csv -n openshift-nfd -w
# Wait until Succeeded

oc apply -f - <<'EOF'
apiVersion: nfd.openshift.io/v1
kind: NodeFeatureDiscovery
metadata:
  name: nfd-instance
  namespace: openshift-nfd
spec:
  enableTaints: false
  operand:
    servicePort: 12000
  prunerOnDelete: false
  topologyUpdater: false
  workerConfig:
    configData: |
      core:
        sleepInterval: 60s
      sources:
        pci:
          deviceClassWhitelist:
            - "0200"
            - "03"
            - "12"
          deviceLabelFields:
            - "vendor"
EOF
```

**Verify:**

```bash
oc get nodefeaturediscovery -n openshift-nfd
oc get nodes -o json | jq '.items[].metadata.labels | keys[]' | grep feature.node
```

### 2.2 NVIDIA GPU Operator

> **CRITICAL: GPU Operator channel must be compatible with RHOAI vLLM runtime.**
> RHOAI 3.4+ ships vLLM v0.18+ which requires CUDA 12.6+. The GPU Operator
> channel determines the NVIDIA driver version and thus the CUDA version:
>
> | GPU Operator Channel | NVIDIA Driver | CUDA Version | Compatible with RHOAI |
> |---------------------|---------------|-------------|----------------------|
> | v24.9 | 550.x | 12.4 | 3.3.x only |
> | v25.3 / v25.10 | 560.x+ | 12.6+ | 3.4.x |
> | v26.3 (default) | 580.x+ | 13.0 | 3.4.x+ (recommended) |
>
> **Always use the default channel** (`v26.3` or later) unless you have a specific
> reason to pin to an older version. Using v24.9 with RHOAI 3.4+ will cause vLLM
> to crash with "NVIDIA driver on your system is too old".
>
> To check available channels:
> ```bash
> oc get packagemanifest gpu-operator-certified -n openshift-marketplace -o jsonpath='{.status.defaultChannel}'
> ```

```bash
oc apply -f - <<'EOF'
apiVersion: v1
kind: Namespace
metadata:
  name: nvidia-gpu-operator
---
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: nvidia-gpu-operator-group
  namespace: nvidia-gpu-operator
spec:
  targetNamespaces:
  - nvidia-gpu-operator
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: gpu-operator-certified
  namespace: nvidia-gpu-operator
spec:
  channel: v26.3
  installPlanApproval: Automatic
  name: gpu-operator-certified
  source: certified-operators
  sourceNamespace: openshift-marketplace
EOF
```

**Wait for operator, then create ClusterPolicy:**

```bash
oc get csv -n nvidia-gpu-operator -w
# Wait until Succeeded

oc apply -f - <<'EOF'
apiVersion: nvidia.com/v1
kind: ClusterPolicy
metadata:
  name: gpu-cluster-policy
spec:
  daemonsets: {}
  dcgm:
    enabled: true
  dcgmExporter:
    enabled: true
  devicePlugin:
    enabled: true
  driver:
    enabled: true
    upgradePolicy:
      autoUpgrade: true
      maxParallelUpgrades: 1
      maxUnavailable: 25%
  gfd:
    enabled: true
  mig:
    strategy: single
  migManager:
    enabled: true
  nodeStatusExporter:
    enabled: true
  operator:
    defaultRuntime: crio
    runtimeClass: nvidia
    use_ocp_driver_toolkit: true
  toolkit:
    enabled: true
    installDir: /usr/local/nvidia
  validator:
    plugin:
      env:
      - name: WITH_WORKLOAD
        value: "false"
  vfioManager:
    enabled: true
  vgpuDeviceManager:
    enabled: false
  vgpuManager:
    enabled: false
EOF
```

**Verify (requires GPU nodes in the cluster):**

```bash
oc get clusterpolicy
oc get pods -n nvidia-gpu-operator
oc get nodes -l nvidia.com/gpu.present=true
```

### 2.3 LeaderWorkerSet Operator

Required for LLMInferenceService (MaaS model deployments). This operator only supports
`OwnNamespace` install mode — it **must** be installed in its own namespace with its own
OperatorGroup. Installing it in `openshift-operators` will fail with `UnsupportedOperatorGroup`.

```bash
oc apply -f - <<'EOF'
apiVersion: v1
kind: Namespace
metadata:
  name: openshift-leader-worker-set
---
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: leader-worker-set
  namespace: openshift-leader-worker-set
spec:
  targetNamespaces:
  - openshift-leader-worker-set
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: leader-worker-set
  namespace: openshift-leader-worker-set
spec:
  channel: stable-v1.0
  installPlanApproval: Automatic
  name: leader-worker-set
  source: redhat-operators
  sourceNamespace: openshift-marketplace
EOF
```

**Verify:**

```bash
oc get csv -n openshift-leader-worker-set | grep leader
# Wait until PHASE shows "Succeeded"
oc get crd leaderworkersets.leaderworkerset.x-k8s.io
# CRD must exist
```

---

## Phase 2.5: Deploy MaaS Gateway (Pre-requisite for Phase 3)

> **This step MUST happen before creating the DataScienceCluster with
> `modelsAsService: Managed`.** The DSC controller validates that the gateway
> `openshift-ingress/maas-default-gateway` exists. Without it, the DSC will be
> stuck in `Not Ready` with error: "gateway openshift-ingress/maas-default-gateway
> not found".

> **CRITICAL: Detect the correct gateway controller first.** Different OpenShift
> versions use different controllers. Using the wrong one causes the gateway to
> stay in "Waiting for controller" indefinitely.

```bash
# Check which gateway controller is active on this cluster
oc get gatewayclass -o custom-columns='NAME:.metadata.name,CONTROLLER:.spec.controllerName' 2>/dev/null
# If data-science-gateway-class exists, use its controllerName for maas-gateway-class
```

```bash
oc apply -f - <<'EOF'
apiVersion: gateway.networking.k8s.io/v1
kind: GatewayClass
metadata:
  name: maas-gateway-class
spec:
  # ROSA / OpenShift 4.19+: use openshift.io/gateway-controller/v1
  # Upstream Istio deployments: use istio.io/gateway-controller
  # Check existing GatewayClass for the correct controllerName
  controllerName: openshift.io/gateway-controller/v1
---
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: maas-default-gateway
  namespace: openshift-ingress
  labels:
    gateway.opendatahub.io/maas: "true"
spec:
  gatewayClassName: maas-gateway-class
  listeners:
    - name: https
      port: 443
      protocol: HTTPS
      tls:
        mode: Terminate
        certificateRefs:
          - name: maas-gateway-tls
            kind: Secret
      allowedRoutes:
        namespaces:
          from: All
EOF
```

**Verify the gateway is Accepted and Programmed:**

```bash
oc get gateway maas-default-gateway -n openshift-ingress -o jsonpath='{.status.conditions}' | python3 -c "
import sys, json
for c in json.load(sys.stdin):
    print(f\"{c['type']}: {c['status']} - {c.get('message','')}\")
"
# Both Accepted and Programmed must show True
# If "Waiting for controller" — the GatewayClass controllerName is wrong
```

---

## Phase 3: Configure OpenShift AI

### 3.1 DSCInitialization

> **Note:** The RHOAI operator auto-creates a default DSCInitialization. Running
> `oc apply` may show a warning about "missing kubectl.kubernetes.io/last-applied-configuration
> annotation" — this is **expected and harmless**.

```bash
oc apply -f - <<'EOF'
apiVersion: dscinitialization.opendatahub.io/v2
kind: DSCInitialization
metadata:
  name: default-dsci
spec:
  applicationsNamespace: redhat-ods-applications
  monitoring:
    managementState: Managed
    metrics: {}
    namespace: redhat-ods-monitoring
  trustedCABundle:
    customCABundle: ""
    managementState: Managed
EOF
```

### 3.2 DataScienceCluster

Apply the primary configuration. See [manifests/datasciencecluster.yaml](manifests/datasciencecluster.yaml) for the full reference.

```bash
oc apply -f - <<'EOF'
apiVersion: datasciencecluster.opendatahub.io/v2
kind: DataScienceCluster
metadata:
  name: default-dsc
spec:
  components:
    dashboard:
      managementState: Managed
    kserve:
      managementState: Managed
      modelsAsService:
        managementState: Managed
      nim:
        managementState: Managed
      rawDeploymentServiceConfig: Headless
    workbenches:
      managementState: Managed
      workbenchNamespace: rhods-notebooks
    modelregistry:
      managementState: Managed
      registriesNamespace: rhoai-model-registries
    aipipelines:
      argoWorkflowsControllers:
        managementState: Managed
      managementState: Managed
    trustyai:
      managementState: Managed
    kueue:
      managementState: Removed
    ray:
      managementState: Removed
    trainingoperator:
      managementState: Removed
EOF
```

---

## Phase 4: Verify Deployment

### 4.1 Check DataScienceCluster status

```bash
oc get datasciencecluster default-dsc -o jsonpath='{.status.phase}'
# Must show "Ready"
```

If NOT Ready, check which components are blocking:

```bash
oc get datasciencecluster default-dsc -o json | python3 -c "
import sys, json
d = json.load(sys.stdin)
for c in d.get('status',{}).get('conditions',[]):
    if c.get('status') == 'False' and c.get('reason') != 'Removed':
        print(f\"  NOT READY: [{c.get('type')}] {c.get('message','')[:200]}\")
"
```

### 4.2 Check for Pending pods (common issue)

> **This is the most common post-install problem.** GPU instances have limited vCPUs,
> so OpenShift AI pods frequently get stuck in Pending.

```bash
oc get pods -n redhat-ods-applications --field-selector=status.phase=Pending
```

**If any pods are Pending (especially rhods-dashboard):**

```bash
# Immediate fix: scale dashboard to 1 replica
oc scale deployment rhods-dashboard -n redhat-ods-applications --replicas=1

# Permanent fix: add a general-purpose machine pool
rosa create machinepool --cluster=<CLUSTER_NAME> --name=general --instance-type=m5.xlarge --replicas=1 --yes
# Wait 3-5 minutes for the node to join, then the remaining Pending pods will schedule
```

### 4.3 Verify all components

```bash
oc get pods -n redhat-ods-applications
# All pods Running/Completed

oc get pods -n redhat-ods-monitoring
# Monitoring pods Running

oc get route -n redhat-ods-applications | grep dashboard
# Dashboard route should be available

oc get nodes -l nvidia.com/gpu.present=true
# GPU nodes should be listed (if GPU machine pool was added)
```

Access the OpenShift AI dashboard at the route URL to confirm the UI is operational.

---

## Troubleshooting

| Issue | Resolution |
|-------|-----------|
| CSV stuck in `Pending` | Check `oc get installplan -n <ns>` — approve manual plans |
| DataScienceCluster not Ready | `oc describe datasciencecluster default-dsc` — check conditions for specific component errors |
| ModelsAsServiceReady: Error (gateway not found) | Deploy the MaaS gateway in Phase 2.5 **before** creating the DataScienceCluster. The gateway `openshift-ingress/maas-default-gateway` must exist first |
| Dashboard pods Pending (insufficient CPU) | GPU instances have only 4 vCPUs. RHOAI 3.4+ dashboard has 9 containers needing ~3.4 CPU. Fix: (1) Scale to 1 replica, (2) Add infra node toleration, or (3) Use m5.2xlarge general pool. See Upgrade section for commands |
| ClusterPolicy rejected (spec.daemonsets required) | The `daemonsets: {}` field is required in the ClusterPolicy spec. Ensure it's present |
| LeaderWorkerSet CSV Failed (UnsupportedOperatorGroup) | LWS only supports `OwnNamespace` install mode. Install in `openshift-leader-worker-set` namespace with its own OperatorGroup, NOT in `openshift-operators` |
| LLMInferenceService ReconcileMultiNodeWorkloadError | Install the LeaderWorkerSet operator first (Phase 2.3). The LLMInferenceService controller requires the LeaderWorkerSet CRD even for single-node deployments |
| CSV check returns wrong operator (e.g., authorino) | Multiple CSVs exist per namespace. Verify the specific CSV by name: `oc get csv -n <ns> \| grep <operator-name>` instead of checking `items[0]` |
| GPU nodes not detected | Verify NFD labels exist; check GPU Operator pods for driver install errors |
| Connectivity Link pods failing | Ensure cert-manager is healthy first; check `oc logs` in kuadrant-system |
| DSCInitialization "missing annotation" warning | Expected — the operator auto-creates it. `oc apply` patches it correctly |
| MaaS gateway "Waiting for controller" | GatewayClass controllerName is wrong. On ROSA/OCP 4.19+, use `openshift.io/gateway-controller/v1` not `istio.io/gateway-controller`. Check: `oc get gatewayclass -o custom-columns='NAME:.metadata.name,CONTROLLER:.spec.controllerName'` |
| maas-api deployment stuck after upgrade | Immutable selector field changed between versions. Delete the deployment: `oc delete deployment maas-api -n redhat-ods-applications`. Operator recreates it |
| Post-upgrade dashboard can't schedule | Dashboard grew from 5 to 9 containers in 3.4+. Needs ~3.4 CPU and 7.5Gi. Use m5.2xlarge general pool or tolerate infra nodes |
| vLLM crash: "NVIDIA driver too old" | GPU Operator v24.9 ships CUDA 12.4, but RHOAI 3.4+ vLLM requires CUDA 12.6+. Upgrade GPU Operator to v26.3+. See Phase 2.2 for channel/CUDA compatibility table |
| GPU Operator ClusterPolicy stuck notReady after upgrade | The v26.3 upgrade controller may panic. Fix: `oc delete clusterpolicy gpu-cluster-policy` then recreate it. Driver pods will be redeployed |
| Wrong vLLM image (`vllm/vllm-openai:latest`) | Never use upstream vLLM image. Auto-detect from cluster: `oc get configmap kserve-parameters -n redhat-ods-applications -o jsonpath='{.data.kserve-llm-d-nvidia-cuda}'` |

---

## Upgrade OpenShift AI

To upgrade an existing OpenShift AI installation to the latest version:

### Check current version

```bash
oc get csv -n redhat-ods-operator | grep rhods
# Shows current version, e.g., rhods-operator.3.3.1
```

### Check available versions

```bash
oc get packagemanifest rhods-operator -n openshift-marketplace -o json | python3 -c "
import sys, json
d = json.load(sys.stdin)
channels = d.get('status', {}).get('channels', [])
print('Available channels:')
for ch in sorted(channels, key=lambda x: x['name']):
    print(f\"  {ch['name']:20s} -> {ch['currentCSV']}\")
print(f\"\\nDefault channel: {d.get('status',{}).get('defaultChannel','')}\")
"
```

### Upgrade by changing the subscription channel

```bash
oc patch subscription rhods-operator -n redhat-ods-operator \
  --type=merge \
  -p '{"spec":{"channel":"stable-3.x"}}'
```

Replace `stable-3.x` with the desired channel (e.g., `stable-3.4` for a specific
minor version). OLM will automatically upgrade the operator.

### Monitor the upgrade

```bash
# Watch the CSV transition
oc get csv -n redhat-ods-operator -w

# Check DSC status after upgrade
oc get datasciencecluster default-dsc -o jsonpath='{.status.phase}'
# Should return to "Ready" after reconciliation
```

> **Important:** Do NOT hibernate the cluster during an upgrade. Wait for all CSVs
> to reach `Succeeded` and the DataScienceCluster to return to `Ready`.

### Known post-upgrade issues

**1. maas-api deployment stuck (immutable selector field):**
After upgrading (e.g., 3.3.x → 3.4.x), the maas-api deployment may fail because
the upgrade changes pod labels, but the deployment selector is immutable. Fix:

```bash
oc delete deployment maas-api -n redhat-ods-applications
# The operator will automatically recreate it with the correct labels
```

**2. Dashboard pods Pending (9 containers in RHOAI 3.4+):**
The dashboard pod grew from 5 containers (3.3.x) to 9 containers (3.4.x), requiring
~3.4 CPU and 7.5Gi memory. If dashboard pods are Pending after upgrade:

```bash
# Option A: Scale to 1 replica (immediate fix)
oc scale deployment rhods-dashboard -n redhat-ods-applications --replicas=1

# Option B: Use infra nodes (if available — avoids adding more compute)
oc patch deployment rhods-dashboard -n redhat-ods-applications --type=json -p='[
  {"op": "add", "path": "/spec/template/spec/tolerations/-", "value": {
    "key": "node-role.kubernetes.io/infra",
    "operator": "Exists",
    "effect": "NoSchedule"
  }}
]'

# Option C: Scale general pool to m5.2xlarge (permanent fix)
rosa edit machinepool --cluster=<CLUSTER_NAME> --replicas=1 general
# If the instance type is too small, delete and recreate:
rosa delete machinepool --cluster=<CLUSTER_NAME> general --yes
rosa create machinepool --cluster=<CLUSTER_NAME> --name=general --instance-type=m5.2xlarge --replicas=1 --yes
```

**3. Infra node toleration approach (resource-efficient):**
ROSA clusters have infra nodes with `node-role.kubernetes.io/infra:NoSchedule` taint.
Instead of adding more general-purpose nodes, you can tolerate infra nodes for
dashboard workloads:

```bash
# Check available infra nodes
oc get nodes -l node-role.kubernetes.io/infra --no-headers

# Add toleration to dashboard deployment
oc patch deployment rhods-dashboard -n redhat-ods-applications --type=json -p='[
  {"op": "add", "path": "/spec/template/spec/tolerations/-", "value": {
    "key": "node-role.kubernetes.io/infra",
    "operator": "Exists",
    "effect": "NoSchedule"
  }}
]'
```
