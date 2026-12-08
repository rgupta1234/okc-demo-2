#!/usr/bin/env bash
# =============================================================================
# okc-demo-2: BACKUP DEMO, fully separate from the first demo (okc-demo / managed-hcp).
#
# Builds, on an ACM hub with OpenShift Virtualization + MetalLB + OpenShift GitOps:
#   1. A NEW hosted control plane cluster "okc2-hcp" on OpenShift Virtualization
#      (control plane as pods on the hub, workers as VMs on the hub)
#   2. Its worker NodePool (sized to fit the hub - checked before anything is created)
#   3. ACM import of the new cluster
#   4. OpenShift Virtualization inside okc2-hcp (software emulation, no /dev/kvm there)
#   5. Storage defaults for the nested KubeVirt CSI storage
#   6. The GitOps demo: label clusters okc-demo-2=true, apply this repo's bootstrap
#
# Names used (nothing is shared with the first demo):
#   hosted cluster okc2-hcp | namespace okc-demo-2 | VM okc2-vm | label okc-demo-2=true
#   ApplicationSet okc-demo-2-vm | repo github.com/rgupta1234/okc-demo-2
#
# Run it in the hub web terminal OR on a laptop logged in to the hub (oc login) as cluster-admin.
# From a laptop, the private hosted API is reached with an automatic oc port-forward tunnel.
# The web terminal restarts on idle, so run it in the background:
#   curl -sLO https://raw.githubusercontent.com/rgupta1234/okc-demo-2/main/scripts/okc-demo-2-setup.sh
#   chmod +x okc-demo-2-setup.sh
#   nohup ./okc-demo-2-setup.sh > okc2-setup.log 2>&1 &
#   tail -f okc2-setup.log
# Safe to re-run: every step skips what already exists. Takes 40-60 minutes.
#
# Settings (environment variables):
#   HC_NAME=okc2-hcp  WORKERS=3  WORKER_CORES=4  WORKER_MEMORY=12Gi  WORKER_DISK=32Gi
#   RELEASE_IMAGE=<ocp-release image>   (default: whatever the hcp CLI picks)
#   LABEL_HUB=true   (also run the demo VM on the hub, local-cluster)
#   FORCE=1          (skip the hub capacity check)
# =============================================================================
set -euo pipefail

# ---- This lab (filled in from your answers, 2026-12-07) ----------------------
# Hub:      cluster-6jjlj  https://console-openshift-console.apps.cluster-6jjlj.dyn.redhatworkshops.io
# Has:      ACM, OpenShift Virtualization, OpenShift GitOps, ODF/Ceph storage
# Missing:  MetalLB -> the script installs it (step 0b)
# Workers:  3 x 4 cores x 12 GiB.  Demo VM runs on the hub AND on okc2-hcp.
EXPECTED_HUB="${EXPECTED_HUB:-cluster-6jjlj}"
# MetalLB addresses: picked automatically from the top of the hub node subnet (.200-.220),
# skipping any address a node already uses. Override with e.g.
#   METALLB_RANGE=10.10.10.200-10.10.10.220 ./okc-demo-2-setup.sh
METALLB_RANGE="${METALLB_RANGE:-}"
# Hub StorageClass to make the default (Immediate binding avoids the stuck-clone problem)
IMMEDIATE_SC="${IMMEDIATE_SC:-ocs-external-storagecluster-ceph-rbd-immediate}"
# -----------------------------------------------------------------------------

HC_NAME="${HC_NAME:-okc2-hcp}"
HC_NS="${HC_NS:-clusters}"
WORKERS="${WORKERS:-3}"
WORKER_CORES="${WORKER_CORES:-4}"
WORKER_MEMORY="${WORKER_MEMORY:-12Gi}"
WORKER_DISK="${WORKER_DISK:-32Gi}"
RELEASE_IMAGE="${RELEASE_IMAGE:-}"
LABEL_HUB="${LABEL_HUB:-true}"
DEMO_LABEL="okc-demo-2"
DEMO_NS="okc-demo-2"
REPO_RAW="${REPO_RAW:-https://raw.githubusercontent.com/rgupta1234/okc-demo-2/main}"
CP_NS="${HC_NS}-${HC_NAME}"
WORKDIR="${WORKDIR:-$PWD/okc2-work}"
HCP_KUBECONFIG="${WORKDIR}/${HC_NAME}.kubeconfig"
mkdir -p "${WORKDIR}"

