#!/usr/bin/env bash
# The official release contains all three charts. No cluster credentials needed.
set -euo pipefail
cd "$(dirname "$0")/../infra/platform"
version=1.28.3
file="istio-$version-osx-arm64.tar.gz"
mkdir -p .charts
cd .charts
if [[ ! -f "$file" ]]; then
  curl -fsSL --retry 3 "https://github.com/istio/istio/releases/download/$version/$file" -o "$file.part"
  mv "$file.part" "$file"
fi
echo "748da8498069348065611a7b38132e3f43cd4851b8b8f35c59531f38de944410  $file" | shasum -a 256 -c -
tar -xzf "$file" "istio-$version/manifests/charts"
