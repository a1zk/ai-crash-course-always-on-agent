#!/usr/bin/env bash
# Homework stack: OrbStack k8s + ate-controller scenario + read-only k8s/gh MCP + alwayson.
# Usage: ./scripts/run-hw.sh up|down|status
set -euo pipefail
cd "$(dirname "$0")/.."

CTX=orbstack
KCFG="$PWD/.local/kubeconfig-orbstack"
PORT="${PORT:-8091}"
mkdir -p .local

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

  # GitHub MCP token comes from gh CLI, never written to disk.
  export GITHUB_PERSONAL_ACCESS_TOKEN="$(gh auth token)"

  make build
  nohup ./bin/alwayson \
    --kubeconfig "$KCFG" --context "$CTX" \
    --gemini --mcp-listen "127.0.0.1:$PORT" \
    --mcp-server=k8s=http://127.0.0.1:8085/mcp \
    --mcp-server='github=cmd:docker run -i --rm -e GITHUB_PERSONAL_ACCESS_TOKEN ghcr.io/github/github-mcp-server stdio --read-only' \
    --github-allow-owners=triageagent-dev,agent-substrate \
    --log-format console --log-level debug > .local/alwayson.log 2>&1 &
  sleep 3
  echo "UI: http://localhost:$PORT/   logs: tail -f .local/alwayson.log"
}

down() {
  pkill -f 'bin/alwayson' || true
  pkill -f kubernetes-mcp-server || true
  kubectl --kubeconfig "$KCFG" delete -f hw/ate-controller.yaml --ignore-not-found || true
}

status() {
  kubectl --kubeconfig "$KCFG" -n ate-system get pods || true
  pgrep -fl 'bin/alwayson|kubernetes-mcp-server' || echo "nothing running"
}

"${1:-status}"
