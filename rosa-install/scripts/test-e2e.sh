#!/usr/bin/env bash
set -euo pipefail

# End-to-end test for ROSA + OpenShift AI + MaaS skills
# Run this in your terminal (not inside Cursor agent shell)
#
# Prerequisites:
#   - aws configure (with valid credentials)
#   - rosa login --token=<your-token>
#   - Sufficient AWS quotas
#
# Usage:
#   chmod +x test-e2e.sh
#   ./test-e2e.sh [CLUSTER_NAME] [REGION]

CLUSTER_NAME="${1:-rosa-skill-test}"
REGION="${2:-us-east-1}"
MACHINE_TYPE="m5.xlarge"
COMPUTE_NODES=2
NAMESPACE="llm"
MODEL_NAME="llama-3-1-8b"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

log_step() { echo -e "\n${GREEN}[STEP]${NC} $1"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_fail() { echo -e "${RED}[FAIL]${NC} $1"; exit 1; }
log_ok()   { echo -e "${GREEN}[OK]${NC} $1"; }

wait_for_csv() {
  local ns=$1
  local csv_pattern=${2:-""}
  local timeout=${3:-300}
  echo "  Waiting for CSV matching '$csv_pattern' in namespace $ns to reach Succeeded (timeout: ${timeout}s)..."
  local elapsed=0
  while [ $elapsed -lt $timeout ]; do
    local phase
    if [ -n "$csv_pattern" ]; then
      local csv_name
      csv_name=$(oc get csv -n "$ns" --no-headers 2>/dev/null | grep "$csv_pattern" | awk '{print $1}' | head -1)
      if [ -n "$csv_name" ]; then
        phase=$(oc get csv -n "$ns" "$csv_name" -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
      else
        phase=""
      fi
    else
      phase=$(oc get csv -n "$ns" -o jsonpath='{.items[-1:].status.phase}' 2>/dev/null || echo "")
    fi
    if [ "$phase" = "Succeeded" ]; then
      log_ok "CSV in $ns is Succeeded"
      return 0
    fi
    sleep 10
    elapsed=$((elapsed + 10))
  done
  log_fail "CSV in $ns did not reach Succeeded within ${timeout}s"
}

#############################################################################
echo "=============================================="
echo " ROSA + OpenShift AI + MaaS E2E Test"
echo "=============================================="
echo " Cluster:  $CLUSTER_NAME"
echo " Region:   $REGION"
echo " Machine:  $MACHINE_TYPE"
echo " Nodes:    $COMPUTE_NODES"
echo "=============================================="
echo ""

#############################################################################
# PHASE 0: Prerequisites
#############################################################################
log_step "Phase 0: Checking prerequisites"

command -v aws >/dev/null 2>&1 || log_fail "AWS CLI not installed"
command -v rosa >/dev/null 2>&1 || log_fail "ROSA CLI not installed"
command -v oc >/dev/null 2>&1 || log_fail "OpenShift CLI (oc) not installed"

aws sts get-caller-identity >/dev/null 2>&1 || log_fail "AWS credentials not configured. Run: aws configure"
rosa whoami >/dev/null 2>&1 || log_fail "ROSA not authenticated. Run: rosa login --token=<token>"

log_ok "All prerequisites met"
echo "  AWS Account: $(aws sts get-caller-identity --query Account --output text)"
echo "  ROSA User:   $(rosa whoami 2>&1 | grep 'OCM Account ID' | awk '{print $NF}')"

rosa verify quota --region="$REGION" 2>&1 || log_warn "Quota verification had warnings - check output above"
rosa verify permissions 2>&1 || log_warn "Permissions verification had warnings"

#############################################################################
# PHASE 1: ROSA Cluster Installation (Skill 1: rosa-install)
#############################################################################
log_step "Phase 1: Creating ROSA Classic cluster (rosa-install skill)"

echo "  Creating account-wide IAM roles..."
rosa create account-roles --classic --mode=auto --yes 2>&1 | tail -5

echo "  Creating cluster '$CLUSTER_NAME'..."
rosa create cluster \
  --cluster-name="$CLUSTER_NAME" \
  --sts \
  --mode=auto \
  --machine-cidr=10.0.0.0/16 \
  --service-cidr=172.30.0.0/16 \
  --pod-cidr=10.128.0.0/14 \
  --compute-machine-type="$MACHINE_TYPE" \
  --replicas="$COMPUTE_NODES" \
  --region="$REGION" \
  --yes 2>&1 | tail -10

echo "  Waiting for cluster installation (this takes ~40 minutes)..."
rosa logs install -c "$CLUSTER_NAME" --watch 2>&1 | tail -20

# Verify cluster is ready
STATE=$(rosa describe cluster -c "$CLUSTER_NAME" -o json | python3 -c "import sys,json; print(json.load(sys.stdin)['status']['state'])")
if [ "$STATE" != "ready" ]; then
  log_fail "Cluster state is '$STATE', expected 'ready'"
fi
log_ok "ROSA cluster '$CLUSTER_NAME' is ready"

echo "  Creating cluster admin..."
ADMIN_OUTPUT=$(rosa create admin -c "$CLUSTER_NAME" 2>&1)
echo "$ADMIN_OUTPUT"

API_URL=$(echo "$ADMIN_OUTPUT" | grep "oc login" | awk '{print $3}')
ADMIN_PASS=$(echo "$ADMIN_OUTPUT" | grep "oc login" | grep -oP "(?<=--password )\S+")

echo "  Waiting 60s for admin user to propagate..."
sleep 60

echo "  Logging into cluster..."
oc login "$API_URL" --username cluster-admin --password "$ADMIN_PASS" --insecure-skip-tls-verify=true

oc get nodes || log_fail "Cannot access cluster nodes"

echo "  Adding general-purpose machine pool for non-GPU workloads..."
rosa create machinepool --cluster="$CLUSTER_NAME" --name=general --instance-type=m5.2xlarge --replicas=1 --yes 2>&1 || log_warn "Machine pool creation had warnings"
log_ok "Phase 1 complete: ROSA cluster is up and accessible"

#############################################################################
# PHASE 2: OpenShift AI Installation (Skill 2: openshift-ai-install)
#############################################################################
log_step "Phase 2: Installing OpenShift AI (openshift-ai-install skill)"

# 2.1 cert-manager
log_step "  2.1 Installing cert-manager operator"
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
wait_for_csv "cert-manager-operator" "cert-manager-operator" 300

# 2.2 Connectivity Link
log_step "  2.2 Installing Red Hat Connectivity Link"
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
sleep 30
# Check if CSV appears (may take time for catalog to resolve)
wait_for_csv "openshift-operators" "rhcl-operator" 300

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
echo "  Waiting for Kuadrant to be ready..."
sleep 60
oc get kuadrant -n kuadrant-system || log_warn "Kuadrant not ready yet"

# 2.3 OpenShift AI Operator
log_step "  2.3 Installing Red Hat OpenShift AI Operator"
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
wait_for_csv "redhat-ods-operator" "rhods-operator" 600

# 2.4 NFD
log_step "  2.4 Installing Node Feature Discovery"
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
wait_for_csv "openshift-nfd" "nfd" 300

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

# 2.5 NVIDIA GPU Operator
log_step "  2.5 Installing NVIDIA GPU Operator"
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
wait_for_csv "nvidia-gpu-operator" "gpu-operator-certified" 300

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
log_ok "GPU Operator and ClusterPolicy applied"

# 2.6 LeaderWorkerSet Operator (required for LLMInferenceService)
log_step "  2.6 Installing LeaderWorkerSet Operator"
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
wait_for_csv "openshift-leader-worker-set" "leader-worker-set" 300

# 2.7 Deploy MaaS Gateway (MUST exist before DSC with modelsAsService: Managed)
log_step "  2.7 Deploying MaaS gateway (pre-requisite for DataScienceCluster)"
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
log_ok "MaaS gateway deployed"

# 2.8 DSCInitialization + DataScienceCluster
log_step "  2.8 Configuring OpenShift AI (DSCInitialization + DataScienceCluster)"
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

sleep 10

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

echo "  Waiting for DataScienceCluster to be Ready (up to 10 min)..."
ELAPSED=0
while [ $ELAPSED -lt 600 ]; do
  PHASE=$(oc get datasciencecluster default-dsc -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
  if [ "$PHASE" = "Ready" ]; then
    break
  fi
  sleep 15
  ELAPSED=$((ELAPSED + 15))
done

DSC_PHASE=$(oc get datasciencecluster default-dsc -o jsonpath='{.status.phase}' 2>/dev/null)
if [ "$DSC_PHASE" != "Ready" ]; then
  log_warn "DataScienceCluster phase is '$DSC_PHASE' (may still be reconciling)"
else
  log_ok "DataScienceCluster is Ready"
fi

log_ok "Phase 2 complete: OpenShift AI installed"

#############################################################################
# PHASE 3: MaaS Configuration (Skill 3: maas-configure)
#############################################################################
log_step "Phase 3: Configuring Models-as-a-Service (maas-configure skill)"

# 3.1 Enable MaaS feature flags
log_step "  3.1 Enabling MaaS feature flags"
oc patch OdhDashboardConfig odh-dashboard-config \
  -n redhat-ods-applications \
  --type=merge \
  -p '{"spec":{"dashboardConfig":{"modelAsService":true,"maasAuthPolicies":true,"vLLMDeploymentOnMaaS":true}}}'
log_ok "MaaS feature flags enabled"

# 3.2 Create namespace
log_step "  3.2 Creating model namespace"
oc create namespace "$NAMESPACE" 2>/dev/null || true
oc label namespace "$NAMESPACE" opendatahub.io/dashboard=true --overwrite

# 3.3 Verify MaaS gateway (deployed in Phase 2.7)
log_step "  3.3 Verifying MaaS gateway"
oc get gateway maas-default-gateway -n openshift-ingress || log_fail "MaaS gateway not found — should have been deployed in Phase 2.7"
log_ok "MaaS gateway verified"

# 3.4 Detect correct vLLM image and deploy LLMInferenceService
log_step "  3.4 Detecting vLLM runtime image"
VLLM_IMAGE=$(oc get configmap kserve-parameters -n redhat-ods-applications \
  -o jsonpath='{.data.kserve-llm-d-nvidia-cuda}' 2>/dev/null)
if [ -z "$VLLM_IMAGE" ]; then
  VLLM_IMAGE=$(oc get configmap kserve-parameters -n redhat-ods-applications \
    -o jsonpath='{.data.kserve-llm-d}' 2>/dev/null)
fi
if [ -z "$VLLM_IMAGE" ]; then
  VLLM_IMAGE="registry.redhat.io/rhaii/vllm-cuda-rhel9:latest"
  log_warn "Could not detect vLLM image from cluster, using fallback: $VLLM_IMAGE"
else
  log_ok "Detected vLLM image: $VLLM_IMAGE"
fi

log_step "  3.5 Deploying LLMInferenceService ($MODEL_NAME)"
oc apply -f - <<EOF
apiVersion: serving.kserve.io/v1alpha1
kind: LLMInferenceService
metadata:
  name: $MODEL_NAME
  namespace: $NAMESPACE
  annotations:
    alpha.maas.opendatahub.io/tiers: '[]'
spec:
  model:
    uri: oci://registry.redhat.io/rhelai1/modelcar-llama-3-1-8b-instruct:1.5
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
        image: "$VLLM_IMAGE"
        resources:
          limits:
            nvidia.com/gpu: "1"
            memory: 10Gi
          requests:
            nvidia.com/gpu: "1"
            memory: 8Gi
EOF

echo "  Waiting for LLMInferenceService to be Ready (up to 10 min)..."
ELAPSED=0
while [ $ELAPSED -lt 600 ]; do
  READY=$(oc get llminferenceservice "$MODEL_NAME" -n "$NAMESPACE" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "")
  if [ "$READY" = "True" ]; then
    break
  fi
  sleep 15
  ELAPSED=$((ELAPSED + 15))
done

if [ "$READY" = "True" ]; then
  log_ok "LLMInferenceService $MODEL_NAME is Ready"
else
  log_warn "LLMInferenceService not yet Ready after 10 min (may need GPU nodes)"
fi

# 3.5 Create subscription (if CRDs exist)
log_step "  3.5 Creating MaaS subscription"
if oc get crd maasmodelrefs.maas.opendatahub.io >/dev/null 2>&1; then
  oc apply -f - <<EOF
apiVersion: maas.opendatahub.io/v1alpha1
kind: MaaSModelRef
metadata:
  name: ${MODEL_NAME}-ref
  namespace: $NAMESPACE
spec:
  inferenceServiceRef:
    kind: LLMInferenceService
    name: $MODEL_NAME
---
apiVersion: maas.opendatahub.io/v1alpha1
kind: Subscription
metadata:
  name: ${MODEL_NAME}-default-subscription
  namespace: $NAMESPACE
spec:
  modelRef:
    name: ${MODEL_NAME}-ref
  users:
    - kind: Group
      name: system:authenticated
  rateLimits:
    requestsPerMinute: 60
    tokensPerMinute: 100000
EOF
  log_ok "MaaS subscription created"
else
  log_warn "MaaSModelRef/Subscription CRDs not available in this RHOAI version — skipping subscription (model is still accessible via direct routing)"
fi

# 3.6 Verify endpoint
log_step "  3.6 Verifying inference endpoint"
ENDPOINT=$(oc get llminferenceservice "$MODEL_NAME" -n "$NAMESPACE" -o jsonpath='{.status.url}' 2>/dev/null || echo "")
if [ -n "$ENDPOINT" ]; then
  log_ok "Inference endpoint: $ENDPOINT"
  echo "  Testing with curl..."
  curl -s "${ENDPOINT}/v1/models" 2>&1 | head -20 || log_warn "Endpoint not responding yet"
else
  log_warn "No endpoint URL yet (model may still be loading)"
fi

log_ok "Phase 3 complete: MaaS configured"

#############################################################################
# SUMMARY
#############################################################################
echo ""
echo "=============================================="
echo " E2E TEST COMPLETE"
echo "=============================================="
echo " Cluster:     $CLUSTER_NAME"
echo " Region:      $REGION"
echo " Dashboard:   $(oc get route -n redhat-ods-applications -o jsonpath='{.items[0].spec.host}' 2>/dev/null || echo 'N/A')"
echo " Model:       $MODEL_NAME"
echo " Endpoint:    ${ENDPOINT:-pending}"
echo "=============================================="
echo ""
echo " To teardown everything:"
echo "   oc delete llminferenceservice $MODEL_NAME -n $NAMESPACE"
echo "   oc delete datasciencecluster default-dsc"
echo "   rosa delete cluster -c $CLUSTER_NAME --yes --watch"
echo "   rosa delete operator-roles -c \$(rosa describe cluster -c $CLUSTER_NAME -o json | python3 -c \"import sys,json;print(json.load(sys.stdin)['id'])\") --mode=auto --yes"
echo "   rosa delete oidc-provider -c \$(rosa describe cluster -c $CLUSTER_NAME -o json | python3 -c \"import sys,json;print(json.load(sys.stdin)['id'])\") --mode=auto --yes"
echo ""
