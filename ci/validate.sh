#!/usr/bin/env bash
# validate.sh - check every manifest in this repo before it reaches main. Read-only: it never talks to a cluster.
#
# Usage (from anywhere):   bash ci/validate.sh
# Needs on PATH:           kubeconform, kube-linter, python3 with PyYAML, and kustomize or kubectl.
#                          Network access (schemas, upstream manifests).
# The pull-request workflow (.github/workflows/validate.yaml) runs exactly this script.
#
# What it does:
#   1. Builds every directory that has a kustomization.yaml, kustomization.yml or Kustomization file
#      (apps/*/overlays/*, apps/*/base, infra/*).
#   2. Checks each build, and the plain manifests in bootstrap/ and clusters/, against the Kubernetes
#      schemas with kubeconform (strict: unknown fields are errors). Custom resources are checked against
#      the community CRD catalog.
#   3. Runs kube-linter on each app overlay (resource limits, non-root, probes...; see .kube-linter.yaml),
#      and checks that no "set-by-overlay" placeholder from the base is left in the built overlay.
#   4. Reads every Application in bootstrap/ and clusters/ (ci/application-paths.py, a YAML parser) and checks
#      that the directory it deploys from exists and went through 1-3; an app must deploy from an overlay,
#      and that overlay must render into the namespace the Application deploys to.
#
# Not checked: CustomResourceDefinition objects inside upstream manifests (kubeconform has no schema for
# them), and anything only the cluster knows, such as whether an image tag exists.
#
# Output: one "ok" or "FAIL" line per step ("retry" lines when a schema download failed and is tried again); last line "VALIDATE: OK" (exit 0) or "VALIDATE: FAIL" (exit 1).
set -uo pipefail

K8S_VERSION=1.36.8   # Kubernetes schema version the manifests are checked against
# Schemas for custom resources come from one fixed commit of datreeio/CRDs-catalog, so a change in that
# repo cannot change the result here. To update: put a newer commit id here and run this script.
CRD_CATALOG_REF=b2fda0af6c83ddb67f0f3190d0170c5daac622e6   # 2026-12-27
CRD_CATALOG="https://raw.githubusercontent.com/datreeio/CRDs-catalog/$CRD_CATALOG_REF/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json"

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
failed=0

# Downloaded schemas are kept in this directory and reused. Set KUBECONFORM_CACHE to keep them between
# runs (the workflow does); without it they are reused within one run only.
cache=${KUBECONFORM_CACHE:-$tmp/schema-cache}
mkdir -p "$cache" || { echo "cannot create schema cache: $cache"; echo "VALIDATE: FAIL"; exit 1; }

for tool in kubeconform kube-linter python3; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool"; echo "VALIDATE: FAIL"; exit 1; }
done
python3 -c 'import yaml' 2>/dev/null || { echo "missing tool: PyYAML for python3"; echo "VALIDATE: FAIL"; exit 1; }
if command -v kustomize >/dev/null; then
  build() { kustomize build "$1"; }
elif command -v kubectl >/dev/null; then
  build() { kubectl kustomize "$1"; }
else
  echo "missing tool: kustomize or kubectl"; echo "VALIDATE: FAIL"; exit 1
fi

conform() {   # conform <label> <file or directory>...
  # A failed schema download is retried twice, 5 s apart: the cache does not make the check offline
  # (a custom resource is first looked up in the default location, and that miss is not cached).
  local label=$1 try; shift
  for try in 1 2 3; do
    if out=$(kubeconform -strict -summary -kubernetes-version "$K8S_VERSION" -skip CustomResourceDefinition \
        -cache "$cache" -schema-location default -schema-location "$CRD_CATALOG" "$@" 2>&1); then
      echo "ok    schema  $label  ($(printf '%s\n' "$out" | tail -n 1))"
      return
    fi
    case $out in
      *'failed downloading schema'*) if [ "$try" -lt 3 ]; then echo "retry schema  $label  (schema download failed, attempt $try of 3)"; sleep 5; fi ;;
      *) break ;;
    esac
  done
  echo "FAIL  schema  $label"; printf '%s\n' "$out" | sed 's/^/        /'; failed=1
}

# The list of directories to build. Collected into a file first, so a failing find is noticed
# instead of silently giving an empty list.
# kustomize accepts three file names; all three count, so a directory named differently is not skipped.
if ! find "$root/apps" "$root/infra" \( -name kustomization.yaml -o -name kustomization.yml -o -name Kustomization \) \
    >"$tmp/list.raw" 2>"$tmp/err"; then
  echo "FAIL  list    could not list the kustomizations"; sed 's/^/        /' "$tmp/err"; echo "VALIDATE: FAIL"; exit 1
