# Лабораторна робота №5: Temporal, durable always-on агент

## Результат

| Завдання | Статус |
|---|---|
| 1. Відтворити демо | ✅ abox `feat/temporal-demo` (alwayson 0.14.5) у GitHub Codespace. Повний сценарій `make demo` → issue → Temporal → spot-агент в AX → Matrix → `make demo-fix` → issue закривається само. Замість Claude — Gemini ([`gemini-patch.sh`](gemini-patch.sh)) |
| 2. MAX: власний Temporal workflow / «status in 5 minutes» | — див. п. 6 |
| 3. Обрати workflow під свої задачі | ✅ п. 5 |

## 1. Що таке демо

alwayson 0.14 у «durable» режимі — це **leader + spots**:

```
                         ┌───────────────── Temporal ─────────────────┐
alwayson pod (leader) ───┤ alwayson-reflection-loop  LoopWorkflow  10m │
  події k8s, issues,     │ alwayson-reasoning-loop   LoopWorkflow  30m │
  Application controller │ alwayson-rsi-loop         RSIWorkflow   15m │
                         └──────────────┬──────────────────────────────┘
                                        │ на такті, якщо issues змінились
                                        ▼
                    ReflectionWorkflow / ReasoningWorkflow / Investigation
                       Spawn → OpenRoom → Ask → Answer → Remove
                                        │
                                        ▼
                SpotWorkflow → AX Task «spot» (gVisor sandbox, ADK-агент)
                  кожен виклик моделі й інструменту — окрема activity:
                  googleadk.InvokeModel / googleadk.CallMcpTool / SpotRoomSay
                       │               │                │
               Matrix (кімнати)   ego (трейси)    x-ray (пам'ять)
```

- **Temporal** робить цикли агента durable: стан циклу живе в Temporal, а не в поді. Перезапуск пода не скидає цикл: workflow отримує `signal`, скасовує таймер і заводить новий (видно в історії `alwayson-reflection-loop`).
- **Spot** — sub-agent у власному sandbox AX/Substrate. Після роботи його призупиняють (`Suspended`: «sandbox is checkpointed and nothing is running»). Ключі (Gemini, x-ray, Temporal, Matrix, ego) додає egress gateway **поза sandbox**.
- **Matrix** — кімнати, де leader ставить задачу spot-у, а spot відповідає, і людина (`operator`) це бачить.
- **Application controller** закриває issue, коли workload знову Ready (у лабі 2 issues ніколи не закривались).

## 2. Середовище