hc()   { oc --kubeconfig "${HCP_KUBECONFIG}" --request-timeout=20s "$@"; }
step() { echo; echo "=== $* ===  ($(date +%H:%M:%S))"; }
wait_for() {  # wait_for "<description>" <timeout seconds> <command...>
  local what="$1" t="$2"; shift 2
  echo -n "Waiting for ${what} "
  for ((i=0; i<t; i+=15)); do
    if "$@" >/dev/null 2>&1; then echo " ok"; return 0; fi
    echo -n "."; sleep 15
  done
  echo " TIMED OUT"; return 1
}
to_mib() {  # Kubernetes quantity -> MiB
  awk -v q="$1" 'BEGIN{
    n=q; sub(/[A-Za-z]+$/,"",n); u=q; sub(/^[0-9.]+/,"",u)
    f["Ki"]=1/1024; f["Mi"]=1; f["Gi"]=1024; f["Ti"]=1048576
    f["k"]=1000/1048576; f["M"]=1000000/1048576; f["G"]=1000000000/1048576; f[""]=1/1048576
    printf "%d", n*f[u] }'
}

# -----------------------------------------------------------------------------
step "0. Checks"
oc whoami >/dev/null
oc auth can-i '*' '*' --all-namespaces >/dev/null || { echo "ERROR: needs cluster-admin on the hub"; exit 1; }
HUB_APPS=$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}')
echo "Hub apps domain: ${HUB_APPS}"
case "${HUB_APPS}" in
  *"${EXPECTED_HUB}"*) ;;
  *) echo "WARNING: logged in to ${HUB_APPS}, not ${EXPECTED_HUB}. Ctrl+C within 15s to stop."; sleep 15 ;;
esac
oc get hyperconverged -A --no-headers 2>/dev/null | grep -q . || { echo "ERROR: OpenShift Virtualization is not installed on the hub"; exit 1; }
oc get route openshift-gitops-server -n openshift-gitops >/dev/null 2>&1 || { echo "ERROR: OpenShift GitOps is not installed on the hub"; exit 1; }
oc get crd hostedclusters.hypershift.openshift.io >/dev/null 2>&1 || {
  echo "Hosted control planes not enabled yet - enabling the hypershift add-on in MultiClusterEngine"
  oc patch mce multiclusterengine --type merge -p '{"spec":{"overrides":{"components":[{"name":"hypershift","enabled":true}]}}}'
  wait_for "the HostedCluster API" 900 oc get crd hostedclusters.hypershift.openshift.io; }

# ---- Hub storage: make the Immediate RBD class the default ----
# kubevirt-csi creates the nested cluster's disks with the hub default class. A
# WaitForFirstConsumer default leaves clones stuck in PendingPopulation.
if oc get storageclass "${IMMEDIATE_SC}" >/dev/null 2>&1; then
  for sc in $(oc get storageclass -o jsonpath='{range .items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")]}{.metadata.name}{" "}{end}'); do
    [ "$sc" = "${IMMEDIATE_SC}" ] || oc annotate storageclass "$sc" storageclass.kubernetes.io/is-default-class=false --overwrite
  done
  oc annotate storageclass "${IMMEDIATE_SC}" storageclass.kubernetes.io/is-default-class=true --overwrite
fi
DEF_SC=$(oc get storageclass -o jsonpath='{range .items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")]}{.metadata.name}{" "}{.volumeBindingMode}{end}')
echo "Hub default StorageClass: ${DEF_SC:-NONE}"
[ -n "${DEF_SC}" ] || { echo "ERROR: the hub needs a default StorageClass"; exit 1; }
case "${DEF_SC}" in *WaitForFirstConsumer*) echo "WARNING: default class is WaitForFirstConsumer; nested disk clones may get stuck." ;; esac

