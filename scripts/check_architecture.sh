#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if grep -rnE --include='*.swift' '[Pp]rovider[[:space:]]*(==|!=)[[:space:]]*\.[a-zA-Z]|^import (ProviderCodex|ProviderClaude|ProviderAntigravity|QuotaInfrastructure)' Sources/QuotaUI Sources/QuotaFeatures; then
  echo 'Resolve provider behavior through capabilities and dependency injection.' >&2
  exit 1
fi
if grep -rnE --include='*.swift' 'static (let|var) shared[[:space:]:=]' Sources | grep -v '/DiagnosticLogger.swift:'; then
  echo 'Inject services from AppContainer.' >&2
  exit 1
fi
