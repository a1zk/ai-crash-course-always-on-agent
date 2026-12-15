#!/usr/bin/env bash
# Lab 5: run abox's temporal demo (branch feat/temporal-demo, alwayson 0.14.5)
# on Gemini instead of Claude. Run inside the codespace after `make run`.
#
# The demo's model is claude-haiku-5-5, reached by Workload Identity Federation
# with the lecturer's Anthropic organisation (scripts/seed.sh: ids.env), which we
# do not have. Without ids.env the ConfigMap alwayson-anthropic is never made and
# the leader pod is stuck in CreateContainerConfigError.
set -euo pipefail
export PATH="$HOME/.ax/bin:$PATH"
LITE=gemini-3.5-flash-lite CHAT=gemini-3.5-flash

# 1. Empty Anthropic ids: the pod reads them with envFrom; unused with Gemini.
kubectl -n alwayson create configmap alwayson-anthropic \
  --from-literal=ANTHROPIC_RULE= --from-literal=ANTHROPIC_ORG= \
  --from-literal=ANTHROPIC_ACCOUNT= --from-literal=ANTHROPIC_WORKSPACE= \
  --dry-run=client -o yaml | kubectl apply -f -

# 2. Leader: spots, reflection and chat on models with free-tier quota left.
args=$(kubectl -n alwayson get deploy alwayson -o json | jq -c --arg lite "$LITE" --arg chat "$CHAT" '
  [.spec.template.spec.containers[0].args[] | select(test("^--(agent-model|reflection-model|chat-model|model-limit)=")|not)]
  + ["--agent-model=\($lite)", "--reflection-model=\($lite)", "--chat-model=\($chat)",
     "--model-limit=\($chat)=rpm:30,tpm:1000000,tph:5000000,tpd:20000000",
     "--model-limit=\($lite)=rpm:30,tpm:1000000,tph:5000000,tpd:20000000"]')
kubectl -n alwayson patch deploy alwayson --type=json \
  -p "[{\"op\":\"replace\",\"path\":\"/spec/template/spec/containers/0/args\",\"value\":$args}]"

# 3. Spot template: Gemini, with a placeholder key the egress gateway replaces.
kubectl -n alwayson get cm alwayson-agent-task -o jsonpath='{.data.task\.yaml}' > /tmp/task.yaml
python3 - "$LITE" <<'PY'
import re, sys
s = open("/tmp/task.yaml").read()
s = re.sub(r"- --agent-model=\S+", f"- --agent-model={sys.argv[1]}\n  - --gemini\n  - --gemini-auth=apikey", s, count=1)
if "GEMINI_API_KEY" not in s:
    s = s.replace("- {name: MCP_XRAY_TOKEN, value: replaced-by-egress}",
                  "- {name: MCP_XRAY_TOKEN, value: replaced-by-egress}\n  - {name: GEMINI_API_KEY, value: replaced-by-egress}")
open("/tmp/task.yaml", "w").write(s)
PY
kubectl -n alwayson create configmap alwayson-agent-task --from-file=task.yaml=/tmp/task.yaml \
  --dry-run=client -o yaml | kubectl apply -f -

# 4. Spots' egress gateway: add Gemini (the key from ax-system/alwayson-gemini,
#    labelled ax.io/credential=true, is added outside the sandbox).
ax get gateway alwayson-agent -o yaml | python3 -c '
import re, sys
s = sys.stdin.read()
s = re.sub(r"\n    (createTime|uid|updateTime):.*", "", s)
if "generativelanguage.googleapis.com" not in s:
    s = s.rstrip("\n") + """
        - https:
            hostnames:
                - generativelanguage.googleapis.com
            effects:
                replaceHeaders:
                    - header: x-goog-api-key
                      credentialUri: ate-secret://k8s.io/default/ax-system/alwayson-gemini/GEMINI_API_KEY
"""
print(s)' > /tmp/gw.yaml
ax apply -f /tmp/gw.yaml
kubectl -n alwayson rollout status deploy/alwayson --timeout=3m