# ---- 0b. MetalLB (the hosted cluster's API gets a LoadBalancer IP) ----
if ! oc get ipaddresspool -n metallb-system --no-headers 2>/dev/null | grep -q .; then
  echo "Installing MetalLB"
  cat <<'EOF' | oc apply -f -
apiVersion: v1
kind: Namespace
metadata:
  name: metallb-system
---
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: metallb-operator
  namespace: metallb-system
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: metallb-operator-sub
  namespace: metallb-system
spec:
  channel: stable
  name: metallb-operator
  source: redhat-operators
  sourceNamespace: openshift-marketplace
  installPlanApproval: Automatic
EOF
  mlb_csv_ok() { oc get csv -n metallb-system -o jsonpath='{.items[*].status.phase}' | grep -q Succeeded; }
  wait_for "the MetalLB operator" 900 mlb_csv_ok
  wait_for "the MetalLB API" 300 oc get crd metallbs.metallb.io
  cat <<'EOF' | oc apply -f -
apiVersion: metallb.io/v1beta1
kind: MetalLB
metadata:
  name: metallb
  namespace: metallb-system
EOF
  wait_for "the MetalLB speakers" 600 oc rollout status ds/speaker -n metallb-system --timeout=10s
  wait_for "the IPAddressPool API" 300 oc get crd ipaddresspools.metallb.io

  if [ -z "${METALLB_RANGE}" ]; then
    NODE_IPS=$(oc get nodes -o jsonpath='{range .items[*]}{.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}')
    PREFIX=$(echo "${NODE_IPS}" | head -1 | cut -d. -f1-3)
    for i in $(seq 200 220); do
      echo "${NODE_IPS}" | grep -qx "${PREFIX}.${i}" && { echo "ERROR: node uses ${PREFIX}.${i}; set METALLB_RANGE"; exit 1; }
    done
    METALLB_RANGE="${PREFIX}.200-${PREFIX}.220"
  fi
  echo "MetalLB address range: ${METALLB_RANGE}"
  cat <<EOF | oc apply -f -
apiVersion: metallb.io/v1beta1
kind: IPAddressPool
metadata:
  name: okc-demo-2-pool
  namespace: metallb-system
spec:
  addresses:
    - ${METALLB_RANGE}
---
apiVersion: metallb.io/v1beta1
kind: L2Advertisement
metadata:
  name: okc-demo-2-l2
  namespace: metallb-system
spec:
  ipAddressPools:
    - okc-demo-2-pool
EOF
else
  echo "MetalLB already set up: $(oc get ipaddresspool -n metallb-system -o jsonpath='{.items[*].spec.addresses}')"
fi

# ---- Hub capacity: will the worker VMs fit? (one VM per hub node slot, first fit) ----
if oc get hostedcluster "${HC_NAME}" -n "${HC_NS}" >/dev/null 2>&1; then
  echo "${HC_NAME} already exists - skipping the capacity check."
