# AI Crash Course: always-on agent (Fwdays)

Лабораторні роботи на сертифікат. В основі [triageagent-dev/alwayson](https://github.com/triageagent-dev/alwayson) (Kubernetes Events → issues, Gemini, MCP, web UI) з власними змінами.

| Лабораторна | Що зроблено | Статус |
|---|---|---|
| [№2](labs/lab2/README.md) | alwayson на локальному OrbStack k8s, x-ray пам'ять + каталог сервісів, read-only k8s + GitHub MCP, фікс `--github-allow-owners`, агент знайшов коректний образ `atecontroller:v1.0.1` | ✅ |
| [№4](labs/lab4/README.md) | abox (Kind): x-ray token/tenant + каталог + Rosetta, gh через власний образ (`--github-allow-owners`, CA bundle), AX Studio, gVisor sample sandbox, suspend/resume | ✅ |
| [№5](labs/lab5/README.md) | Temporal-демо abox у Codespace (leader + spots в AX, Matrix, ego), Claude → Gemini, `make demo` / `demo-fix`, вибір workflow | ✅ |

## Структура

```
cmd/, internal/, docs/, skills/   код alwayson (+ --github-allow-owners)
hw/ate-controller.yaml            сценарій збою для лаби 2
scripts/run-hw.sh                 запуск стеку: up | status | down
labs/labN/                        звіти, транскрипти, скріншоти
README.alwayson.md                оригінальний README alwayson
```

## Швидкий старт

```bash
export GEMINI_API_KEY=...
./scripts/run-hw.sh up     # потрібні: OrbStack (k8s увімкнено), Go, node/npx, gh auth login
open http://localhost:8091/
```
