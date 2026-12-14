#!/usr/bin/env bash
# Homework stack: OrbStack k8s + ate-controller scenario + read-only k8s/gh MCP
# + x-ray memory (Ollama embeddings) + alwayson.
# Usage: ./scripts/run-hw.sh up|down|status|fix|break
set -euo pipefail
cd "$(dirname "$0")/.."

CTX=orbstack
KCFG="$PWD/.local/kubeconfig-orbstack"
PORT="${PORT:-8091}"
XRAY_VERSION="${XRAY_VERSION:-main}"
EMBED=http://127.0.0.1:11434
EMBED_MODEL=nomic-embed-text
MAP=trial-triage-services
mkdir -p .local
# Optional local secrets (git-ignored): GEMINI_API_KEY=...
[ -f .env ] && set -a && . ./.env && set +a

xray_up() {
  # x-ray binary (static build, no CGO needed for serve-snapshots / servicemap).
  if [ ! -x .local/bin/xray ]; then
    rm -rf .local/x-ray-src
    git clone -q --depth 1 -b "$XRAY_VERSION" https://github.com/triageagent-dev/x-ray .local/x-ray-src
    make -C .local/x-ray-src build
    mkdir -p .local/bin && cp .local/x-ray-src/bin/xray .local/bin/xray
  fi
  # Embeddings: Ollama + nomic-embed-text (x-ray truncates to 256 dims itself).
  pgrep -x ollama >/dev/null || nohup ollama serve > .local/ollama.log 2>&1 &
  sleep 2; ollama pull "$EMBED_MODEL" >/dev/null
  # Service catalog map from hw/trial-triage-services.json.
  .local/bin/xray graph servicemap -in "hw/$MAP.json" -label "$MAP" -snapshot-dir .local/xray-maps \
    -embedding-endpoint "$EMBED" -embedding-model "$EMBED_MODEL" \
    -summary "Kubernetes service catalog of the local OrbStack trial cluster: Agent Substrate (ate-system), dev tools, cluster DNS. Owners, tiers, blast radius, dependencies."
  # x-ray MCP on loopback; notes (map "session") persisted in SQLite.
  pgrep -f 'xray graph serve-snapshots' >/dev/null || \
    nohup .local/bin/xray graph serve-snapshots -snapshot-dir .local/xray-maps -writable \
      -store-path .local/xray.db -memory-map session -addr 127.0.0.1:8084 \
      -embedding-endpoint "$EMBED" -embedding-model "$EMBED_MODEL" > .local/xray.log 2>&1 &
  sleep 3; curl -sf 127.0.0.1:8084/healthz >/dev/null && echo "x-ray: ok"
}

up() {
  : "${GEMINI_API_KEY:?export GEMINI_API_KEY first (https://aistudio.google.com/apikey)}"

  # Dedicated kubeconfig with ONLY the local OrbStack context (no prod contexts leak to the agent).
  kubectl config view --minify --flatten --context "$CTX" > "$KCFG"; chmod 600 "$KCFG"
  kubectl --kubeconfig "$KCFG" apply -f hw/ate-controller.yaml

  # k8s MCP: read-only, loopback only.
  cat > .local/k8s-mcp.toml <<EOF
port = "8085"
bind_address = "127.0.0.1"
read_only = true
cluster_provider_strategy = "disabled"
kubeconfig = "$KCFG"
EOF
  pgrep -f kubernetes-mcp-server >/dev/null || \
    nohup npx -y kubernetes-mcp-server@latest --config .local/k8s-mcp.toml > .local/k8s-mcp.log 2>&1 &
  sleep 5

  xray_up

  # GitHub MCP token comes from gh CLI, never written to disk.
  export GITHUB_PERSONAL_ACCESS_TOKEN="$(gh auth token)"

  make build
  pkill -f 'bin/alwayson' || true; sleep 1
  nohup ./bin/alwayson \
    --kubeconfig "$KCFG" --context "$CTX" \
    --gemini --mcp-listen "127.0.0.1:$PORT" \
    --mcp-server=xray=http://127.0.0.1:8084/mcp --xray-map="$MAP" \
    --reflection-prompt-seed=docs/reflection-system-prompt.md \
    --chat-prompt-seed=docs/chat-system-prompt.md \
    --mcp-server=k8s=http://127.0.0.1:8085/mcp \
    --mcp-server='github=cmd:docker run -i --rm -e GITHUB_PERSONAL_ACCESS_TOKEN ghcr.io/github/github-mcp-server stdio --read-only' \
    --github-allow-owners=triageagent-dev,agent-substrate \
    --mcp-allow-tools='github=list_releases,get_latest_release,get_release_by_tag,list_tags,get_tag,get_file_contents,search_code,search_repositories,list_commits' \
    --chat-model="${CHAT_MODEL:-gemini-3.5-flash}" \
    --model-limit='gemini-3.5-flash=rpm:30,tpm:1000000,tph:5000000,tpd:20000000' \
    --model-limit='gemini-3.5-flash-lite=rpm:30,tpm:1000000,tph:5000000,tpd:20000000' \
    --reflection-timeout=10m --reflection-call-timeout=3m --reflection-model="${REFLECTION_MODEL:-gemini-3.5-flash-lite}" \
    --log-format console --log-level debug > .local/alwayson.log 2>&1 &
  sleep 3
  echo "UI: http://localhost:$PORT/   logs: tail -f .local/alwayson.log"
}

down() {
  pkill -f 'bin/alwayson' || true
  pkill -f kubernetes-mcp-server || true
  pkill -f 'xray graph serve-snapshots' || true
  kubectl --kubeconfig "$KCFG" delete -f hw/ate-controller.yaml --ignore-not-found || true
}

IMG=ghcr.io/agent-substrate/substrate/atecontroller

# Apply the tag the agent found (v1.0.1) / put the broken one back (v0.4.1).
fix()   { kubectl --kubeconfig "$KCFG" -n ate-system set image deploy/ate-controller ate-controller="$IMG:${TAG:-v1.0.1}"; sleep 20; status; }
break_() { kubectl --kubeconfig "$KCFG" apply -f hw/ate-controller.yaml; sleep 10; status; }

status() {
  kubectl --kubeconfig "$KCFG" -n ate-system get pods || true
  pgrep -fl 'bin/alwayson|kubernetes-mcp-server|xray graph|ollama serve' || echo "nothing running"
}

case "${1:-status}" in break) break_ ;; *) "${1:-status}" ;; esac