elif [ "${FORCE:-0}" != 1 ]; then
  NEED=$(( $(to_mib "${WORKER_MEMORY}") + 512 ))
  echo "Each worker VM needs about ${NEED} MiB on one hub node. Free memory (allocatable - requested):"
  FREE_LIST=""
  for n in $(oc get nodes -l node-role.kubernetes.io/worker -o jsonpath='{.items[*].metadata.name}'); do
    alloc=$(to_mib "$(oc get node "$n" -o jsonpath='{.status.allocatable.memory}')")
    req=$(oc describe node "$n" | awk '/Allocated resources/{f=1} f && $1=="memory"{print $2; exit}')
    free=$(( alloc - $(to_mib "${req:-0}") ))
    echo "  $n: ${free} MiB free"
    FREE_LIST="${FREE_LIST} ${free}"
  done
  PLACED=$(echo "${FREE_LIST}" | tr ' ' '\n' | grep -v '^$' | sort -rn | awk -v need="${NEED}" -v want="${WORKERS}" '
    {free[NR]=$1} END{c=0; for(k=0;k<want;k++){best=0; for(i in free) if(free[i]>=need && (best==0 || free[i]>free[best])) best=i; if(best){free[best]-=need; c++}} print c}')
  echo "Worker VMs that fit: ${PLACED} of ${WORKERS} (plus ~6 GiB for the control plane pods)"
  if [ "${PLACED}" -lt "${WORKERS}" ]; then
    echo "ERROR: the hub does not have room. Options:"
    echo "  - fewer/smaller workers:  WORKERS=2 WORKER_MEMORY=10Gi ./okc-demo-2-setup.sh"
    echo "  - scale down the first demo:  oc scale nodepool managed-hcp-workers -n clusters --replicas=2"
    echo "  - run anyway:  FORCE=1 ./okc-demo-2-setup.sh"
    exit 1
  fi
fi

# ---- hcp CLI: download it from the hub (MCE serves it) ----
if ! command -v hcp >/dev/null 2>&1 && [ ! -x "${WORKDIR}/hcp" ]; then
  ARCH=$(uname -m); case "${ARCH}" in x86_64) ARCH=amd64 ;; aarch64) ARCH=arm64 ;; esac
  URL=$(oc get consoleclidownloads hcp-cli-download -o jsonpath='{range .spec.links[*]}{.href}{"\n"}{end}' 2>/dev/null | grep -i "linux/${ARCH}" | head -1)
  [ -n "${URL}" ] || { echo "ERROR: hcp CLI download not found (oc get consoleclidownloads hcp-cli-download)"; exit 1; }
  echo "Downloading hcp CLI: ${URL}"
  curl -skL "${URL}" | tar -xz -C "${WORKDIR}"
  chmod +x "${WORKDIR}/hcp"
fi
HCP=$(command -v hcp || echo "${WORKDIR}/hcp")
"${HCP}" version 2>/dev/null | head -2 || true

# -----------------------------------------------------------------------------
step "1. Hosted cluster ${HC_NAME} (control plane as pods in ${CP_NS})"
if oc get hostedcluster "${HC_NAME}" -n "${HC_NS}" >/dev/null 2>&1; then
  echo "${HC_NAME} already exists."
else
  oc get secret pull-secret -n openshift-config -o jsonpath='{.data.\.dockerconfigjson}' | base64 -d > "${WORKDIR}/pull-secret.json"
  ARGS=(create cluster kubevirt
        --name "${HC_NAME}" --namespace "${HC_NS}"
        --node-pool-replicas "${WORKERS}"
        --cores "${WORKER_CORES}" --memory "${WORKER_MEMORY}"
        --root-volume-size "${WORKER_DISK%Gi}"
        --pull-secret "${WORKDIR}/pull-secret.json"
        --control-plane-availability-policy SingleReplica)
  [ -n "${RELEASE_IMAGE}" ] && ARGS+=(--release-image "${RELEASE_IMAGE}")
  "${HCP}" "${ARGS[@]}"
  rm -f "${WORKDIR}/pull-secret.json"
fi
oc wait hostedcluster "${HC_NAME}" -n "${HC_NS}" --for=condition=Available --timeout=30m
oc get hostedcluster "${HC_NAME}" -n "${HC_NS}"

