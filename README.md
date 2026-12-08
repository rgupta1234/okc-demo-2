# okc-demo-2: backup demo

A second, fully separate copy of the OKC RHUG demo: **one git commit changes a VM on two clusters** (the ACM hub and a hosted cluster running on OpenShift Virtualization), using ACM + OpenShift GitOps (Argo CD).

Nothing here shares a name with the first demo (`okc-demo`, cluster `managed-hcp`), so both can run on the same hub.

| Thing | First demo | This demo |
|---|---|---|
| Git repo | `rgupta1234/OKC-demo` | `rgupta1234/okc-demo-2` |
| Hosted cluster | `managed-hcp` | `okc2-hcp` (created by the script) |
| Namespace / VM | `okc-demo` / `okc-demo-vm` | `okc-demo-2` / `okc2-vm` |
| Cluster label | `okc-demo=true` | `okc-demo-2=true` |
| Placement / GitOpsCluster | `okc-demo-placement` / `okc-demo-gitops` | `okc-demo-2-placement` / `okc-demo-2-gitops` |
| ApplicationSet / apps | `okc-demo-vm` / `okc-demo-vm-<cluster>` | `okc-demo-2-vm` / `okc-demo-2-vm-<cluster>` |

## Layout
```
vm/okc2-vm.yaml                       the VM Argo CD syncs (edit this during the demo)
vm/kustomization.yaml
bootstrap/okc-demo-2-bootstrap.yaml   ACM + Argo CD wiring, applied once on the hub
scripts/okc-demo-2-setup.sh           builds everything (40-60 min)
scripts/okc-demo-2-teardown.sh        removes everything from this demo only
```

## The lab it targets
- Hub: `cluster-6jjlj` — https://console-openshift-console.apps.cluster-6jjlj.dyn.redhatworkshops.io
- Already there: ACM, OpenShift Virtualization, OpenShift GitOps, ODF/Ceph storage
- The script adds: **MetalLB** (operator + `okc-demo-2-pool`, addresses .200–.220 on the node subnet, override with `METALLB_RANGE=`), makes `ocs-external-storagecluster-ceph-rbd-immediate` the default StorageClass, and turns on hosted control planes if they're off.
- The first demo stays on its own lab, untouched.

## Run it
In the **hub web terminal** (console `>_` icon), as cluster-admin:
```bash
curl -sLO https://raw.githubusercontent.com/rgupta1234/okc-demo-2/main/scripts/okc-demo-2-setup.sh
chmod +x okc-demo-2-setup.sh
nohup ./okc-demo-2-setup.sh > okc2-setup.log 2>&1 &
tail -f okc2-setup.log
```
Defaults: 3 workers × 4 cores × 12 GiB. The script checks the hub has room first and stops with options if not (for example, scale the first demo's NodePool down, or `WORKERS=2`).

## Lessons built in (from the first demo)
- **12 GiB workers**: 8 GiB workers leave too little room for a nested VM.
- **Hub capacity check** before creating anything.
- **Immediate default StorageClass** on the hub so nested disk clones never sit in `PendingPopulation`.
- **MetalLB installed and configured** when the hub has none.
- **Default ingress**: the hosted apps domain sits under the hub's, so no MetalLB apps service or lab DNS is needed.
- **VM disk imported from a container image** (`quay.io/containerdisks/fedora`), not cloned from a boot image, so it avoids the clone getting stuck in `PendingPopulation`.
- **Smaller VM** (1 socket, 2 GiB) so it schedules on nested workers.
- **StorageProfile** set to RWO/Filesystem with `copy` clones.
- **Emulation** for nested Virtualization (no `/dev/kvm` inside worker VMs).
- `ignoreDifferences` so apps show Synced.
- Run on the hub: the hosted API uses a private MetalLB IP.

## The demo
1. Argo CD shows `okc-demo-2-vm-okc2-hcp` and `okc-demo-2-vm-local-cluster`, both Synced. Argo CD checks git every 60 seconds.
2. In `vm/okc2-vm.yaml`: `sockets: 1` → `2`, `guest: 2Gi` → `4Gi`. Commit, push.
3. Hub VM hot-plugs live. Nested VM shows *Restart required* (RWO storage), so restart it.

Login on the VM console: `fedora` / `okc-demo-2`.
