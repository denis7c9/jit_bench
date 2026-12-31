# JitBench

`jit_bench` is a lightweight Ruby gem (v0.1.0) for comparing **YJIT** and **ZJIT** on live Rails traffic for a single web instance.

It runs each JIT in a fresh Ruby VM, separates warmup from steady-state measurements, checks for traffic drift and resource regressions, writes a compact summary log plus JSON report, and restores the original configuration automatically. No request replay, extra database, Redis, or external telemetry is required.

> **Target environment:** Linux, CRuby 4.1 with both YJIT and ZJIT enabled, Rails 8.1, Puma 8 in single mode, and one dedicated web instance with a persistent local state directory.
>
> **Note:** `jit_bench` is **not** published to RubyGems yet (check gem name availability before publishing).

## Installation

Add to your `Gemfile` from a local path or GitHub:

```ruby
gem "jit_bench", git: "https://github.com/denis7c9/jit_bench.git"
```

Opt in explicitly on the **single target web instance only** (console, rake, migrations, and background jobs are excluded automatically):

```sh
export JIT_BENCH_ENABLED=1
export JIT_BENCH_ROLE=web
export JIT_BENCH_STATE_DIR=/var/lib/my_app/jit_bench
export JIT_BENCH_RELEASE="$(git rev-parse --short=12 HEAD)" # optional, recommended
```

## CLI Usage

```sh
bundle exec jit_bench doctor
bundle exec jit_bench run --mode standard --restart puma --state-file tmp/pids/puma.state
bundle exec jit_bench status
bundle exec jit_bench abort
bundle exec jit_bench report --last
```

Without `--restart puma`, `run` defaults to **manual restart mode** — it prints instructions whenever a fresh Ruby VM is needed and waits for the new `boot_id` heartbeat.

### Presets

| Mode | Warmup per JIT | Measured per JIT | Total (excl. restarts) |
|---|---:|---:|---:|
| `quick` | 15m | 1h | 2h 30m |
| `standard` (default) | 30m | 2h | 5h |
| `deep` | 45m | 6h | 13h 30m |

Override with explicit units (`s`, `m`, `h`), warmup `>= 0`, duration `> 0`:

```sh
bundle exec jit_bench run --warmup 45m --duration 3h --dry-run
bundle exec jit_bench run --order zjit,yjit --mode quick
bundle exec jit_bench run --order yjit,yjit --mode quick # A/A variance baseline
```

### Useful Flags

- `--state-dir DIR`: isolated state directory outside rotating release paths (default: `tmp/jit_bench`).
- `--state-file PATH`: Puma state file (required with `--restart puma`; uses `pumactl -S <path> restart`).
- `--health-url URL`: HTTP health check endpoint verified after boot and during measurement windows.
- `--sample RATE`: histogram sampling rate (e.g. `10%`, `100%`, `0.1`). Request and error counts always remain 100% exact.
- `--log-file PATH`: append `[JitBench]` log lines to a file.
- `--max-rss-mib N`, `--max-error-pct N`, `--max-p95-ms N`: safety guardrails that abort and trigger restore.
- `--dry-run`: print schedule, planned restarts, target instance, and stop conditions without modifying state.

## How It Works

1. **Preflight (`doctor` / `run`):** spawns two isolated child VMs with the same Ruby binary and environment to verify no JIT is pre-enabled and that each target JIT activates cleanly. Also checks conflicting `RUBYOPT` flags, writable state dir, Puma state file, health URL, and release ID.
2. **Rails integration (`JitBench::Railtie`):** when `JIT_BENCH_ENABLED=1` and a valid, non-expired, release-matching `assignment.json` exists, disables Rails' automatic `config.yjit` / `config.zjit` before boot, activates the assigned JIT, verifies `enabled?`, and starts a single background flush thread.
3. **Minimal-overhead collector:** one `ActiveSupport::Notifications.monotonic_subscribe("process_action.action_controller")` subscription updates integer counters and a fixed logarithmic histogram (<= 1% relative error, `0.1ms`–`60_000ms`, explicit overflow tracking, max 64 `Controller#action` keys + `other`). Never stores URLs, params, headers, exception messages, or user IDs.
4. **Atomic state machine:** single coordinator guarded by `flock` moves through `preflight → boot_A → warmup_A → measure_A → boot_B → warmup_B → measure_B → restore → done`. Every JSON write uses temp-file + `fsync` + `rename`.
5. **Restore:** clears `assignment.json`, restarts the app (in `puma` mode), verifies health, and reports `restore=ok` / `restore=failed` / `restore=manual_pending` independently of the experiment outcome. Never auto-edits app config.

## Example Summary Output

```text
[JitBench] run=20261231T140000Z-a1b2c3 warmup=30m measured=2h per_jit sample=100%
[JitBench] YJIT n=72000 rps=10.0 p50=18ms p95=64ms p99=142ms rss_max=612MiB errors=0.10%
[JitBench] ZJIT n=73440 rps=10.2 p50=17ms p95=59ms p99=132ms rss_max=680MiB errors=0.11%
[JitBench] result=lower_p95_observed jit=ZJIT p95_delta=-7.8% rss_delta=+11.1% restore=ok
```

Possible evaluation statuses: `lower_p95_observed`, `no_clear_difference`, `tradeoff`, `inconclusive`, `invalid_run`, `aborted`.

## Emergency Recovery

If a coordinator crashes or a run must be stopped manually:

1. Remove `<state_dir>/assignment.json` (and `<state_dir>/command.json` if present).
2. Restart the target web instance normally (`pumactl -S tmp/pids/puma.state restart`).
3. Verify health check and expected default JIT.

## Limitations (v0.1)

- **Local Ruby note:** RVM Ruby 4.1.0 checked on 2026-12-31 has `YJIT_SUPPORT=yes` and `ZJIT_SUPPORT=no`. `jit_bench doctor` and `jit_bench run --order yjit,zjit` intentionally fail preflight before any restart on Ruby builds without ZJIT.
- **Single-mode Puma only:** Puma cluster mode (per-worker snapshots and histogram merging) is planned after v0.1.
- **No live ZJIT end-to-end run yet:** requires a CRuby 4.1 build compiled with both YJIT and ZJIT.
- **No auto-apply:** winning JIT is reported only; configuration changes remain a manual decision.
- **Periodic polling:** RSS guardrails check once per flush interval and cannot prevent sudden OOM spikes between polls. Keep external monitoring active.

## Development

```sh
bundle exec rake test
gem build jit_bench.gemspec
```

## License

MIT
