# Лабораторна робота №4: abox, доступ always-on агента до x-ray і k8s/gh MCP, AX

## Результат

| Завдання | Статус |
|---|---|
| 1. Розгорнутися в abox і пофіксити доступ alwayson до x-ray та k8s/gh MCP | ✅ x-ray: tenant + токен агента + каталог сервісів + швидкі embeddings; gh: доступ до `agent-substrate`; k8s: працює. Перевірено чатом у кластері ([транскрипт](chat-transcript.md)) |
| 2. Ознайомитися з AX і AX Studio | ✅ AX Studio на `127.0.0.1:8080`, `ax` CLI на `kind-abox` |
| 3. Запустити sample sandbox і ознайомитися з контролерами AX | ✅ [`ax/sample-task.yaml`](ax/sample-task.yaml): apply → resume → ssh у gVisor → suspend/resume ([лог](ax/lifecycle.txt)) |
| MAX: власна логіка планування («cluster report in 5 min») | — не робив |

## 1. Середовище

- [den-vasyliev/abox](https://github.com/den-vasyliev/abox/tree/feat/ax-studio), гілка `feat/ax-studio`, `make run` на macOS (Apple Silicon) у Kind поверх OrbStack: 22 GB RAM, 10 CPU.
- Кластер `abox` (Kubernetes 1.37, 1 control-plane + 2 workers): agentgateway, kagent, Agent Substrate 1.0.1, AX v0.4.0-rc.2 + AX Studio, x-ray 2.12.0 (token mode), alwayson.
- `make run` сам перемикає `current-context` на `kind-abox`; prod-контексти в `~/.kube/config` не використовувались.
- `GEMINI_API_KEY` і `GITHUB_PERSONAL_ACCESS_TOKEN` передано в `make run`, тож `seed.sh` створив секрети `alwayson-gemini` і `alwayson-github`. `OPENAI_API_KEY` немає, тому агенти kagent не відповідають. На alwayson це не впливає, він працює на Gemini.

## 2. Доступ alwayson: що було зламано і як виправлено

Стан після `make run` (лог alwayson):

```
WRN mcp server connect failed  server=xray  error="calling \"initialize\": ... Unauthorized"
INF mcp server connected       server=k8s
INF mcp server connected       server=gh
WRN x-ray is configured but not connected; ingest disabled, logging only
INF reflection needs --gemini and the x-ray pipeline; reflection off
```

Нижче проблеми в тому порядку, в якому вони проявлялися.

### 2.1 x-ray: `Unauthorized`, бо немає токена агента

x-ray працює в режимі `serve-snapshots -store=cells -require-token`, тож без токена агента жоден маршрут не відповідає. Admin-токен x-ray друкує в лог один раз, на першому старті. Через `/mcp/admin` (це «два MCP-виклики» з лаби 3) створюємо tenant і агента:

```bash
export XRAY_ADMIN_TOKEN=$(kubectl -n xray logs deploy/xray -c xray | grep -A4 'X-Ray: no working admin' | grep -oE 'xat_[A-Za-z0-9_-]+')
make alwayson-xray   # tenant_create + agent_create (+ agent_grant) -> Secret alwayson/alwayson-xray, rollout restart
```

Результат: `mcp server connected server=xray serverName=recall-mcp`, `pipeline=true`.

### 2.2 x-ray: `no maps registered`, бо порожній свіжий x-ray

alwayson зіставляє події із сервісами через `search_graph` у map `trial-triage-services`, а на свіжій інсталяції немає жодного map. Тому я зробив:
- каталог сервісів **самого abox**: [`trial-triage-services.json`](trial-triage-services.json), 22 сервіси з namespace, team, tier, `blast_radius` і залежностями (`calls`);
- реєстрацію map у кластері як `MemoryCell` з `kind: mental_map` і `data.graph` (snapshot у base64): [`register-catalog.sh`](register-catalog.sh).

```
INF map registered from a cell bytes=52660 cell=map-trial-triage-services map=trial-triage-services
```

`kind` у каталозі має бути `service` у нижньому регістрі (див. лаба 2, п. 3).

### 2.3 x-ray: embeddings за 50+ с, таймаути `remember` і пошуку

```
WRN x-ray call failed error="remember into mem.alwayson: re-embed: ... http://localhost:8090/v1/embeddings: context deadline exceeded"
```

Sidecar `ghcr.io/triageagent-dev/nomic-embed` (llama.cpp) існує лише під **amd64**. В OrbStack було `rosetta: false`, тож образ емулювався через QEMU: 4 короткі тексти рахувались **51 с**, а клієнт x-ray має таймаут 30 с.

Фікс: `orb config set rosetta true` + перезапуск OrbStack. Kind-ноди піднялися самі. Після цього ті самі 4 тексти рахуються за **0.3 с**, тобто ~150× швидше.

Snapshot каталогу будувався до цього фіксу, тому він порахований локально через Ollama (`nomic-embed-text`, та сама модель nomic v1.5) з псевдонімом `nomic`. Fingerprint (`nomic`, 256 dims, 8192 chars) збігається з аргументами сервера.

### 2.4 gh: доступ лише до `triageagent-dev`

Образ alwayson в abox (`ghcr.io/triageagent-dev/alwayson@sha256:d351…`) не має прапорця `--github-allow-owners`: дозволений owner жорстко заданий як `triageagent-dev`. Тому igi-завдання (`agent-substrate/substrate`) в abox не виконується. Фікс із лаби 2 (`--github-allow-owners`) потребує власного образу:

- [`image/Dockerfile`](image/Dockerfile): Dockerfile з `abox/alwayson/image`, зібраний з цього форку;
- `docker build --build-context alwayson=. -t alwayson-lab:<tag> labs/lab4/image && kind load docker-image alwayson-lab:<tag> --name abox`;
- [`alwayson-patch.sh`](alwayson-patch.sh): оновлює образ і аргументи Deployment. У HelmRelease `driftDetection` вимкнено, тож Flux патч не відкочує.

### 2.5 Ще чотири дефекти, знайдені по дорозі

| Симптом | Причина | Фікс |
|---|---|---|
| `open /etc/alwayson/...: permission denied`, k8s MCP `initialize: EOF` | BuildKit `COPY --chmod=0644` створює й батьківську `/etc/alwayson` з 0644 (без `x`), тож ні конфіг k8s MCP, ні промпти не прочитати | `RUN mkdir -p -m 0755 /etc/alwayson` перед `COPY` |
| `decisions failed: tls: x509: certificate signed by unknown authority` | `busybox` не має CA bundle, тож будь-який HTTPS (Gemini Decisions, GitHub) не верифікується | `COPY --from=build /etc/ssl/certs/ca-certificates.crt ...` |
| `reflection prompt: system prompt not found in x-ray memory` | промпт не засіяний; на tenant-ендпоінті `/mcp/t/alwayson` нотатки пишуться в map `mem.alwayson`, а alwayson шукає в `session` | промпти в образі + `--reflection-prompt-seed`, `--chat-prompt-seed`, `--xray-memory-map=mem.alwayson` |
| Gemini `429` / `503` | free tier: 20 req/day на модель, 250k вхідних токенів/хв; `gemini-3.8-flash` перевантажена | `--chat-model=gemini-3.5-flash`, `--reflection-model=gemini-3.5-flash-lite`, `--model-limit`, allowlist GitHub-інструментів (див. лаба 2, п. 7) |

### 2.6 Перевірка

```
INF mcp server connected server=xray serverName=recall-mcp
INF mcp server connected server=k8s  serverName=kubernetes-mcp-server
INF mcp server connected server=gh   serverName=github-mcp-server
INF event pipeline pipeline=true xrayConnected=true xrayMap=trial-triage-services
INF seeded reflection system prompt into x-ray memory
WRN decision verdict=critical ...                      (gemini-decision-1)
INF reflection pass done summary="The workspace has 38 open issues, primarily driven by persistent volume
    mount failures due to unissued credential bundles and unhealthy core pods across multiple services."
```

(38 issues — це реальні Warning-події після перезапуску Kind-нод: `FailedMount` / `Unhealthy` у substrate.)

Чат у кластері (`kubectl -n alwayson port-forward svc/alwayson 18091:8090`), [транскрипт](chat-transcript.md):

1. `k8s_pods_list_in_namespace` `{"namespace":"ate-system"}`
2. `k8s_pods_get` → образ `ghcr.io/kagent-dev/substrate/atecontroller:v1.0.1`
3. `gh_get_latest_release` `{"owner":"agent-substrate","repo":"substrate"}` → `v1.0.1`

> Поточний тег `ate-controller` (`v1.0.1`) **відповідає** останній стабільній версії релізу `agent-substrate/substrate`.

Тобто в повній інсталяції substrate `ate-controller` працює (Running) саме на тій версії, яку агент знайшов у лабі 2.

## 3. AX і AX Studio

- **AX Studio** — web UI на хості, `http://127.0.0.1:8080`. `make studio` запускає його з обгорткою `ax-abox`: Studio шукає лише кластер `ax-local`, а обгортка підставляє `abox`.
- **`ax` CLI** (`~/.ax/bin/ax --context kind-abox`): `apply`, `get/describe task`, `resume`, `suspend`, `ssh`, `delete`.
- **Task `alwayson`** — той самий агент, але як actor Agent Substrate у sandbox. Його x-ray-ключ додає egress-gateway, тож у самому task ключа немає.

Де що живе ([`ax/controllers.txt`](ax/controllers.txt)):

| Рівень | Ресурси | Через що керується |
|---|---|---|
| Kubernetes CRD (Substrate) | `WorkerPool` (`ax-pool`, `kagent-default`), `SandboxConfig` (`gvisor-default`), `CSIDriverConfig` | `kubectl` |
| API ax-server / ate-api-server (Postgres) | `Task`, `Workspace`, `Gateway`, `Model`, actors | `ax` CLI / AX Studio |

Task — **не** Kubernetes-об'єкт: `kubectl get tasks.ax.io` → `the server doesn't have a resource type`.

## 4. Sample sandbox

Офіційний [`examples/simple.yaml`](https://github.com/google/ax/blob/v0.4.0-rc.2/examples/simple.yaml) не запускається: його образ `gcr.io/ax-substrate/ate-images/ax-task-runner` приватний.

```
resuming actor default/simple-task: ... CallAteletRestore: ... GET https://gcr.io/v2/token...: DENIED: Unauthenticated request
```

[`ax/sample-task.yaml`](ax/sample-task.yaml) використовує публічний runner із release notes AX v0.4.0-rc.2 (`ghcr.io/google/ax/ax-runner@sha256:0937…`, «for `spec.profile.image`»). Команда пише лічильник у `/workspace/counter` раз на секунду.

Життєвий цикл ([`ax/lifecycle.txt`](ax/lifecycle.txt)):

```
$ ax apply -f sample-task.yaml        -> Suspended (новий task створюється призупиненим)
$ ax resume task sample-task          -> Running
$ ax ssh sample-task -- sh -c '...'
ENVIRONMENT=lab4
Linux actor 4.19.0-gvisor #1 SMP ... aarch64 GNU/Linux
[    0.000000] Starting gVisor...
counter=15
$ ax suspend task sample-task         -> Suspended
$ ax resume task sample-task          -> Running
counter: 22 before suspend -> 1 after resume
/workspace/marker (written before suspend) -> still there
```

Висновки:
- кожен task — окремий **gVisor**-sandbox (`4.19.0-gvisor`, `Starting gVisor...` у `dmesg`) на worker із `WorkerPool`;
- `suspend` / `resume` в AX **зберігає `/workspace`**, але **не стан процесу**. Runner надсилає команді `SIGTERM` і після resume запускає її знову, тому лічильник почався з 1, а `marker` лишився. Довгоживучий агент на AX має тримати стан у workspace або в зовнішній пам'яті (x-ray), а не в RAM;
- `debug: true` вмикає guest services, без них `ax ssh` відмовляє;
- **Task `alwayson` в AX показує `Running`, але сам агент у ньому не працює**: `fork/exec /entrypoint.sh: exec format error` (видно в AX Studio). Образ задачі `ghcr.io/triageagent-dev/alwayson@sha256:d351…` зібраний лише під **linux/amd64** (`make alwayson-publish` збирає з `--platform linux/amd64`), а Kind-ноди на Apple Silicon **arm64**. Deployment із тим самим образом запускається, бо звичайний контейнер на ноді виконує amd64 через емуляцію хоста. А gVisor-sandbox має власне ядро, і binfmt/Rosetta хоста туди не доходять. `Running` означає, що живий runner AX (PID 1), а не команда. Фікс — multi-arch образ у реєстрі: atelet тягне образ сам, тож `kind load` тут не допомагає;

## 5. Як відтворити

```bash
git clone -b feat/ax-studio https://github.com/den-vasyliev/abox && cd abox
orb config set rosetta true                  # OrbStack на Apple Silicon: amd64 embedder без QEMU
GEMINI_API_KEY=... GITHUB_PERSONAL_ACCESS_TOKEN=$(gh auth token) make run
XRAY_ADMIN_TOKEN=xat_... make alwayson-xray

cd <this repo>
labs/lab4/register-catalog.sh                # каталог сервісів -> mental_map cell
TAG=lab4-$(git rev-parse --short HEAD)
docker build --build-context alwayson=. -t alwayson-lab:$TAG labs/lab4/image
kind load docker-image alwayson-lab:$TAG --name abox
TAG=$TAG labs/lab4/alwayson-patch.sh

ax --context kind-abox apply -f labs/lab4/ax/sample-task.yaml
ax --context kind-abox resume task sample-task
```

## 6. Скріншоти

| | |
|---|---|
| ![studio](screenshots/01-ax-studio.png) | AX Studio, task `alwayson`: sandbox на `kind-abox`, egress allowlist (5 сайтів, решта заблокована), ключі додаються поза sandbox; помилка `exec format error` (amd64-образ в arm64 gVisor) |
| ![alwayson](screenshots/02-alwayson-abox.png) | UI alwayson в abox: граф із каталогу x-ray, issue з рішенням `gemini-decision-1` |
| ![chat-1](screenshots/03-1-chat-abox.png) | Чат (`gemini-3.5-flash`): промпт і виклик `k8s_pods_get` у процесі |
| ![chat-2](screenshots/03-2-chat-abox.png) | Відповідь: `ate-controller` на `v1.0.1` = останній стабільний реліз `agent-substrate/substrate` (`k8s_pods_list_in_namespace` → `k8s_pods_get` → `gh_get_latest_release`) |
