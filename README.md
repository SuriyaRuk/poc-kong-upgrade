# Kong Gateway Upgrade PoC — 3.4.2 → 3.9.2 (patched)

Proof-of-concept that migrates a single Postgres-backed Kong Gateway through
**every adjacent minor version** up to the custom patched 3.9.2 image, validating
at each step that migrations succeed, configuration survives, and live traffic
keeps working.

```
3.4.2  →  3.5.0  →  3.6.1  →  3.7.1  →  3.8.0  →  3.9.2-patch
        (each step: kong migrations up + kong migrations finish, in place)
```

Final image: `suriyaruk/kong-oss-3.9.2-patch:3.9.2-1.31.1.1-rpm`

> Why every minor? Kong officially guarantees migration only between **adjacent
> minor releases** of the same major version, so skipping minors is unsupported.

## Two scenarios

| Script | Path | Notes |
|--------|------|-------|
| `run-poc.sh` | 3.4.2 → 3.5.0 → 3.6.1 → 3.7.1 → 3.8.0 → 3.9.2-patch | **Supported** (adjacent minors). Logs → `logs/` |
| `run-poc-direct.sh` | 3.4.2 → 3.9.2-patch (single jump) | Direct jump; migrations are cumulative so a 3.9.2 image replays all intermediate migrations. Not in Kong's "guaranteed" paths. Logs → `logs-direct/` |

Both use the same `docker-compose.yml`, seed the same sample config, and run the
same validation (migrations, version, entity survival, traffic 200/401).

## Requirements

- Docker + Docker Compose v2 (`docker compose version`)
- `curl` on the host
- Internet access to pull official `kong:*` images + the patched image from Docker Hub
- (optional) `python3` + `pillow` → auto-generates PNG screenshots from the run
  - `pip3 install pillow`

## Run

```bash
cd poc-kong-upgrade
chmod +x run-poc.sh run-poc-direct.sh

./run-poc.sh           # supported stepwise path  (3.4.2 -> ... -> 3.9.2-patch)
./run-poc-direct.sh    # direct single jump       (3.4.2 -> 3.9.2-patch)
```

Tear everything down (containers + DB volume):

```bash
./run-poc.sh clean        # or: ./run-poc-direct.sh clean
```

## What it does at each step

1. `kong migrations up` then `kong migrations finish` against the **same** Postgres.
2. Starts the new Kong image and waits for the Admin API (`:8001/status`).
3. Checks `kong version` matches the expected minor.
4. Confirms seeded entities survived: **1 service, 1 route, 1 consumer** (+ key-auth plugin & credential).
5. Fires real traffic through the proxy:
   - `GET :8000/poc/get` **with** `apikey: poc-secret-key` → expect **200**
   - `GET :8000/poc/get` **without** key → expect **401**

The sample config is seeded once on 3.4.2; everything after is migration only.

## Outputs (send these back)

```
logs/
├── run.log                     # full master log
├── 00-bootstrap-migrations.log
├── NN-<label>-up.log           # kong migrations up
├── NN-<label>-finish.log       # kong migrations finish
├── NN-<label>-validate.log     # version + entities + traffic per step
├── results.json                # machine-readable summary
├── results.md                  # summary table
└── img/                        # PNG screenshots (if Pillow installed)
    ├── 00-summary.png
    └── NN-<label>-terminal.png
```

After the run, **send the whole `logs/` folder back** and the final
"PoC results" Word document will be generated with your real screenshots.

## Files

| File | Purpose |
|------|---------|
| `docker-compose.yml` | Postgres + mock upstream + Kong (image swapped per step) |
| `.env` | DB credentials + starting image |
| `run-poc.sh` | Stepwise upgrade chain (adjacent minors) + validation + logging |
| `run-poc-direct.sh` | Direct single jump 3.4.2 → 3.9.2-patch + validation + logging |
| `render_results.py` | Turns real logs into PNG screenshots |

## Tuning

Edit the `STEPS` array near the top of `run-poc.sh` to change patch levels or the
final image. Edit `ROUTE_PATH` / `API_KEY` to change the seeded test config.
