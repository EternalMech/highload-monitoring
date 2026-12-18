#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
k8s=1.34.0
version=1.28.3
platform=infra/platform
charts="$platform/.charts/istio-$version/manifests/charts"

bash scripts/istio.sh
helm dependency build deploy
helm template istio-base "$charts/base" --version "$version" --namespace istio-system \
  --include-crds --kube-version "$k8s" > "$work/base.yaml"
for kind in application appproject; do
  curl -fsSL --retry 3 "https://raw.githubusercontent.com/argoproj/argo-cd/v3.2.3/manifests/crds/$kind-crd.yaml" -o "$work/$kind.yaml"
done
(
  cd "$work"
  shasum -a 256 -c <<'HASHES'
8f7ab4fc146af169e1033a97ea55ad77687b98d7ba95bf39f286ab751e7504f3  application.yaml
d3b1e7d1c88146d6476d6458c824fea85aac56c1129f7d9c97acca14d98f76ad  appproject.yaml
HASHES
)

validate_manifests() {
  kubeconform -strict -summary -kubernetes-version "$k8s" -schema-location default \
    -schema-location "$work/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" "$@"
}

for env in dev prod; do
  helm template istiod "$charts/istio-control/istio-discovery" --version "$version" \
    --namespace istio-system -f "$platform/istiod-$env.yaml" --kube-version "$k8s" > "$work/istiod.yaml"
  helm template istio-ingressgateway "$charts/gateway" --version "$version" \
    --namespace istio-ingress -f "$platform/gateway-$env.yaml" --kube-version "$k8s" > "$work/ingress.yaml"
  helm template monitoring kube-prometheus-stack --repo https://prometheus-community.github.io/helm-charts \
    --version 80.6.0 --namespace monitoring -f "$platform/monitoring-values-$env.yaml" \
    --include-crds --kube-version "$k8s" > "$work/monitoring.yaml"
  if [[ "$env" == dev ]]; then
    python3 scripts/check.py schemas "$work"
    validate_manifests deploy/argocd monitoring
    for rule in monitoring/rules/*.yaml; do
      promtool check rules "$work/${rule##*/}"
    done
    cp scripts/s3.test.yaml "$work/"
    promtool test rules "$work/s3.test.yaml"
  fi
  sites=(eu)
  if [[ "$env" == prod ]]; then sites+=(dr us asia); fi
  for site in "${sites[@]}"; do
    echo "$env / $site"
    args=(-f "deploy/values-$env.yaml" --set "global.site=$site" --namespace monitor --kube-version "$k8s")
    helm lint deploy "${args[@]}"
    helm template monitor deploy "${args[@]}" | tee "$work/$site.yaml" |
      validate_manifests
  done
  python3 scripts/check.py "$env" "$work"
done

tofu fmt -check -recursive infra
for dir in infra/terraform infra/platform; do
  (
    cd "$dir"
    tofu init -backend=false -input=false
    tofu validate
    for env in dev prod; do
      tofu validate -var-file="envs/$env.tfvars"
    done
  )
done
