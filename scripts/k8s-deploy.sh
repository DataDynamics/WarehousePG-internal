#!/usr/bin/env bash
# Deploy WarehousePG to the local k3s. Run as root on the node that holds the data.
# Safe to run again: existing data and secrets are kept.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ -f k8s/deploy.env ]] || { echo "copy k8s/deploy.env.example to k8s/deploy.env and edit it" >&2; exit 1; }
set -a
# shellcheck source=/dev/null
source config/build.env
# shellcheck source=/dev/null
source k8s/deploy.env
set +a
export KUBECONFIG=${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}
GPADMIN_UID=7432
# In the pod template, so that a rebuilt image with the same tag replaces the pods.
IMAGE_DIGEST=$(k3s ctr images ls "name==$K8S_IMAGE" | awk 'NR == 2 {print $3}')
[[ -n $IMAGE_DIGEST ]] || { echo "$K8S_IMAGE is not in k3s: run make k8s-image" >&2; exit 1; }
export IMAGE_DIGEST

# Resizing needs gpexpand; changing the numbers alone would break the cluster.
current=$(kubectl -n "$NAMESPACE" get configmap whpg-env --ignore-not-found \
  -o jsonpath='{.data.SEGMENT_HOSTS}x{.data.PRIMARIES_PER_HOST}')
if [[ -n $current && $current != "$SEGMENT_HOSTS"x"$PRIMARIES_PER_HOST" ]]; then
  echo "cluster shape is $current and cannot be changed here" >&2
  exit 1
fi

umask 077
mkdir -p "$SECRETS_DIR"
for key in id_ed25519 host_ed25519; do
  [[ -f $SECRETS_DIR/$key ]] || ssh-keygen -q -t ed25519 -N '' -C whpg -f "$SECRETS_DIR/$key"
done
[[ -f $SECRETS_DIR/admin-password ]] || openssl rand -hex 24 | tr -d '\n' >"$SECRETS_DIR/admin-password"

pods=(whpg-coordinator-0)
for ((i = 0; i < SEGMENT_HOSTS; i++)); do pods+=("whpg-segment-$i"); done

kubectl create namespace "$NAMESPACE" --dry-run=client -o yaml | kubectl apply -f -
kubectl -n "$NAMESPACE" create secret generic whpg-ssh --dry-run=client -o yaml \
  --from-file="$SECRETS_DIR/id_ed25519" --from-file="$SECRETS_DIR/id_ed25519.pub" \
  --from-file="$SECRETS_DIR/host_ed25519" --from-file="$SECRETS_DIR/host_ed25519.pub" | kubectl apply -f -
kubectl -n "$NAMESPACE" create secret generic whpg-admin --dry-run=client -o yaml \
  --from-literal=username="$ADMIN_USER" --from-file=password="$SECRETS_DIR/admin-password" | kubectl apply -f -

for pod in "${pods[@]}"; do
  dir=$DATA_ROOT/${pod#whpg-}
  [[ -d $dir ]] || { mkdir -p "$dir"; chown "$GPADMIN_UID:$GPADMIN_UID" "$dir"; chmod 700 "$dir"; }
  kubectl apply -f - <<EOF
apiVersion: v1
kind: PersistentVolume
metadata: {name: $NAMESPACE-${pod#whpg-}}
spec:
  capacity: {storage: 1Ti}   # nominal, not enforced
  accessModes: [ReadWriteOnce]
  persistentVolumeReclaimPolicy: Retain
  storageClassName: ""
  claimRef: {namespace: $NAMESPACE, name: data-$pod}
  local: {path: $dir}
  nodeAffinity:
    required:
      nodeSelectorTerms:
      - matchExpressions:
        - {key: kubernetes.io/hostname, operator: In, values: [$NODE_NAME]}
EOF
done

envsubst <k8s/warehousepg.yaml.tpl | kubectl apply -f -
kubectl -n "$NAMESPACE" rollout status statefulset/whpg-segment statefulset/whpg-coordinator --timeout=15m