# -----------------------------------------------------------------------------
step "2. Worker VMs (${WORKERS} x ${WORKER_CORES} cores / ${WORKER_MEMORY})"
NP=$(oc get nodepool -n "${HC_NS}" -o jsonpath="{range .items[?(@.spec.clusterName==\"${HC_NAME}\")]}{.metadata.name}{end}")
echo "NodePool: ${NP}"
oc scale nodepool "${NP}" -n "${HC_NS}" --replicas="${WORKERS}"
wait_for "the admin kubeconfig" 900 oc get secret "${HC_NAME}-admin-kubeconfig" -n "${HC_NS}"
oc extract "secret/${HC_NAME}-admin-kubeconfig" -n "${HC_NS}" --to=- --confirm > "${HCP_KUBECONFIG}" 2>/dev/null
echo "Hosted API: $(grep -m1 'server:' "${HCP_KUBECONFIG}" | awk '{print $2}')"
if ! wait_for "the hosted API to answer" 90 hc get --raw /readyz; then
  # Laptop case: the API's MetalLB IP is on the lab's private network. Tunnel to it
  # through the hub with oc port-forward (restarted automatically if it drops).
  API_HOST=$(grep -m1 'server:' "${HCP_KUBECONFIG}" | sed -E 's#.*https://([^:/]+).*#\1#')
  echo "Not reachable directly - tunnelling through the hub (localhost:16443 -> ${CP_NS}/kube-apiserver)"
  ( while true; do oc port-forward -n "${CP_NS}" svc/kube-apiserver 16443:6443 >/dev/null 2>&1; sleep 2; done ) &
  TUNNEL_PID=$!
  trap 'pkill -P ${TUNNEL_PID} 2>/dev/null; kill ${TUNNEL_PID} 2>/dev/null' EXIT
  CLUSTER_ENTRY=$(oc --kubeconfig "${HCP_KUBECONFIG}" config view -o jsonpath='{.clusters[0].name}')
  oc --kubeconfig "${HCP_KUBECONFIG}" config set-cluster "${CLUSTER_ENTRY}" \
     --server=https://127.0.0.1:16443 --tls-server-name="${API_HOST}" >/dev/null
  wait_for "the hosted API through the tunnel" 120 hc get --raw /readyz || {
    echo "ERROR: cannot reach the hosted API even through the hub. Check: oc get svc kube-apiserver -n ${CP_NS}"; exit 1; }
fi
nodes_ready() { [ "$(hc get nodes --no-headers 2>/dev/null | awk '$2=="Ready"' | wc -l | tr -d ' ')" -ge "${WORKERS}" ]; }
echo "(watch: oc get nodepool -n ${HC_NS}; oc get vmi -n ${CP_NS})"
wait_for "${WORKERS} Ready workers (10-20 min)" 2700 nodes_ready
hc get nodes

hc_completed() { [ "$(oc get hostedcluster "${HC_NAME}" -n "${HC_NS}" -o jsonpath='{.status.version.history[0].state}')" = Completed ]; }
wait_for "the hosted cluster install to complete" 2400 hc_completed
oc get hostedcluster "${HC_NAME}" -n "${HC_NS}"

# -----------------------------------------------------------------------------
step "3. ACM import of ${HC_NAME}"
# ACM usually imports hosted clusters by itself; if not, import it in hosted mode.
if ! wait_for "ACM to import ${HC_NAME} on its own" 300 oc get managedcluster "${HC_NAME}"; then
  cat <<EOF | oc apply -f -
apiVersion: cluster.open-cluster-management.io/v1
kind: ManagedCluster
metadata:
  name: ${HC_NAME}
  annotations:
    import.open-cluster-management.io/hosting-cluster-name: local-cluster
    import.open-cluster-management.io/klusterlet-deploy-mode: Hosted
    open-cluster-management/created-via: hypershift
  labels:
    cloud: auto-detect
    vendor: OpenShift
spec:
  hubAcceptsClient: true
EOF
  cat <<EOF | oc apply -f -
apiVersion: agent.open-cluster-management.io/v1
kind: KlusterletAddonConfig
metadata:
  name: ${HC_NAME}
  namespace: ${HC_NAME}
spec:
  applicationManager: {enabled: true}
  certPolicyController: {enabled: true}
  policyController: {enabled: true}
  searchCollector: {enabled: true}
EOF
fi
mc_available() { [ "$(oc get managedcluster "${HC_NAME}" -o jsonpath='{.status.conditions[?(@.type=="ManagedClusterConditionAvailable")].status}')" = True ]; }
wait_for "${HC_NAME} to be Available in ACM" 900 mc_available
oc get managedcluster "${HC_NAME}"

# -----------------------------------------------------------------------------
step "4. OpenShift Virtualization inside ${HC_NAME}"
cat <<'EOF' | hc apply -f -
apiVersion: v1
kind: Namespace
metadata:
  name: openshift-cnv
---
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: kubevirt-hyperconverged-group
  namespace: openshift-cnv
spec:
  targetNamespaces: [openshift-cnv]
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: hco-operatorhub
  namespace: openshift-cnv
