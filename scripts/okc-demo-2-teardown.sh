#!/usr/bin/env bash
# okc-demo-2: remove the backup demo from the hub. Does NOT touch the first demo (okc-demo / managed-hcp).
# Run in the hub web terminal as cluster-admin.  Set KEEP_CLUSTER=1 to keep okc2-hcp and remove only the GitOps demo.
set -uo pipefail
HC_NAME="${HC_NAME:-okc2-hcp}"
HC_NS="${HC_NS:-clusters}"

echo "=== Removing the GitOps demo objects ==="
oc delete applicationset okc-demo-2-vm -n openshift-gitops --ignore-not-found
oc delete gitopscluster okc-demo-2-gitops -n openshift-gitops --ignore-not-found
oc delete placement okc-demo-2-placement -n openshift-gitops --ignore-not-found
oc delete configmap okc-demo-2-acm-placement -n openshift-gitops --ignore-not-found
oc delete rolebinding,role okc-demo-2-placementdecisions-reader -n openshift-gitops --ignore-not-found
oc delete namespace okc-demo-2 --ignore-not-found --wait=false   # the hub copy of the VM
oc label managedcluster local-cluster okc-demo-2- 2>/dev/null || true
# The "global" ManagedClusterSetBinding is left in place: the first demo uses it too.

if [ "${KEEP_CLUSTER:-0}" = 1 ]; then echo "Keeping ${HC_NAME}."; exit 0; fi

echo "=== Destroying hosted cluster ${HC_NAME} (worker VMs, control plane, disks) ==="
oc delete managedcluster "${HC_NAME}" --ignore-not-found --wait=false
if command -v hcp >/dev/null 2>&1 || [ -x ./okc2-work/hcp ]; then
  HCP=$(command -v hcp || echo ./okc2-work/hcp)
  "${HCP}" destroy cluster kubevirt --name "${HC_NAME}" --namespace "${HC_NS}"
else
  oc delete hostedcluster "${HC_NAME}" -n "${HC_NS}" --ignore-not-found
fi
echo "Done. Check:  oc get hostedcluster,nodepool -n ${HC_NS};  oc get ns ${HC_NS}-${HC_NAME}"
