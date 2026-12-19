#!/usr/bin/env bash
# Build the runtime image from the RPMs and import it into the local k3s.
# RPMs come from output/artifacts (make rpm pxf) or, if absent, from the GitHub release.
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=/dev/null
source config/build.env

ARTIFACTS=output/artifacts
CONTEXT=output/k8s-image
RPMS=("warehouse-pg-$RPM_VERSION-$RPM_RELEASE.el$EL_VERSION.$ARCH.rpm" "$PXF_RPM")

mkdir -p "$ARTIFACTS"
for rpm in "${RPMS[@]}"; do
  for f in "$rpm" "$rpm.sha256"; do
    [[ -f $ARTIFACTS/$f ]] && continue
    echo "downloading $f"
    curl -fsSL -o "$ARTIFACTS/$f.part" "$RELEASE_URL/$GP_VERSION/$f"
    mv "$ARTIFACTS/$f.part" "$ARTIFACTS/$f"
  done
  (cd "$ARTIFACTS" && sha256sum -c "$rpm.sha256")
done

rm -rf "$CONTEXT"
mkdir -p "$CONTEXT/rpms"
cp k8s/image/* "$CONTEXT/"
for rpm in "${RPMS[@]}"; do cp "$ARTIFACTS/$rpm" "$CONTEXT/rpms/"; done
docker build -t "$K8S_IMAGE" "$CONTEXT"
docker save "$K8S_IMAGE" | k3s ctr images import -
