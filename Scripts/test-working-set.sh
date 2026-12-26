#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scratch="$(mktemp -d "${TMPDIR:-/tmp}/mochimount-bench.XXXXXXXX")"
trap 'rm -rf "$scratch"' EXIT
export CFFIXED_USER_HOME="$scratch"
swiftc -parse-as-library -O \
  Sources/KCloudPlus/{MochiLanguage,DAVSharedTypes,DAVFiles,DAVProbe,Pan123WebDAV,CacheDiskUsage,NativeRetentionStore,UploadEvidence}.swift \
  NativeProvider/{ProviderItem,ProviderLocalMetadata,NativeProviderIndex,ProviderPages,ProviderLastUse,SystemSetPage,ProviderCacheDisk}.swift \
  Tests/NativeProvider/WorkingSetPerformance.swift -o "$scratch/working-set"
"$scratch/working-set"
