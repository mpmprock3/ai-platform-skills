---
name: maas-configure
description: >-
  Configure Models-as-a-Service on OpenShift AI to deploy open-source LLMs (Llama family,
  Mistral, Granite, custom models) with vLLM runtime, MaaS gateway governance, subscriptions,
  rate limiting, and browser-based chat UI. Use when the user asks to deploy a model, set up
  Model as a Service, MaaS, serve an LLM, or configure model inference on OpenShift AI.
---

# Models-as-a-Service Configuration

Deploy and govern LLM inference on OpenShift AI using the MaaS gateway with subscription-based access control.

## Prerequisites

Verify **every** prerequisite before starting. Run all checks — do NOT skip any:

```bash
# 1. DataScienceCluster must be Ready
oc get datasciencecluster default-dsc -o jsonpath='{.status.phase}'
# Must show "Ready"

# 2. Kuadrant/Connectivity Link must be running
oc get pods -n kuadrant-system
# Must show authorino and limitador pods Running

# 3. At least one GPU node required
oc get nodes -l nvidia.com/gpu.present=true
# Must show at least one node

# 4. LeaderWorkerSet CRD must exist
oc get crd leaderworkersets.leaderworkerset.x-k8s.io
# If "NotFound" — see fix below

# 5. MaaS gateway must already be deployed
oc get gateway maas-default-gateway -n openshift-ingress
# Must exist and show Programmed=True
```

If prerequisites 1-3 or 5 fail, run the `openshift-ai-install` skill first.

### Fix: LeaderWorkerSet CRD missing (prerequisite 4)

> **CRITICAL: The operator subscription alone is NOT enough.** You must also
> create a `LeaderWorkerSetOperator` instance. Without it, the workload CRD
> (`leaderworkersets.leaderworkerset.x-k8s.io`) will NOT be registered, and
> LLMInferenceService creation will fail silently or with reconcile errors.

```bash
# Check if the operator is subscribed
oc get csv -n openshift-leader-worker-set | grep leader
# If no CSV, install the operator first (see openshift-ai-install Phase 2.3)

# Check if the operator INSTANCE exists
oc get leaderworkersetoperators.operator.openshift.io -A
# If "No resources found", create the instance:
oc apply -f - <<'EOF'
apiVersion: operator.openshift.io/v1
kind: LeaderWorkerSetOperator
metadata:
  name: cluster
spec: {}
EOF

# Wait for the CRD to appear (~10 seconds)
until oc get crd leaderworkersets.leaderworkerset.x-k8s.io 2>/dev/null; do
  echo "Waiting for LeaderWorkerSet CRD..."
  sleep 5
done
echo "LeaderWorkerSet CRD is ready"
```

---

## Workflow

```
Task Progress:
- [ ] Step 1: Enable MaaS feature flags
- [ ] Step 2: Create model namespace
- [ ] Step 3: Verify MaaS gateway (should already exist from openshift-ai-install)
- [ ] Step 4: Check image pull access
- [ ] Step 5: Select and deploy model (LLMInferenceService)
- [ ] Step 6: Create MaaS subscription (access control, if CRDs exist)
- [ ] Step 7: Create external access (OpenShift Route)
- [ ] Step 8: Verify inference endpoint
- [ ] Step 9: Deploy browser chat UI (optional)
```

---

## Step 1: Enable MaaS feature flags

Patch the dashboard config to enable MaaS capabilities:

```bash
oc patch OdhDashboardConfig odh-dashboard-config \
  -n redhat-ods-applications \
  --type=merge \
  -p '{"spec":{"dashboardConfig":{
    "modelAsService": true,
    "maasAuthPolicies": true,
    "vLLMDeploymentOnMaaS": true
  }}}'
```

**Verify:**

```bash
oc get OdhDashboardConfig odh-dashboard-config -n redhat-ods-applications \
  -o jsonpath='{.spec.dashboardConfig.modelAsService}'
# Must show "true"
```

---

## Step 2: Create model namespace

**Prompt the user for the namespace name (default: `llm`).**

```bash
oc new-project <NAMESPACE>
# or
oc create namespace <NAMESPACE>
oc label namespace <NAMESPACE> opendatahub.io/dashboard=true
```

---

## Step 3: Verify MaaS gateway infrastructure

> **Note:** The MaaS gateway (GatewayClass + Gateway) should already be deployed
> during the `openshift-ai-install` skill (Phase 2.5). It must exist before the
> DataScienceCluster is created with `modelsAsService: Managed`.

Verify the gateway exists and is programmed:

```bash
oc get gateway maas-default-gateway -n openshift-ingress
oc get gatewayclass maas-gateway-class
```

If the gateway is missing, deploy it now. See [manifests/maas-gateway.yaml](manifests/maas-gateway.yaml) for full reference:

> **CRITICAL: GatewayClass controllerName must match your cluster's gateway controller.**
> - ROSA / OpenShift 4.19+: Use `openshift.io/gateway-controller/v1`
> - Upstream Istio: Use `istio.io/gateway-controller`
>
> To check which controller is active: `oc get gatewayclass -o custom-columns='NAME:.metadata.name,CONTROLLER:.spec.controllerName'`
> Use the same controllerName as the existing working GatewayClass (e.g., `data-science-gateway-class`).

```bash
oc apply -f - <<'EOF'
apiVersion: gateway.networking.k8s.io/v1
kind: GatewayClass
metadata:
  name: maas-gateway-class
spec:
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

**Create the TLS certificate for the gateway:**

> **CRITICAL: The gateway will NOT be programmed without this secret.**
> The listener references `maas-gateway-tls` — if the secret is missing,
> the gateway status will show `InvalidCertificateRef` and external access
> will fail with TLS handshake timeouts.

```bash
# Get the gateway's external hostname
GATEWAY_HOST=$(oc get gateway maas-default-gateway -n openshift-ingress \
  -o jsonpath='{.status.addresses[0].value}')