| | |
|---|---|
| Де | GitHub Codespace на [den-vasyliev/abox](https://github.com/den-vasyliev/abox/tree/feat/temporal-demo), гілка `feat/temporal-demo`, `standardLinux32gb` (4 CPU / 16 GB, **x86_64**) |
| Як | `GEMINI_API_KEY=… GITHUB_PERSONAL_ACCESS_TOKEN=<GITHUB_TOKEN codespace> make run`; релізи `releases-temporal-demo` 1.10.5 |
| GitHub-токен | вбудований `GITHUB_TOKEN` codespace (обмежений, читає публічні репозиторії), а не особистий токен |
| UI на Mac | `gh codespace ports forward`: Temporal `:8233`, alwayson `:28091`, AX Studio `:28080`, Matrix/Cinny `:8008` (+`:6167`), ego `:8001` |

## 3. Що довелося змінити: Claude → Gemini

Модель демо — `claude-haiku-5-5` через **Workload Identity Federation організації Anthropic лектора** (`scripts/seed.sh` → `ids.env`). У нас цих ідентифікаторів немає, тому:

| Симптом | Фікс ([`gemini-patch.sh`](gemini-patch.sh)) |
|---|---|
| leader `CreateContainerConfigError: configmap "alwayson-anthropic" not found` (`seed.sh: ids.env is missing; alwayson cannot reach Claude`) | порожній ConfigMap `alwayson-anthropic` |
| leader/spots на Claude | `--agent-model=gemini-3.5-flash-lite` (leader), шаблон spot `alwayson-agent-task`: `--agent-model=gemini-3.5-flash-lite --gemini --gemini-auth=apikey` + `GEMINI_API_KEY=replaced-by-egress` |
| spot-gateway `alwayson-agent` уміє лише `api.anthropic.com` | нове правило egress: `generativelanguage.googleapis.com` → `x-goog-api-key` з `ate-secret://k8s.io/default/ax-system/alwayson-gemini/GEMINI_API_KEY` (Secret має мітку `ax.io/credential=true`, яку дозволяє `k8s-credential-provider-namespace-policy`) |
| reflection leader-а: `429 … free_tier_requests, limit: 20, model: gemini-3.8-flash` | `--reflection-model=gemini-3.5-flash-lite`, `--chat-model=gemini-3.5-flash`, `--model-limit`; локальний alwayson лаби 4 зупинено (`scale --replicas=0`), бо квота на ключ спільна |

ADK-агент spot-а працює з Gemini без змін коду. Код alwayson 0.14 непублічний (у [triageagent-dev/alwayson](https://github.com/triageagent-dev/alwayson) Temporal-коду немає), тому всі зміни зроблено конфігурацією.

## 4. Хід демо

```bash
make demo        # demo-web з nginx:no-such-tag + Application
```

1. Pod `demo-web` → `ImagePullBackOff`, Application `Ready=False`, alwayson відкриває `iss-1` (`decision` від `gemini-decision-1`).
2. `alwayson-reflection-loop`: `TIMER_FIRED (600s)` → activity `Material` («iss-1 open demo-web … Failed to pull image nginx:no-such-tag») → child `ReflectionWorkflow`.
3. `ReflectionWorkflow`: `Spawn` (AX Task `ao-reflection-…`) → `OpenRoom` (Matrix) → `Ask` → `Answer` → `Remove`.
4. `SpotWorkflow` (spot у gVisor на x86), [результат](reflection-workflow-result.json):
   - model call → `report_progress` «Inspecting the issue about image pull failure for demo-web…»;
   - tool `pods_get` (k8s MCP, токен ServiceAccount, без ключів у sandbox);
   - «Confirmed pod uses invalid image nginx:no-such-tag causing ImagePullBackOff»;
   - tool `remember` → помилка `description is required` → **модель виправилась сама** і повторила з описом → шаблон `pattern-image-pull-back-off-invalid-tag` у x-ray;
   - відповідь у Matrix: «The pod `demo-web-…` is failing with `ImagePullBackOff` because it specifies a non-existent container image tag (`nginx:no-such-tag`). To resolve this issue, update … to use a valid, existing image tag».
5. `alwayson-reasoning-loop` (30 хв) так само запустив `ReasoningWorkflow` + spot (310 подій у history, 1 хв 4 с).

```bash
make demo-fix    # nginx:1.27
```

6. `application default/demo-web ready=True (was False) … closed: ["iss-1"]`: issue **закрилось само**. Банер: «The workspace is currently healthy with no open issues or alerts».

У Temporal UI: 9 workflows, 3 Running (цикли), 6 Completed, Failures: 0.

## 5. Який workflow обрати під свої задачі

Що з демо варто брати і коли:

| Патерн | Що це | Коли брати | Коли ні |
|---|---|---|---|
| **Loop + timer** (`LoopWorkflow`: таймер → дешева activity `Material` → дорогий child лише якщо щось змінилось) | періодичний огляд, durable cron з умовою | регулярні звіти / reflection: **LLM викликається лише на змінах** (2 з 7 тактів у нашому прогоні) | коли реакція потрібна одразу, а не на такті |
| **Investigation per issue** (watch every 5m for 30m) | workflow на подію з дедлайном, «чекай і перевіряй» | інциденти: стежити, чи полагодилось, і закрити або ескалювати | для шумних подій без дедуплікації буде лавина workflows |
| **Leader + spot** (child workflow → AX sandbox → suspend) | ізольований sub-agent на задачу | агентові потрібні інструменти з побічними ефектами, недовірений код, різні права | дрібні задачі, де ціна sandbox і кількох model calls більша за користь |
| **RSI / self-correction з людиною** (`propose`) | агент пропонує правило, людина підтверджує, правило знімають, якщо не допомогло | довгоживучі агенти, де помилки повторюються | без оцінок (ego) і без людини, яка рев'ює |

**Мій вибір:** для моїх задач (platform/DevOps, кілька кластерів) беру **Loop + timer з умовою «тільки на змінах»** як основу і **Investigation per issue** для critical.
- Перший дає регулярний «status» / звіт кластера з мінімальною витратою LLM. Це видно на прикладі: 7 тактів, 2 виклики reflection-агента.
- Другий доводить інцидент до кінця: перевірка кожні N хв, закриття issue через Application Ready або ескалація після дедлайну, і все це переживає рестарти.

Spots лишаю для дій, яким потрібна ізоляція (наприклад, `kubectl` з правами на запис або запуск чужого коду). Для read-only аналізу достатньо activity в самому worker.

**Чому Temporal, а не CronJob чи горутина з таймером:**
- стан циклу і кожен крок агента (model call, tool call) зберігаються, тож після падіння робота продовжується з останнього кроку, а не з початку;
- retries і таймаути задаються декларативно, на рівні activity;
- уся історія видна в UI (Event History, Timeline). Це безкоштовна трасованість агента.

## 6. Знахідки

- **arm64.** Образ alwayson (і 0.1.1, і 0.14.5) зібраний лише під linux/amd64. На Apple Silicon leader-под працює (емуляція хоста), а **spots у gVisor падають з `exec format error`** (gVisor має своє ядро, і binfmt/Rosetta хоста туди не доходять; див. лабу 4, task `alwayson`). Тому демо робилось у Codespace (x86_64), як у лектора.
- **Gemini free tier:** 20 запитів на день **на модель** і 250k вхідних токенів на хвилину. Кілька циклів + spots + чат швидко вичерпують `gemini-3.8-flash` і `gemini-3-flash`; рятує рознесення по моделях (`flash-lite` для циклів і spots, `flash` для чату).
- **ego обов'язковий:** «`--otlp-endpoint`: without it no model is called». Агент без трейсів не викликає модель взагалі.
- **Відповідь «правильної версії» з часом змінюється:** під час лаб `agent-substrate/substrate` випустив `v1.1.0` (у лабі 2 Latest був `v1.0.1`). Версію треба перевіряти наживо, а не брати з пам'яті агента.

## 7. Скріншоти

| | |
|---|---|
| ![workflows](screenshots/01-temporal-workflows.png) | Temporal: 9 workflows, 3 цикли Running, Reflection/Reasoning/Spot Completed, Failures 0 |
| ![spot](screenshots/02-temporal-spot-history.png) | `SpotWorkflow` (reasoning): кожен крок агента — activity `googleadk.InvokeModel: gemini-3.5-flash-lite`, `googleadk.CallMcpTool spot_review: remember`, `SpotRoomSay` |
| ![loop](screenshots/03-temporal-loop-history.png) | `alwayson-reflection-loop` 1 год 13 хв: таймери 10 хв, `Material` на кожному такті, `ReflectionWorkflow` лише на змінах |
| ![ax](screenshots/04-ax-studio-spot.png) | AX Studio: spot `Suspended` (checkpoint), `--agent-model=gemini-3.5-flash-lite`, «Gemini API key, added outside the sandbox» |
| ![matrix](screenshots/05-matrix-room.png) | Matrix (Cinny): кімната `Reflection spot`, задача від leader-а і відповідь spot-а про `nginx:no-such-tag` |
| ![closed](screenshots/06-alwayson-issue-closed.png) | alwayson 0.14.5 після `make demo-fix`: 0 open, «healthy» |
