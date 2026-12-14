# Лабораторна робота №2: always-on агент + k8s/gh MCP + пошук версії `atecontroller`

## Результат

| | |
|---|---|
| Проблема | `ate-system/ate-controller` у стані `ErrImagePull` / `ImagePullBackOff`: образ `ghcr.io/agent-substrate/substrate/atecontroller:v0.4.1` не існує (`manifest unknown`) |
| Коректна версія | **`ghcr.io/agent-substrate/substrate/atecontroller:v1.0.1`**: останній стабільний реліз (`Latest`) у `agent-substrate/substrate` |
| Хто знайшов | агент alwayson через read-only k8s MCP + GitHub MCP ([транскрипт](chat-transcript.md)) |
| Перевірено | вручну в GHCR (`docker manifest inspect`) і застосуванням у кластері: образ завантажився, лог `atecontroller starting version=v1.0.1` |

## 1. Середовище

| Компонент | Що використано |
|---|---|
| Kubernetes | OrbStack Kubernetes (локальний, контекст `orbstack`) |
| Агент | [alwayson](https://github.com/triageagent-dev/alwayson), запущений з готового репо (код у корені цього репозиторію) |
| LLM | Gemini (`GEMINI_API_KEY`), чат: `gemini-3-flash-preview` |
| k8s MCP | [`kubernetes-mcp-server`](https://github.com/containers/kubernetes-mcp-server), `read_only = true`, `127.0.0.1:8085` |
| GitHub MCP | [`github-mcp-server`](https://github.com/github/github-mcp-server) `stdio --read-only` у Docker (OrbStack), токен з `gh auth token` |
| Пам'ять | [x-ray](https://github.com/triageagent-dev/x-ray) `graph serve-snapshots`, `127.0.0.1:8084`, нотатки (map `session`) у SQLite |
| Embeddings | Ollama + `nomic-embed-text` (x-ray сам обрізає до 256 dims) |
| Каталог сервісів | [`hw/trial-triage-services.json`](../../hw/trial-triage-services.json) → map `trial-triage-services` (`xray graph servicemap`) |

Безпека:
- агент і k8s MCP отримують **окремий kubeconfig лише з контекстом `orbstack`**, а не `~/.kube/config` з робочими кластерами;
- обидва MCP працюють у режимі read-only, усі порти слухають тільки `127.0.0.1`;
- жодних ключів у репозиторії: `GEMINI_API_KEY` береться з env, GitHub-токен з `gh auth token`, `.local/` у `.gitignore`.

## 2. Сценарій збою

[`hw/ate-controller.yaml`](../../hw/ate-controller.yaml): спрощений `ate-controller` з [`agent-substrate/substrate/manifests/ate-install`](https://github.com/agent-substrate/substrate/tree/main/manifests/ate-install) з тегом із завдання, `v0.4.1`.

```
$ kubectl -n ate-system get pods
ate-controller-65678f5ddf-llzzn   0/1   ImagePullBackOff
$ kubectl -n ate-system get events --field-selector type=Warning
Failed to pull image "ghcr.io/agent-substrate/substrate/atecontroller:v0.4.1": ... manifest unknown
```

## 3. x-ray: каталог сервісів і пам'ять агента

Каталог [`hw/trial-triage-services.json`](../../hw/trial-triage-services.json) описує компоненти substrate (`ate-controller`, `ate-api-server`, `atelet`, `ate-idp-server`) і те, що реально запущено в кластері (`ls-localstack`, `kube-dns`). Для кожного вказано namespace, team, tier, `blast_radius` і залежності.

```bash
xray graph servicemap -in hw/trial-triage-services.json -label trial-triage-services \
  -snapshot-dir .local/xray-maps -embedding-endpoint http://127.0.0.1:11434 -embedding-model nomic-embed-text
xray graph serve-snapshots -snapshot-dir .local/xray-maps -writable -store-path .local/xray.db \
  -memory-map session -addr 127.0.0.1:8084 -embedding-endpoint http://127.0.0.1:11434 -embedding-model nomic-embed-text
```

**Граблі:** фільтр `kind` у `search_graph` чутливий до регістру. alwayson шукає `kind=service`, тож у каталозі має бути `"kind": "service"`. З `"Service"` x-ray відповідає `this map holds no service node (it has Service=6)`, і alwayson відкидає події як шум (`service not found, dropping as noise`). Після перезбирання snapshot x-ray треба перезапустити, бо він тримає стару версію в пам'яті.

Результат пайплайну (подія → сервіс → issue → пам'ять):

```
INF issue remembered blast=0.75 issue.id=iss-1 new=true service=ate-controller severity=critical
WRN critical issue announce=true issue.id=iss-1 reason=BackOff service=ate-controller

$ recall {"query":"ate-controller"}      # x-ray MCP
issue iss-2 | Issue iss-2 for service ate-controller reason Failed on Pod ate-system/ate-controller-65678f5ddf-llzzn.
issue iss-1 | Issue iss-1 for service ate-controller reason BackOff on Pod ate-system/ate-controller-5b8d74b47b-zpt5t.
```

## 3.1. Зміна в коді агента: `--github-allow-owners`

В alwayson MCP-gateway дозволяв GitHub-виклики лише для організації `triageagent-dev` (`cmd/alwayson/main.go`, `AllowOwners: []string{"triageagent-dev"}`). Тому будь-який запит до `agent-substrate/substrate` агент відхиляв (`github owner "agent-substrate" is not allowed`) і не міг завершити завдання.

Фікс:
- новий прапорець `--github-allow-owners` (через кому, `*` = без обмежень). За замовчуванням `triageagent-dev`, тож стара поведінка не змінилась ([`internal/config/config.go`](../../internal/config/config.go), [`cmd/alwayson/main.go`](../../cmd/alwayson/main.go));
- тест [`internal/config/github_owners_test.go`](../../internal/config/github_owners_test.go);
- документація: [`docs/flags.md`](../../docs/flags.md).

Запуск: `--github-allow-owners=triageagent-dev,agent-substrate`.

## 4. Запуск

```bash
export GEMINI_API_KEY=...            # https://aistudio.google.com/apikey
gh auth login                        # токен для GitHub MCP
brew install ollama                  # embeddings для x-ray
./scripts/run-hw.sh up               # kubeconfig, сценарій, k8s MCP, x-ray, build, alwayson
open http://localhost:8091/          # UI + чат
./scripts/run-hw.sh fix               # поставити тег, знайдений агентом (v1.0.1)
./scripts/run-hw.sh break             # повернути зламаний v0.4.1
./scripts/run-hw.sh status | down
```

Що робить [`scripts/run-hw.sh`](../../scripts/run-hw.sh), по суті:

```bash
./bin/alwayson --kubeconfig .local/kubeconfig-orbstack --context orbstack \
  --gemini --mcp-listen 127.0.0.1:8091 \
  --mcp-server=xray=http://127.0.0.1:8084/mcp --xray-map=trial-triage-services \
  --reflection-prompt-seed=docs/reflection-system-prompt.md --chat-prompt-seed=docs/chat-system-prompt.md \
  --mcp-server=k8s=http://127.0.0.1:8085/mcp \
  --mcp-server='github=cmd:docker run -i --rm -e GITHUB_PERSONAL_ACCESS_TOKEN ghcr.io/github/github-mcp-server stdio --read-only' \
  --github-allow-owners=triageagent-dev,agent-substrate
```

Лог старту:

```
INF mcp server connected server=k8s    serverName=kubernetes-mcp-server tools=["api_resources_list","events_list",...]
INF mcp server connected server=github serverName=github-mcp-server     tools=["get_commit","get_file_contents",...]
INF web UI enabled chat=true chat_model=gemini-3-flash-preview
WRN Failed to pull image "ghcr.io/agent-substrate/substrate/atecontroller:v0.4.1": ... manifest unknown
```

## 5. Хід агента (траєкторія)

Повний транскрипт: [chat-transcript.md](chat-transcript.md) (сирий SSE: [chat-transcript.sse](chat-transcript.sse)).

1. `k8s_pods_list_in_namespace` (`ate-system`): под не Ready
2. `k8s_pods_get`: образ `...atecontroller:v0.4.1`, `ErrImagePull`
3. `k8s_events_list`: `manifest unknown`
4. `github_list_releases` (`agent-substrate/substrate`): `Latest` = `v1.0.1`
5. `github_list_tags`: тегу `v0.4.1` немає

Висновок агента: замінити на `ghcr.io/agent-substrate/substrate/atecontroller:v1.0.1`.

## 6. Ручна перевірка

```
$ for t in v0.4.1 v0.4.0 v1.0.1; do docker manifest inspect ghcr.io/agent-substrate/substrate/atecontroller:$t; done
v0.4.1   NOT FOUND
v0.4.0   NOT FOUND     # git-тег є, але образу в GHCR немає!
v1.0.1   EXISTS

$ gh release list -R agent-substrate/substrate
v1.1.0-rc.3  Pre-release
v1.1.0-rc.2  Pre-release
v1.1.0-rc.1  Pre-release
v1.0.1       Latest
v1.0.0
```

Висновок: існування git-тегу **не гарантує** наявності образу. `v0.4.0` є в тегах, але в GHCR його немає. Тому `v1.0.1` (Latest, не RC) перевірено ще й у реєстрі.

Застосування фіксу:

```
$ kubectl -n ate-system set image deploy/ate-controller ate-controller=ghcr.io/agent-substrate/substrate/atecontroller:v1.0.1
Normal  Pulled  Successfully pulled image "ghcr.io/agent-substrate/substrate/atecontroller:v1.0.1"
{"level":"INFO","msg":"atecontroller starting","version":"v1.0.1"}
{"level":"ERROR","msg":"invalid flag","err":"--dns-egress-policy is required"}
```

У сценарії стоїть `strategy: Recreate`. Інакше старий ReplicaSet лишався б поруч із новим, бо жоден под не стає Ready, і в кластері висіли б одночасно `ImagePullBackOff` (`v0.4.1`) і `Error` (`v1.0.1`).

Проблему з образом вирішено. Подальший `CrashLoopBackOff` очікуваний: у спрощеному маніфесті немає конфігурації повної інсталяції substrate (`--dns-egress-policy`, CRD тощо). Повну інсталяцію розгортаємо в лабі 4 (abox).

## 7. Reflection: 504/503 і як виправлено

Симптом у UI: `orbstack: 3 critical open — no summary · last error: reflection model gemini-3.8-flash: Error 504 ... DEADLINE_EXCEEDED`.

Розбір логів (`component=reflection`):
- один хід моделі тривав 30–73 с при промпті ~23 тис. токенів. Більша частина промпту — це схеми інструментів: GitHub MCP давав 27 інструментів;
- модель сама досліджувала кластер (`k8s_pods_log`, `k8s_resources_get`, ...) і робила багато ходів, тож 5-хвилинний бюджет проходу (`--reflection-timeout`) вичерпувався;
- після цього `gemini-3.8-flash` через перевантаження на боці Google почав відповідати `503 high demand` (а часом й зовсім не відповідав >60 с).

Виправлення (усе прапорцями в [`scripts/run-hw.sh`](../../scripts/run-hw.sh)):

| Прапорець | Навіщо |
|---|---|
| `--mcp-allow-tools='github=list_releases,get_latest_release,get_release_by_tag,list_tags,get_tag,get_file_contents,search_code,search_repositories,list_commits'` | 27 → 9 GitHub-інструментів, промпт ~23k → ~15k токенів (заразом і менше прав у моделі) |
| `--reflection-timeout=10m --reflection-call-timeout=3m` | більше часу на прохід, в якому модель робить багато ходів |
| `--reflection-model=gemini-3.5-flash-lite` (змінна `REFLECTION_MODEL`) | швидка модель (хід <1–4 с замість 30–70 с), яка не перевантажена |
| `--chat-model=gemini-3.5-flash` (змінна `CHAT_MODEL`) | на безкоштовному тарифі Gemini дає **20 запитів/день на модель** (`429 RESOURCE_EXHAUSTED ... generate_content_free_tier_requests, limit: 20`). Reflection (5–7 запитів за прохід) і чат на одній моделі швидко вичерпують квоту, тому вони працюють на різних моделях |
| `--model-limit='gemini-3.5-flash=...' / 'gemini-3.5-flash-lite=rpm:30,tpm:1000000,...'` | чат упирався у вбудований ліміт alwayson `tpm:200000` (`model cap reached`): один хід чату з k8s-інструментами займає ~60k токенів. Реальна вартість ~$0.10/день |

Результат: прохід за 12 с, запис у пам'ять x-ray і стан у банері:

```
INF reflection memory saved key=ate-controller-broken-rollout kind=pattern verified=true
INF reflection pass done duration_ms=11995 memory_written=1 model=gemini-3-flash-preview
    summary="The workspace is in a critical state due to the tier-1 ate-controller service having two open
    critical issues (iss-1, iss-2). A rollout appears to be failing, with version v0.4.1 failing to pull
    and an older version crash-looping."
WRN decision model=models/gemini-decision-1 verdict=critical probability=0.777 service=ate-controller
```

У дебаг-логах лишається `decision context partial: skills map "skills" is not registered`: у локальному x-ray немає map зі скілами. На рішення це не впливає.

## 8. Скріншоти

| | |
|---|---|
| ![UI](screenshots/01-ui-events.png) | Банер reflection, граф сервісів з x-ray, issue `iss-2` (critical) |
| ![chat](screenshots/02-chat-tools.png) | Чат: виклики `k8s_*` / `github_*` і відповідь |
| ![logs](screenshots/03-logs-mcp.png) | Лог: підключені xray, k8s і github MCP; `reflection pass done` |
| ![fixed](screenshots/04-fixed-image.png) | `kubectl`: `v0.4.1` → `manifest unknown`; після `run-hw.sh fix` один под на `v1.0.1`, образ завантажено (`CrashLoopBackOff`: конфігурація, див. п. 6) |