# Generate self-signed TLS cert (CN must be <=64 chars, use SAN for long hostnames)
openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
  -keyout /tmp/maas-gw.key \
  -out /tmp/maas-gw.crt \
  -subj "/CN=maas-gateway" \
  -addext "subjectAltName=DNS:${GATEWAY_HOST}"

oc create secret tls maas-gateway-tls \
  -n openshift-ingress \
  --cert=/tmp/maas-gw.crt \
  --key=/tmp/maas-gw.key

rm -f /tmp/maas-gw.key /tmp/maas-gw.crt
```

> **IMPORTANT: After creating the TLS secret, restart the gateway pod** so Envoy
> picks up the cert. Without this, the TLS handshake will hang on the external
> endpoint even though the cert exists:
> ```bash
> oc delete pod -n openshift-ingress -l gateway.networking.k8s.io/gateway-name=maas-default-gateway
> # Wait for the new pod to become Ready
> oc get pods -n openshift-ingress -l gateway.networking.k8s.io/gateway-name=maas-default-gateway -w
> ```

> **After deploying the gateway late:** If the DataScienceCluster was already
> created without the gateway, it will be stuck at `Not Ready`. After deploying
> the gateway, the DSC controller will automatically reconcile — no need to
> restart or recreate the DSC. Wait ~60 seconds for it to detect the gateway.

**Verify the gateway is Accepted and Programmed:**

```bash
oc get gateway maas-default-gateway -n openshift-ingress -o jsonpath='{.status.conditions}' | python3 -c "
import sys, json
for c in json.load(sys.stdin):
    print(f\"{c['type']}: {c['status']} - {c.get('message','')}\")
"
# Both Accepted and Programmed must show True
```

> **If gateway shows "Waiting for controller":** The GatewayClass controllerName
> is wrong. Delete and recreate the GatewayClass with the correct controllerName.
> Check: `oc get gatewayclass -o custom-columns='NAME:.metadata.name,CONTROLLER:.spec.controllerName'`

Deploy PostgreSQL for the MaaS API-key store:

```bash
oc apply -f - <<'EOF'
apiVersion: v1
kind: Namespace
metadata:
  name: maas-system
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: maas-postgres
  namespace: maas-system
spec:
  replicas: 1
  selector:
    matchLabels:
      app: maas-postgres
  template:
    metadata:
      labels:
        app: maas-postgres
    spec:
      containers:
      - name: postgres
        image: registry.redhat.io/rhel9/postgresql-16:latest
        ports:
        - containerPort: 5432
        env:
        - name: POSTGRESQL_USER
          value: maas
        - name: POSTGRESQL_PASSWORD
          valueFrom:
            secretKeyRef:
              name: maas-db-credentials
              key: password
        - name: POSTGRESQL_DATABASE
          value: maas
        volumeMounts:
        - name: data
          mountPath: /var/lib/pgsql/data
      volumes:
      - name: data
        emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: maas-postgres
  namespace: maas-system
spec:
  selector:
    app: maas-postgres
  ports:
  - port: 5432
    targetPort: 5432
EOF
```

Create the database credentials secret:

```bash
oc create secret generic maas-db-credentials \
  -n maas-system \
  --from-literal=password=$(openssl rand -base64 16)

oc create secret generic maas-db-config \
  -n redhat-ods-applications \
  --from-literal=DB_CONNECTION_URL="postgresql://maas:$(oc get secret maas-db-credentials -n maas-system -o jsonpath='{.data.password}' | base64 -d)@maas-postgres.maas-system.svc:5432/maas"
```

---

## Step 4: Check image pull access

**Check if the cluster already has registry.redhat.io access (ROSA clusters typically do):**

```bash
oc get secret pull-secret -n openshift-config -o jsonpath='{.data.\.dockerconfigjson}' | base64 -d | python3 -c "import sys,json; print('registry.redhat.io' in json.load(sys.stdin).get('auths',{}))"
```

- If `True`: **Skip this step entirely.** ROSA clusters come pre-configured with Red Hat
  registry access via the global pull secret. No separate `oci-registry` secret is needed.
  **Do NOT prompt the user for credentials.**

  > **WARNING: Having the global pull secret does NOT guarantee access to all images.**
  > The `rhelai1/modelcar-*` OCI images may require RHEL AI entitlements beyond what
  > the standard ROSA pull secret provides. If image pulls fail with "unauthorized"
  > in Step 5, use the `hf://` URI fallback instead (see Step 5.4).

- If `False`: Create a namespace-scoped pull secret:

```bash
oc create secret docker-registry oci-registry \
  -n <NAMESPACE> \
  --docker-server=registry.redhat.io \
  --docker-username=<RH_USERNAME> \
  --docker-password=<RH_PASSWORD>
```

Only in this case, prompt the user for Red Hat registry credentials (from https://access.redhat.com/terms-based-registry/).

---

## Step 5: Select and deploy model (LLMInferenceService)

### 5.1: Ask the user which model to deploy

**Prompt the user:** "Which model would you like to deploy?" Present these options:

#### Option A: Pre-built Red Hat Model Catalog

These are OCI modelcar images from Red Hat's registry with pre-validated configurations:

> **CRITICAL — GPU VRAM sizing:**
> - T4 GPU (g4dn.xlarge) has only **14.56 GiB** available VRAM
> - 8B parameter models in fp16 need ~16 GB VRAM — they **DO NOT FIT on T4**
> - Only 2B parameter models fit on T4. For 7-8B models, you need A10G (24 GB) or larger
> - This is a hard physical limit. Reducing `--max-model-len` or `--enforce-eager`
>   does NOT help — those reduce KV cache memory, not model weight memory.
>   If the weights themselves exceed VRAM, the model WILL crash with "CUDA out of memory"

| Model | Parameters | Min GPU VRAM | Fits on T4? | Recommended GPU |
|-------|-----------|-------------|-------------|-----------------|
| Granite 3.1 2B Instruct | 2B | ~4 GB | YES | T4 (g4dn.xlarge) |
| Llama 3.1 8B Instruct | 8B | ~16 GB | **NO** | A10G (g5.xlarge, 24GB) |
| Granite 3.1 8B Instruct | 8B | ~16 GB | **NO** | A10G (g5.xlarge, 24GB) |
| Mistral 7B Instruct v0.3 | 7B | ~14 GB | **NO** (marginal) | A10G (g5.xlarge, 24GB) |
| Llama 3.1 70B Instruct | 70B | ~140 GB | **NO** | 4x A10G (g5.12xlarge) |

**Before presenting models to the user, check GPU type on the cluster:**

```bash
# Check GPU type
oc get nodes -l nvidia.com/gpu.present=true -o jsonpath='{range .items[*]}{.metadata.labels.nvidia\.com/gpu\.product}{"\n"}{end}'
```

- If GPU is `Tesla-T4`: **Only offer 2B models.** Do NOT offer 8B/7B models.
- If GPU is `NVIDIA-A10G`: All single-GPU models (2B, 7B, 8B) work.
- If no GPU label: check `nvidia.com/gpu.memory` or node instance type.

#### Option B: Custom / HuggingFace Model

If the user wants a model NOT in the catalog, collect these parameters:

| Parameter | Description | Example |
|-----------|-------------|---------|
| Model name | Identifier for the deployment | `my-custom-model` |
| HuggingFace model ID | The model identifier from HF | `mistralai/Mistral-7B-Instruct-v0.3` |
| Model URI | OCI or HuggingFace URI | `oci://quay.io/myorg/my-model:latest` or `hf://<model-id>` |
| GPU count | Number of GPUs per replica | 1, 2, 4, 8 |
| Quantization | Optional: GPTQ, AWQ, FP8 | `awq` (reduces VRAM requirement) |

> **For HuggingFace models:** If the model is gated (e.g., Llama), the user needs
> a HuggingFace token. Create a secret:
> ```bash
> oc create secret generic hf-token -n <NAMESPACE> --from-literal=token=<HF_TOKEN>
> ```

### 5.2: Validate GPU/memory compatibility

> **CRITICAL: Memory sizing for g4dn.xlarge (T4) nodes:**
> - Node allocatable memory: ~14.6 Gi
> - System pods consume: ~3-4 Gi
> - **Available for model pod: ~10-11 Gi**
> - Model weights load into GPU VRAM, not system RAM
> - vLLM runtime needs ~2-4 Gi system RAM for process overhead
>
> **Do NOT set memory requests above 8Gi for g4dn.xlarge nodes.** The model
> weights are stored in GPU VRAM (16GB on T4). System RAM is only for the
> vLLM runtime process. Setting memory request to 16Gi or 20Gi will cause
> scheduling failures ("Insufficient memory") even though the model fits in VRAM.

| GPU Type | Node Allocatable RAM | Available After System Pods | Safe Memory Request | Safe Memory Limit |
|----------|---------------------|----------------------------|--------------------|--------------------|
| T4 (g4dn.xlarge) | ~14.6 Gi | ~10-11 Gi | 4-8 Gi | 6-10 Gi |
| T4 (g4dn.2xlarge) | ~30 Gi | ~26-27 Gi | 16 Gi | 20 Gi |
| A10G (g5.xlarge) | ~14.6 Gi | ~10-11 Gi | 8 Gi | 10 Gi |
| A10G (g5.2xlarge) | ~30 Gi | ~26-27 Gi | 16 Gi | 20 Gi |
| A10G (g5.12xlarge) | ~186 Gi | ~180 Gi | 100 Gi | 140 Gi |

### 5.3: Detect the correct vLLM runtime image

> **CRITICAL: Do NOT use `vllm/vllm-openai:latest` — it will crash.**
> The upstream vLLM image is built with the latest CUDA, which may not match
> the NVIDIA GPU Operator's driver version. RHOAI ships its own certified vLLM
> image that is guaranteed compatible.

**Auto-detect the correct vLLM image from the cluster:**

```bash
VLLM_IMAGE=$(oc get configmap kserve-parameters -n redhat-ods-applications \
  -o jsonpath='{.data.kserve-llm-d-nvidia-cuda}' 2>/dev/null)
if [ -z "$VLLM_IMAGE" ]; then
  VLLM_IMAGE=$(oc get configmap kserve-parameters -n redhat-ods-applications \
    -o jsonpath='{.data.kserve-llm-d}' 2>/dev/null)
fi
echo "vLLM image: $VLLM_IMAGE"
```

If no configmap is found (rare), use the Red Hat certified image:
`registry.redhat.io/rhaii/vllm-cuda-rhel9:latest`

**Never use `vllm/vllm-openai:latest`** — it requires CUDA versions that may not
match the GPU Operator's driver. The Red Hat image is tested against the specific
GPU Operator version shipped with RHOAI.

### 5.4: Deploy the LLMInferenceService

> **CRITICAL — Model URI selection (OCI vs HuggingFace):**
>
> **Try OCI first.** If the OCI image pull fails with "unauthorized" (even though
> the global pull secret has `registry.redhat.io`), the `rhelai1/modelcar-*` images
> require RHEL AI entitlements that this cluster's subscription does not include.
>
> **Fallback to HuggingFace download:** Set `uri: hf://<HUGGINGFACE_MODEL_ID>`.
> - Non-gated models (Granite, Mistral): No token needed, just works
> - Gated models (Llama): Needs `hf-token` secret + license acceptance on huggingface.co
> - HF download is faster for first deploy (downloads only weights, not full OCI image)
> - The `spec.model.uri` field is REQUIRED — you cannot omit it
>
> **How to detect OCI pull failure:** After applying the LLMInferenceService,
> watch pods. If the init container shows `Init:ImagePullBackOff` or
> `Init:ErrImagePull`, check events:
> ```bash
> oc get events -n <NAMESPACE> --sort-by='.lastTimestamp' | grep -i "unauthorized\|pull"
> ```
> If you see "unauthorized", delete the LLMInferenceService and recreate with `hf://` URI.

**Model-specific deployment configs (copy-paste ready):**

**Granite 3.1 2B on T4 (recommended starting point):**

```bash
oc apply -f - <<'EOF'
apiVersion: serving.kserve.io/v1alpha1
kind: LLMInferenceService
metadata:
  name: granite-3-1-2b
  namespace: <NAMESPACE>
  annotations:
    alpha.maas.opendatahub.io/tiers: '[]'
spec:
  model:
    uri: hf://ibm-granite/granite-3.1-2b-instruct
    name: ibm-granite/granite-3.1-2b-instruct
  replicas: 1
  router:
    route: {}
    gateway:
      refs:
        - name: maas-default-gateway
          namespace: openshift-ingress
  template:
    containers:
      - name: main
        image: "<VLLM_IMAGE>"
        args:
          - "--max-model-len=4096"
          - "--enforce-eager"
          - "--dtype=half"
        resources:
          limits:
            nvidia.com/gpu: "1"
            memory: 6Gi
          requests:
            nvidia.com/gpu: "1"
            memory: 4Gi
EOF
```

**Llama 3.1 8B on A10G (requires A10G GPU + HF token for gated model):**

```bash
# Create HF token secret first (Llama is gated)
oc create secret generic hf-token -n <NAMESPACE> --from-literal=token=<HF_TOKEN>

oc apply -f - <<'EOF'
apiVersion: serving.kserve.io/v1alpha1
kind: LLMInferenceService
metadata:
  name: llama-3-1-8b
  namespace: <NAMESPACE>
  annotations:
    alpha.maas.opendatahub.io/tiers: '[]'
spec:
  model:
    uri: hf://meta-llama/Llama-3.1-8B-Instruct
    name: meta-llama/Llama-3.1-8B-Instruct
  replicas: 1
  router:
    route: {}
    gateway:
      refs:
        - name: maas-default-gateway
          namespace: openshift-ingress
  template:
    containers:
      - name: main
        image: "<VLLM_IMAGE>"
        args:
          - "--max-model-len=4096"
          - "--dtype=half"
        env:
          - name: HUGGING_FACE_HUB_TOKEN
            valueFrom:
              secretKeyRef:
                name: hf-token
                key: token
        resources:
          limits:
            nvidia.com/gpu: "1"
            memory: 10Gi
          requests:
            nvidia.com/gpu: "1"
            memory: 8Gi
EOF
```

**Generic template (for any model):**

```bash
oc apply -f - <<'EOF'
apiVersion: serving.kserve.io/v1alpha1
kind: LLMInferenceService
metadata:
  name: <MODEL_NAME>
  namespace: <NAMESPACE>
  annotations:
    alpha.maas.opendatahub.io/tiers: '[]'
spec:
  model:
    uri: <MODEL_URI>           # oci://registry.redhat.io/... OR hf://<model-id>
    name: <HUGGINGFACE_MODEL_ID>
  replicas: <REPLICAS>
  router:
    route: {}
    gateway:
      refs:
        - name: maas-default-gateway
          namespace: openshift-ingress
  template:
    containers:
      - name: main
        image: "<VLLM_IMAGE>"  # From Step 5.3 auto-detection
        args:                   # ALWAYS include these for T4 GPUs
          - "--max-model-len=4096"
          - "--enforce-eager"
          - "--dtype=half"
        resources:
          limits:
            nvidia.com/gpu: "<GPU_COUNT>"
            memory: <MEMORY_LIMIT>
          requests:
            nvidia.com/gpu: "<GPU_COUNT>"
            memory: <MEMORY_REQUEST>
EOF
```

> **vLLM args — ALWAYS include `--max-model-len=4096` and `--enforce-eager` for T4 GPUs.**
> The defaults (`--max-model-len=131072`, CUDA graphs enabled) will exhaust GPU VRAM
> even on models that technically fit. These args are safe to include on A10G too.

> **vLLM common arguments reference:**
>
> | Argument | Description | Example |
> |----------|-------------|---------|
> | `--max-model-len` | Max sequence length (reduces VRAM) | `4096`, `8192` |
> | `--quantization` | Quantization method | `awq`, `gptq`, `fp8` |
> | `--dtype` | Data type | `half` (fp16), `bfloat16`, `auto` |
> | `--gpu-memory-utilization` | GPU VRAM usage fraction | `0.9` (90%) |
> | `--tensor-parallel-size` | Split model across GPUs | `2`, `4`, `8` |
> | `--max-num-seqs` | Max concurrent sequences | `64`, `128` |
> | `--enforce-eager` | Disable CUDA graphs (saves VRAM) | (no value) |

> **Note on imagePullSecrets:** If the global pull secret already includes
> `registry.redhat.io` (Step 4 returned `True`), do NOT add `imagePullSecrets`
> to the container spec — the global secret handles it automatically.
> Only add `imagePullSecrets: [{name: oci-registry}]` if you created a
> namespace-scoped secret in Step 4.

**Wait for the model to be ready:**

```bash
# Poll until Ready (do NOT use -w flag — it hangs indefinitely if there's an error)
for i in $(seq 1 60); do
  READY=$(oc get llminferenceservice <MODEL_NAME> -n <NAMESPACE> \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)
  REASON=$(oc get llminferenceservice <MODEL_NAME> -n <NAMESPACE> \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].reason}' 2>/dev/null)
  echo "Check $i: Ready=$READY Reason=$REASON"
  if [ "$READY" = "True" ]; then
    echo "Model is READY!"
    break
  fi
  # Check for obvious pod errors early
  POD=$(oc get pods -n <NAMESPACE> -l app=<MODEL_NAME> -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
  if [ -n "$POD" ]; then
    POD_STATUS=$(oc get pod $POD -n <NAMESPACE> -o jsonpath='{.status.phase}' 2>/dev/null)
    if [[ "$POD_STATUS" == "Failed" ]] || oc get pod $POD -n <NAMESPACE> -o jsonpath='{.status.containerStatuses[*].state.waiting.reason}' 2>/dev/null | grep -q "CrashLoopBackOff"; then
      echo "ERROR: Pod is failing. Check logs:"
      echo "  oc logs $POD -n <NAMESPACE> -c main --previous"
      break
    fi
  fi
  sleep 15
done
```

> **If the pod is stuck in CrashLoopBackOff:**
> ```bash
> oc logs <POD> -n <NAMESPACE> -c main --previous 2>&1 | grep -iE "error|cuda|oom|memory"
> ```
> - "CUDA out of memory" → model weights too large for GPU. See GPU VRAM table above
> - "NVIDIA driver too old" → wrong vLLM image. Re-run Step 5.3 auto-detection
> - "unauthorized" on image pull → use `hf://` URI fallback (see Step 5.4 note)

> **Model pull times (approximate, first pull on node):**
>
> | Source | Model Size | Typical Time |
> |--------|-----------|-------------|
> | OCI modelcar (2B) | ~4 GB | 3-5 minutes |
> | OCI modelcar (8B) | ~16 GB | 10-15 minutes |
> | OCI modelcar (70B) | ~140 GB | 30-60 minutes |
> | HuggingFace download (2B) | ~5 GB | 2-4 minutes |
> | HuggingFace download (8B) | ~16 GB | 5-10 minutes |

---

## Step 6: Create MaaS subscription (access control)

> **CRD Availability:** Check if subscription CRDs exist:
> ```bash
> oc get crd | grep -E "maasmodelref|maassubscription"
> ```
> If these CRDs don't exist, skip this step. The model is still accessible via
> direct routing — subscriptions add rate-limiting and access governance on top.

> **CRITICAL CRD naming — the API names are NOT obvious:**
> - Kind: `MaaSModelRef` (NOT `ModelRef`)
> - Kind: `MaaSSubscription` (NOT `Subscription`)
> - `MaaSModelRef` uses `spec.modelRef` (NOT `spec.inferenceServiceRef`)
> - `MaaSSubscription` uses `spec.modelRefs` (PLURAL, array) with `tokenRateLimits` (NOT `rateLimits`)
> - `MaaSSubscription` requires `spec.owner` (NOT `spec.users`)
>
> **If you get validation errors, always check the actual schema first:**
> ```bash
> oc explain maasmodelref.spec --recursive
> oc explain maassubscription.spec --recursive
> ```

Create a subscription to grant access with rate limits:

```bash
oc apply -f - <<'EOF'
apiVersion: maas.opendatahub.io/v1alpha1
kind: MaaSModelRef
metadata:
  name: <MODEL_NAME>-ref
  namespace: <NAMESPACE>
spec:
  modelRef:
    kind: LLMInferenceService
    name: <MODEL_NAME>
---
apiVersion: maas.opendatahub.io/v1alpha1
kind: MaaSSubscription
metadata:
  name: <MODEL_NAME>-default-subscription
  namespace: <NAMESPACE>
spec:
  modelRefs:
    - name: <MODEL_NAME>-ref
      namespace: <NAMESPACE>
      tokenRateLimits:
        - limit: 100000
          window: 1m
  owner:
    groups:
      - name: system:authenticated
EOF
```

**Verify subscription:**

```bash
oc get maassubscription -n <NAMESPACE>
oc get maasmodelref -n <NAMESPACE>
```

---

## Step 7: Create external access (OpenShift Route)

> **IMPORTANT: The MaaS gateway's external ELB endpoint often has TLS passthrough
> issues** — the Classic ELB does TCP passthrough to the Envoy gateway pod, and TLS
> handshakes may hang from outside the cluster even when internal routing works fine.
>
> **Use an OpenShift Route instead.** This is more reliable because:
> - Edge TLS termination uses the cluster's trusted wildcard certificate
> - No self-signed cert warnings in browsers
> - Works immediately, no ELB/security group debugging needed

```bash
# Get the cluster ingress domain
INGRESS_DOMAIN=$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}')

# Create a passthrough route (backend uses HTTPS with Kserve self-signed cert)
oc create route passthrough <MODEL_NAME> \
  --service=<MODEL_NAME>-kserve-workload-svc \
  --port=8000 \
  -n <NAMESPACE> \
  --hostname=<MODEL_NAME>.${INGRESS_DOMAIN}
```

**Verify the route works:**

```bash
ROUTE_URL="https://<MODEL_NAME>.${INGRESS_DOMAIN}"
curl -sk "${ROUTE_URL}/v1/models" | python3 -m json.tool
```

> **The model is also accessible internally** from within the cluster at:
> ```
> https://<MODEL_NAME>-kserve-workload-svc.<NAMESPACE>.svc.cluster.local:8000
> ```
> Use this URL for in-cluster applications (no TLS issues, no external network hop).

> **For local testing via port-forward:**
> ```bash
> oc port-forward svc/<MODEL_NAME>-kserve-workload-svc -n <NAMESPACE> 8888:8000
> curl -sk https://localhost:8888/v1/models
> ```

---

## Step 8: Verify inference endpoint

Test with a chat completion request:

```bash
ROUTE_URL="https://<MODEL_NAME>.$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}')"

curl -sk "${ROUTE_URL}/v1/chat/completions" \
  -H "Content-Type: application/json" \
  -d '{
    "model": "<HUGGINGFACE_MODEL_ID>",
    "messages": [{"role": "user", "content": "Hello, what is OpenShift?"}],
    "max_tokens": 100
  }' | python3 -m json.tool
```

A successful response contains `choices[0].message.content` with the model's reply.

**List available models on the endpoint:**

```bash
curl -sk "${ROUTE_URL}/v1/models" | python3 -m json.tool
```

---

## Step 9: Deploy browser chat UI (optional)

Deploy a web-based chat interface accessible via an OpenShift Route. This deploys
an nginx pod that serves the chat HTML and reverse-proxies `/v1/*` requests to the
vLLM backend — avoiding CORS and self-signed cert issues in the browser.

```bash
INGRESS_DOMAIN=$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}')
MODEL_SVC="<MODEL_NAME>-kserve-workload-svc"

oc apply -n <NAMESPACE> -f - <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata:
  name: chat-ui
data:
  default.conf: |
    server {
        listen 8080;
        location / {
            root /usr/share/nginx/html;
            index index.html;
        }
        location /v1/ {
            proxy_pass https://MODEL_SVC_PLACEHOLDER.NAMESPACE_PLACEHOLDER.svc.cluster.local:8000/v1/;
            proxy_ssl_verify off;
            proxy_set_header Host $host;
            proxy_set_header Content-Type $content_type;
            proxy_read_timeout 120s;
        }
    }
  index.html: |
    <!DOCTYPE html>
    <html lang="en">
    <head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>MaaS Chat</title>
    <style>
      *, *::before, *::after { box-sizing: border-box; margin: 0; padding: 0; }
      body { font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', sans-serif; background: #1a1a2e; color: #e0e0e0; height: 100vh; display: flex; flex-direction: column; }
      header { padding: 14px 20px; background: #16213e; border-bottom: 1px solid #2a2a4a; display: flex; align-items: center; gap: 12px; }
      header h1 { font-size: 16px; font-weight: 600; color: #a0c4ff; }
      header span { font-size: 12px; color: #888; }
      #chat { flex: 1; overflow-y: auto; padding: 20px; display: flex; flex-direction: column; gap: 16px; }
      .msg { max-width: 75%; padding: 10px 14px; border-radius: 12px; line-height: 1.5; font-size: 14px; white-space: pre-wrap; word-break: break-word; }
      .msg.user { align-self: flex-end; background: #1e3a5f; border-bottom-right-radius: 4px; }
      .msg.assistant { align-self: flex-start; background: #2a2a4a; border-bottom-left-radius: 4px; }
      .msg.error { align-self: center; background: #5f1e1e; color: #ffaaaa; font-size: 13px; max-width: 90%; }
      .typing { align-self: flex-start; color: #888; font-size: 13px; padding: 8px 14px; }
      .typing::after { content: '...'; animation: dots 1.2s steps(4, end) infinite; }
      @keyframes dots { 0%,20% { content: ''; } 40% { content: '.'; } 60% { content: '..'; } 80%,100% { content: '...'; } }
      footer { padding: 12px 20px; background: #16213e; border-top: 1px solid #2a2a4a; }
      .input-row { display: flex; gap: 8px; }
      #prompt { flex: 1; padding: 10px 14px; border-radius: 10px; border: 1px solid #2a2a4a; background: #0f1a2e; color: #e0e0e0; font-size: 14px; font-family: inherit; resize: none; min-height: 44px; max-height: 120px; }
      #prompt:focus { outline: none; border-color: #a0c4ff; }
      button { padding: 10px 20px; border-radius: 10px; border: none; background: #1e3a5f; color: #a0c4ff; font-size: 14px; font-weight: 600; cursor: pointer; }
      button:hover { background: #264d73; }
      button:disabled { opacity: 0.4; cursor: not-allowed; }
    </style>
    </head>
    <body>
    <header><h1>MaaS Chat</h1><span>MODEL_ID_PLACEHOLDER</span></header>
    <div id="chat"></div>
    <footer>
      <div class="input-row">
        <textarea id="prompt" rows="1" placeholder="Type a message..." autofocus></textarea>
        <button id="send" onclick="send()">Send</button>
      </div>
    </footer>
    <script>
    const chat = document.getElementById('chat');
    const prompt = document.getElementById('prompt');
    const sendBtn = document.getElementById('send');
    const messages = [];
    const MODEL = 'MODEL_ID_PLACEHOLDER';
    prompt.addEventListener('input', () => { prompt.style.height = 'auto'; prompt.style.height = Math.min(prompt.scrollHeight, 120) + 'px'; });
    prompt.addEventListener('keydown', (e) => { if (e.key === 'Enter' && !e.shiftKey) { e.preventDefault(); send(); } });
    function addMsg(role, content) {
      const div = document.createElement('div');
      div.className = 'msg ' + role;
      div.textContent = content;
      chat.appendChild(div);
      chat.scrollTop = chat.scrollHeight;
    }
    async function send() {
      const text = prompt.value.trim();
      if (!text) return;
      prompt.value = '';
      prompt.style.height = 'auto';
      sendBtn.disabled = true;
      addMsg('user', text);
      messages.push({ role: 'user', content: text });
      const typing = document.createElement('div');
      typing.className = 'typing';
      typing.textContent = 'Thinking';
      chat.appendChild(typing);
      chat.scrollTop = chat.scrollHeight;
      try {
        const res = await fetch('/v1/chat/completions', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ model: MODEL, messages: messages.slice(-20), max_tokens: 1024 })
        });
        if (!res.ok) throw new Error('HTTP ' + res.status + ': ' + await res.text());
        const data = await res.json();
        const reply = data.choices[0].message.content;
        messages.push({ role: 'assistant', content: reply });
        typing.remove();
        addMsg('assistant', reply);
      } catch (e) { typing.remove(); addMsg('error', 'Error: ' + e.message); }
      finally { sendBtn.disabled = false; prompt.focus(); }
    }
    </script>
    </body>
    </html>
YAML
```

> **IMPORTANT: Replace the placeholders in the ConfigMap before applying.**
> The ConfigMap contains three placeholders that MUST be replaced:
> - `MODEL_SVC_PLACEHOLDER` → the actual model service name (e.g., `granite-3-1-2b-kserve-workload-svc`)
> - `NAMESPACE_PLACEHOLDER` → the namespace (e.g., `llm`)
> - `MODEL_ID_PLACEHOLDER` → the HuggingFace model ID (e.g., `ibm-granite/granite-3.1-2b-instruct`)
>
> Replace them with sed before applying, or replace inline.

Deploy the nginx pod and route:

```bash
oc apply -n <NAMESPACE> -f - <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: chat-ui
spec:
  replicas: 1
  selector:
    matchLabels:
      app: chat-ui
  template:
    metadata:
      labels:
        app: chat-ui
    spec:
      containers:
      - name: nginx
        image: docker.io/nginxinc/nginx-unprivileged:stable-alpine
        ports:
        - containerPort: 8080
        volumeMounts:
        - name: html
          mountPath: /usr/share/nginx/html/index.html
          subPath: index.html
        - name: conf
          mountPath: /etc/nginx/conf.d/default.conf
          subPath: default.conf
      volumes:
      - name: html
        configMap:
          name: chat-ui
          items:
          - key: index.html
            path: index.html
      - name: conf
        configMap:
          name: chat-ui
          items:
          - key: default.conf
            path: default.conf
---
apiVersion: v1
kind: Service
metadata:
  name: chat-ui
spec:
  selector:
    app: chat-ui
  ports:
  - port: 8080
    targetPort: 8080
YAML

# Create edge route (OpenShift handles TLS with trusted wildcard cert)
oc create route edge chat-ui \
  --service=chat-ui \
  --port=8080 \
  -n <NAMESPACE> \
  --hostname=chat.${INGRESS_DOMAIN}
```

> **CRITICAL: Use `docker.io/nginxinc/nginx-unprivileged:stable-alpine` for the
> nginx image.** Do NOT use `registry.access.redhat.com/ubi9/nginx-124:latest` —
> that is an S2I builder image that prints usage instructions and exits immediately.

**Verify the chat UI is accessible:**

```bash
echo "Chat UI: https://chat.${INGRESS_DOMAIN}"
curl -sk "https://chat.${INGRESS_DOMAIN}/" | head -3
# Should show <!DOCTYPE html>
```

---

## Deploy Multiple Models

To serve multiple models simultaneously, repeat Steps 5-8 for each model in the
same or different namespaces. Each LLMInferenceService gets its own endpoint URL.

Each model needs its own GPU. With 2 GPU nodes (2 GPUs total), you can run at
most 2 single-GPU models concurrently. Plan GPU capacity accordingly.

---

## Troubleshooting

| Issue | Resolution |
|-------|-----------|
| LLMInferenceService stuck at `GatewaysNotReady` | The GatewayClass controllerName is wrong. On ROSA/OpenShift 4.19+, use `openshift.io/gateway-controller/v1` (NOT `istio.io/gateway-controller`). Check: `oc get gatewayclass -o custom-columns='NAME:.metadata.name,CONTROLLER:.spec.controllerName'`. Delete and recreate with correct controller |
| Pod Pending: "Insufficient memory" | Memory request exceeds node allocatable. On g4dn.xlarge (~14.6Gi allocatable, ~3-4Gi used by system pods), set memory request to 8Gi max. Model weights load into GPU VRAM, not system RAM |
| Pod Pending: "Insufficient nvidia.com/gpu" | All GPUs allocated. Check: `oc get nodes -l nvidia.com/gpu.present=true -o custom-columns='NAME:.metadata.name,GPU:.status.allocatable.nvidia\.com/gpu'`. Scale GPU machine pool or remove unused model deployments |
| ReconcileMultiNodeWorkloadError (LeaderWorkerSet) | Install the LeaderWorkerSet operator in its own namespace (see openshift-ai-install Phase 2.3). The LLMInferenceService requires the LeaderWorkerSet CRD even for single-replica deployments |
| LeaderWorkerSet CRD missing but operator installed | The operator subscription alone is NOT enough. You must also create a `LeaderWorkerSetOperator` instance: `oc apply -f - <<< '{"apiVersion":"operator.openshift.io/v1","kind":"LeaderWorkerSetOperator","metadata":{"name":"cluster"},"spec":{}}'`. Wait ~10s for the `leaderworkersets.leaderworkerset.x-k8s.io` CRD to appear |
| Init container stuck at `Init:ImagePullBackOff` | Check events: `oc get events -n <ns> --sort-by='.lastTimestamp' \| grep pull`. If "unauthorized" → the OCI modelcar image needs RHEL AI entitlements. **Fix:** Delete the LLMInferenceService, recreate with `uri: hf://<model-id>` instead of `oci://` URI |
| OCI modelcar image pull unauthorized despite global pull secret | The `rhelai1/modelcar-*` images may require RHEL AI entitlements beyond the standard ROSA pull secret. **Fallback:** Use `hf://` URI to download from HuggingFace instead (e.g., `uri: hf://ibm-granite/granite-3.1-2b-instruct`). Non-gated models (Granite, Mistral) don't need a HF token |
| Init container pulling for a long time | Normal — OCI model images are large (16GB+ for 8B models). Check progress: `oc describe pod <pod-name> -n <namespace>`. First pull takes 10-15 min for 8B models. HF downloads are typically faster |
| Gateway shows "Waiting for controller" | GatewayClass controllerName doesn't match any active controller. Delete and recreate GatewayClass. Check existing working classes: `oc get gatewayclass` |
| Gateway TLS handshake hangs from outside cluster | The `maas-gateway-tls` secret is missing or the gateway pod started before the cert was created. Fix: create the TLS secret (see Step 3), then restart the gateway pod: `oc delete pod -n openshift-ingress -l gateway.networking.k8s.io/gateway-name=maas-default-gateway`. **Recommended alternative:** Use an OpenShift Route instead (Step 7) — more reliable for external access |
| Gateway `InvalidCertificateRef` in listener status | The TLS secret referenced by the gateway listener does not exist. Create it: see Step 3 TLS certificate section |
| MaaSModelRef/MaaSSubscription CRD not found | These CRDs are not available in all RHOAI versions. Check `oc get crd \| grep maas`. If absent, the model is still usable via direct InferenceService routing |
| MaaSSubscription validation errors | The CRD field names are NOT intuitive. Kind is `MaaSSubscription` (not `Subscription`). Uses `spec.modelRefs` (plural array, not `modelRef`), `spec.owner` (not `spec.users`), `tokenRateLimits` (not `rateLimits`). Always check schema: `oc explain maassubscription.spec --recursive` |
| Rate limit not enforced | Verify Kuadrant Limitador is running in kuadrant-system |
| 401 on inference call | Create/verify subscription; obtain API key from MaaS dashboard |
| DataScienceCluster stuck Not Ready (gateway not found) | The MaaS gateway must be deployed BEFORE the DSC with modelsAsService: Managed. Deploy the gateway, then wait ~60s for DSC to reconcile |
| Model OOM on GPU / vLLM "CUDA out of memory" | **First check if model weights exceed GPU VRAM.** 8B params in fp16 = ~16GB > T4's 14.56 GiB — model simply CANNOT fit. Only 2B models work on T4. Reducing `--max-model-len` and `--enforce-eager` does NOT help if the weights themselves exceed VRAM. For 7-8B models, you need A10G (24GB) or use a pre-quantized model |
| HuggingFace gated model 403 error | Create hf-token secret with valid HuggingFace token and accept model license on huggingface.co |
| vLLM crash: "NVIDIA driver too old" | **Do NOT use `vllm/vllm-openai:latest`.** Use the Red Hat certified image from `oc get configmap kserve-parameters -n redhat-ods-applications -o jsonpath='{.data.kserve-llm-d-nvidia-cuda}'`. The upstream image requires newer CUDA than the GPU Operator provides |
| GPU Operator v24.9 with RHOAI 3.4+ | GPU Operator v24.9 ships CUDA 12.4, but RHOAI 3.4+ vLLM requires CUDA 12.6+. Upgrade GPU Operator: `oc patch subscription gpu-operator-certified -n nvidia-gpu-operator --type=merge -p '{"spec":{"channel":"v26.3"}}'`. Then delete/recreate ClusterPolicy to force driver update |
| ClusterPolicy stuck notReady after GPU Operator upgrade | The upgrade controller may panic. Fix: delete and recreate the ClusterPolicy: `oc delete clusterpolicy gpu-cluster-policy && oc apply -f <clusterpolicy.yaml>`. Driver pods will be redeployed with the new operator |
| Chat UI nginx pod exits immediately | You used the wrong nginx image. `registry.access.redhat.com/ubi9/nginx-124:latest` is an S2I builder image — it prints usage and exits. **Use `docker.io/nginxinc/nginx-unprivileged:stable-alpine` instead** |

---

## Additional Models Reference

| Model | Parameters | Fits on T4? | Min GPU | Memory Request | Memory Limit | HF URI | OCI URI |
|-------|-----------|-------------|---------|---------------|-------------|--------|---------|
| Granite 3.1 2B Instruct | 2B | YES | 1x T4 | 4Gi | 6Gi | `hf://ibm-granite/granite-3.1-2b-instruct` | `oci://registry.redhat.io/rhelai1/modelcar-granite-3-1-2b-instruct:1.5` |
| Llama 3.1 8B Instruct | 8B | **NO** | 1x A10G (24GB) | 8Gi | 10Gi | `hf://meta-llama/Llama-3.1-8B-Instruct` (gated, needs HF token) | `oci://registry.redhat.io/rhelai1/modelcar-llama-3-1-8b-instruct:1.5` |
| Granite 3.1 8B Instruct | 8B | **NO** | 1x A10G (24GB) | 8Gi | 10Gi | `hf://ibm-granite/granite-3.1-8b-instruct` | `oci://registry.redhat.io/rhelai1/modelcar-granite-3-1-8b-instruct:1.5` |
| Mistral 7B Instruct v0.3 | 7B | **NO** | 1x A10G (24GB) | 8Gi | 10Gi | `hf://mistralai/Mistral-7B-Instruct-v0.3` | `oci://registry.redhat.io/rhelai1/modelcar-mistral-7b-instruct-v03:1.5` |
| Llama 3.1 70B Instruct | 70B | **NO** | 4x A10G (96GB) | 100Gi | 140Gi | `hf://meta-llama/Llama-3.1-70B-Instruct` (gated) | `oci://registry.redhat.io/rhelai1/modelcar-llama-3-1-70b-instruct:1.5` |
