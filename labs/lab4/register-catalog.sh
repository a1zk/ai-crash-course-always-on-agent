#!/usr/bin/env bash
# Build the abox service catalog (trial-triage-services) and register it in the
# in-cluster x-ray as a mental_map MemoryCell (inline data.graph).
#
# Embeddings: the in-cluster embedder sidecar (nomic-embed, amd64 only) runs
# under emulation on Apple Silicon and is too slow for a batch (4 texts ~50 s),
# so the snapshot is embedded locally with Ollama's nomic-embed-text (the same
# nomic v1.5 model) aliased as "nomic". The fingerprint (model nomic, 256 dims,
# 8192 chars) matches the server's args, so x-ray accepts the map.
set -euo pipefail
cd "$(dirname "$0")"
CTX="${CTX:-kind-abox}"
XRAY="${XRAY:-/tmp/xray-2.12/bin/xray}"   # x-ray v2.12.0, same as the cluster
LABEL=trial-triage-services
OUT=../../.local/abox-maps

pgrep -x ollama >/dev/null || (nohup ollama serve >/dev/null 2>&1 &) ; sleep 2
ollama pull nomic-embed-text >/dev/null && ollama cp nomic-embed-text nomic >/dev/null

"$XRAY" graph servicemap -in "$LABEL.json" -label "$LABEL" -snapshot-dir "$OUT" \
  -embedding-endpoint http://127.0.0.1:11434 -embedding-model nomic \
  -embedding-dims 256 -embedding-max-input-chars 8192 \
  -summary "Kubernetes service catalog of the abox cluster: Agent Substrate (ate-system), kagent, AX, agentgateway, x-ray, alwayson. Owners, tiers, blast radius, dependencies."

now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
b64="$(base64 < "$OUT/$LABEL.graph.gob.gz" | tr -d '\n')"
kubectl --context "$CTX" apply -f - <<EOF
apiVersion: xray.triageagent.dev/v1
kind: MemoryCell
metadata:
  name: map-$LABEL
  namespace: xray
spec:
  id: map-$LABEL
  kind: mental_map
  subject: $LABEL
  title: $LABEL
  content: "Service catalog of the abox cluster for alwayson (namespace, team, tier, blast_radius, calls)."
  confidence: "1"
  status: active
  createdAt: "$now"
  updatedAt: "$now"
  data:
    graph:
      mime: application/gzip
      bytes: $b64
EOF
echo "registered; x-ray reads mental_map cells every 30s"
