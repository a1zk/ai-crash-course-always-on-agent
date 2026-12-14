#!/usr/bin/env bash
# Lab 4: fix alwayson in abox. Image from this fork (has --github-allow-owners),
# models with free-tier quota, seed prompts, a GitHub tool allowlist.
# The HelmRelease has driftDetection off, so Flux leaves the patched Deployment
# alone until the chart itself is upgraded.
set -euo pipefail
CTX="${CTX:-kind-abox}"
TAG="${TAG:?TAG=lab4-<sha> (the image loaded with kind load)}"
args=$(cat <<JSON
["--log-format=json","--gemini","--gemini-auth=apikey","--workspace=abox","--mcp-listen=:8090",
 "--mcp-server=xray=http://xray.xray.svc.cluster.local/mcp/t/alwayson",
 "--mcp-server=k8s=cmd:kubernetes-mcp-server --config /etc/alwayson/k8s-mcp.toml",
 "--mcp-server=gh=cmd:github-mcp-server stdio --read-only",
 "--xray-map=trial-triage-services",
 "--xray-memory-map=mem.alwayson",
 "--github-allow-owners=triageagent-dev,agent-substrate,kagent-dev",
 "--mcp-allow-tools=gh=list_releases,get_latest_release,get_release_by_tag,list_tags,get_tag,get_file_contents,search_code,search_repositories,list_commits",
 "--reflection-prompt-seed=/etc/alwayson/reflection-system-prompt.md",
 "--chat-prompt-seed=/etc/alwayson/chat-system-prompt.md",
 "--chat-model=gemini-3.5-flash","--reflection-model=gemini-3.5-flash-lite",
 "--reflection-timeout=10m","--reflection-call-timeout=3m",
 "--model-limit=gemini-3.5-flash=rpm:30,tpm:1000000,tph:5000000,tpd:20000000",
 "--model-limit=gemini-3.5-flash-lite=rpm:30,tpm:1000000,tph:5000000,tpd:20000000"]
JSON
)
kubectl --context "$CTX" -n alwayson patch deploy alwayson --type=json -p "[
 {\"op\":\"replace\",\"path\":\"/spec/template/spec/containers/0/image\",\"value\":\"alwayson-lab:$TAG\"},
 {\"op\":\"replace\",\"path\":\"/spec/template/spec/containers/0/imagePullPolicy\",\"value\":\"Never\"},
 {\"op\":\"replace\",\"path\":\"/spec/template/spec/containers/0/args\",\"value\":$args}]"
kubectl --context "$CTX" -n alwayson rollout status deploy/alwayson --timeout=3m