spec:
  source: redhat-operators
  sourceNamespace: openshift-marketplace
  name: kubevirt-hyperconverged
  channel: stable
  installPlanApproval: Automatic
EOF
csv_ok() { hc get csv -n openshift-cnv -o jsonpath='{.items[*].status.phase}' | grep -q Succeeded; }
wait_for "the Virtualization operator (3-5 min)" 1200 csv_ok
wait_for "the HyperConverged API" 300 hc get crd hyperconvergeds.hco.kubevirt.io
# The worker VMs have no /dev/kvm, so nested VMs run in software emulation.
cat <<'EOF' | hc apply -f -
apiVersion: hco.kubevirt.io/v1beta1
kind: HyperConverged
metadata:
  name: kubevirt-hyperconverged
  namespace: openshift-cnv
  annotations:
    kubevirt.kubevirt.io/jsonpatch: '[{"op":"add","path":"/spec/configuration/developerConfiguration/useEmulation","value":true}]'
spec: {}
EOF
hc wait hyperconverged kubevirt-hyperconverged -n openshift-cnv --for=condition=Available --timeout=25m

# -----------------------------------------------------------------------------
step "5. Storage defaults for nested KubeVirt CSI storage"
wait_for "the StorageProfile" 600 hc get storageprofile kubevirt-csi-infra-default
hc patch storageprofile kubevirt-csi-infra-default --type merge -p \
  '{"spec":{"claimPropertySets":[{"accessModes":["ReadWriteOnce"],"volumeMode":"Filesystem"}],"cloneStrategy":"copy"}}'

# -----------------------------------------------------------------------------
step "6. The GitOps demo: label clusters ${DEMO_LABEL}=true, apply the bootstrap"
oc label managedcluster "${HC_NAME}" "${DEMO_LABEL}=true" --overwrite
[ "${LABEL_HUB}" = true ] && oc label managedcluster local-cluster "${DEMO_LABEL}=true" --overwrite
oc apply -f "${REPO_RAW}/bootstrap/okc-demo-2-bootstrap.yaml"
# Argo CD checks git every 60s (default is 3 min plus random jitter) so a commit lands on both clusters within ~1 min.
oc patch argocd openshift-gitops -n openshift-gitops --type merge \
  -p '{"spec":{"controller":{"appSync":"60s"},"extraConfig":{"timeout.reconciliation.jitter":"0s"}}}'
apps_ok() { [ "$(oc get applications.argoproj.io -n openshift-gitops --no-headers 2>/dev/null | grep -c "^okc-demo-2-vm-")" -ge 1 ]; }
wait_for "Argo CD applications" 600 apps_ok
oc get applications.argoproj.io -n openshift-gitops | grep -E "NAME|okc-demo-2" || true

# -----------------------------------------------------------------------------
GITOPS_HOST=$(oc get route openshift-gitops-server -n openshift-gitops -o jsonpath='{.spec.host}')
cat <<EOF

=== Done ($(date +%H:%M:%S)) ===
Hosted console:  https://console-openshift-console.apps.${HC_NAME}.${HUB_APPS}
                 kubeadmin password:
                 oc get secret ${HC_NAME}-kubeadmin-password -n ${HC_NS} -o jsonpath='{.data.password}' | base64 -d; echo
Kubeconfig:      ${HCP_KUBECONFIG}
Argo CD:         https://${GITOPS_HOST}   (apps okc-demo-2-vm-${HC_NAME} and okc-demo-2-vm-local-cluster)
Webhook:         GitHub okc-demo-2 > Settings > Webhooks:  https://${GITOPS_HOST}/api/webhook (JSON, push)
Watch the VM:    oc --kubeconfig ${HCP_KUBECONFIG} get dv,vm,vmi -n ${DEMO_NS}
                 (first boot: image import + emulated boot, 10-20 min)

Demo: in vm/okc2-vm.yaml change sockets 1->2 (and guest 2Gi->4Gi), push.
  hub VM: hot-plugs live.   ${HC_NAME} VM: Restart required (RWO storage), then restart it.
Remove everything:  ./okc-demo-2-teardown.sh
EOF