fi
sort "$tmp/list.raw" >"$tmp/list"
: >"$tmp/built"

while IFS= read -r kfile; do
  dir=$(dirname "$kfile"); label=${dir#"$root"/}; built="$tmp/${label//\//_}.yaml"
  if ! build "$dir" >"$built" 2>"$tmp/err"; then
    echo "FAIL  build   $label"; sed 's/^/        /' "$tmp/err"; failed=1; continue
  fi
  echo "ok    build   $label"; echo "$label" >>"$tmp/built"
  conform "$label" "$built"
  case $label in
    apps/*/overlays/*)
      if out=$(kube-linter lint --config "$root/.kube-linter.yaml" "$built" 2>&1); then
        echo "ok    lint    $label"
      else
        echo "FAIL  lint    $label"; printf '%s\n' "$out" | sed 's/^/        /'; failed=1
      fi
      # A patch whose target matches nothing is skipped by kustomize without an error, so a typo in an
      # overlay would ship the base's placeholder values. No placeholder may survive in a built overlay.
      if grep -n 'set-by-overlay' "$built" >"$tmp/err"; then
        echo "FAIL  filled  $label still holds a placeholder from the base"; sed 's/^/        /' "$tmp/err"; failed=1
      else
        echo "ok    filled  $label"
      fi ;;
  esac
done <"$tmp/list"

conform "bootstrap/ clusters/" "$root/bootstrap" "$root/clusters"

# Every directory an Argo CD Application deploys from must exist here and must have gone through the
# steps above. Otherwise a deleted or renamed overlay would drop out of the checks while Argo CD still
# points at it. An app (anything under apps/) must deploy from an overlay: only overlays are linted,
# and a base has no image tag and no real hostname.
if ! python3 "$root/ci/application-paths.py" "$root" >"$tmp/paths" 2>"$tmp/err"; then
  echo "FAIL  paths   could not read the Application paths"; sed 's/^/        /' "$tmp/err"; failed=1
fi
while IFS=$'\t' read -r path app ns; do
  if [ ! -d "$root/$path" ]; then
    echo "FAIL  paths   $app: $path does not exist"; failed=1
  elif [ "${path#apps/}" != "$path" ]; then
    case $path in
      apps/*/overlays/*)
        if ! grep -qxF "$path" "$tmp/built"; then
          echo "FAIL  paths   $app: $path was not built"; failed=1
        else
          # The overlay must render into the namespace this Application deploys to: a dev Application
          # copied from prod with the path left unchanged would otherwise manage prod's resources.
          rendered=$(python3 -c 'import sys, yaml
print(" ".join(sorted({str((d.get("metadata") or {}).get("namespace")) for d in yaml.safe_load_all(open(sys.argv[1])) if d})))' \
            "$tmp/${path//\//_}.yaml" 2>"$tmp/err") || rendered="unreadable"
          if [ "$rendered" = "$ns" ]; then echo "ok    paths   $app: $path -> namespace $ns"
          else echo "FAIL  paths   $app deploys to namespace $ns, but $path renders namespace(s): ${rendered:-none}"; failed=1; fi
        fi ;;
      *) echo "FAIL  paths   $app: $path is not an overlay (apps/<name>/overlays/<env>)"; failed=1 ;;
    esac
  elif [ -f "$root/$path/kustomization.yaml" ] || [ -f "$root/$path/kustomization.yml" ] || [ -f "$root/$path/Kustomization" ]; then
    if grep -qxF "$path" "$tmp/built"; then echo "ok    paths   $app: $path"
    else echo "FAIL  paths   $app: $path was not built"; failed=1; fi
  elif [ "${path#clusters/}" != "$path" ] || [ "${path#bootstrap/}" != "$path" ] || [ "$path" = clusters ] || [ "$path" = bootstrap ]; then
    echo "ok    paths   $app: $path (plain manifests, schema-checked above)"
  else
    echo "FAIL  paths   $app: $path has no kustomization.yaml and is outside bootstrap/ and clusters/"; failed=1
  fi
done <"$tmp/paths"

if [ "$failed" -eq 0 ]; then echo "VALIDATE: OK"; else echo "VALIDATE: FAIL"; exit 1; fi
