# singularity

A small FastAPI notes app, used to learn cloud, DevOps and CI/CD on AWS one phase at a time.

The app stays deliberately tiny. Each phase builds or automates one part of getting it to
production, so the focus is on what happens under the hood, not on the app itself.

## Phases

Phase 1 does everything by hand. Each later phase automates one manual step from it.

| Phase | Topic                                                           | Replaces (from phase 1)                    | Status              | Doc                        |
| ----- | --------------------------------------------------------------- | ------------------------------------------ | ------------------- | -------------------------- |
| 1     | Deploy to AWS by hand with the AWS CLI: VPC, ECR, RDS, EC2, IAM | —                                          | Complete, torn down | [README_1.md](README_1.md) |
| 2     | CI with GitHub Actions                                          | Manual build and push (Step 3)             | Planned, next       | [README_2.md](README_2.md) |
| 3     | CD to ECS/EKS                                                   | Manual `docker run` on EC2 (Step 5)        | Planned             | —                          |
| 4     | Infrastructure as code (Terraform or CDK)                       | The CLI scripts in `infra/` (Steps 2 to 5) | Planned             | —                          |
| 5     | Observability                                                   | Reading `docker logs` over SSH (Step 6)    | Planned             | —                          |

Each phase gets its own `README_<phase>.md` with its plan, "done when" checks, experiments and
notes on what broke. This file only holds what is shared across phases.

## The app

FastAPI service backed by Postgres:

| Endpoint      | What it does                                             |
| ------------- | -------------------------------------------------------- |
| `GET /health` | Returns `{"status": "ok"}` (does not touch the database) |
| `GET /notes`  | Lists notes                                              |
| `POST /notes` | Creates a note from `{"text": "..."}`                    |

Stack: Python 3.12, FastAPI, async SQLAlchemy with asyncpg, Alembic, pydantic-settings, Postgres 16.
Tooling: `uv` for dependencies, `ruff` for lint and format, `pyright` for types.

## Repo layout

```
app/            FastAPI app: routers, schemas, services, models, core (config, db)
migrations/     Alembic migrations (tables are created here, never on app startup)
infra/          AWS CLI scripts from phase 1, plus teardown.sh
Dockerfile      python:3.12-slim + uv, runs `fastapi run` on port 8000
compose.yaml    Local stack: app + Postgres 16
.env.example    Every setting the app reads, with safe local values
README_<n>.md   One document per phase
```

## Local setup

Prerequisites: `uv`, Docker (on a Mac, colima works: run `colima start` first), and the AWS CLI v2
for any phase that touches AWS.

1. Create your local env file. It is gitignored, so real values never reach the repo.

   ```bash
   cp .env.example .env
   ```

2. Start the app and Postgres.

   ```bash
   docker compose up --build -d
   ```

3. Create the tables. Migrations are never run on app startup.

   ```bash
   docker compose run --rm app alembic upgrade head
   ```

4. Check it works.

   ```bash
   curl localhost:8000/health
   ```

   ```bash
   curl -X POST localhost:8000/notes -H 'Content-Type: application/json' -d '{"text": "hello"}'
   ```

   ```bash
   curl localhost:8000/notes
   ```

To run the app outside Docker instead, keep Postgres from compose running and use `uv`:

```bash
uv sync
```

```bash
uv run alembic upgrade head
```

```bash
uv run fastapi dev
```

Lint and type checks:

```bash
uv run ruff check . && uv run ruff format --check . && uv run pyright
```

## Configuration

All configuration comes from environment variables (see `.env.example`). The one that matters is
`DATABASE_URL`, which must use the `postgresql+asyncpg://` scheme:

| Where           | `DATABASE_URL` points at                                                          |
| --------------- | --------------------------------------------------------------------------------- |
| Local, `uv run` | `localhost:5432` (from `.env`)                                                    |
| Local, compose  | host `db` (set in `compose.yaml`, overrides `.env`)                               |
| AWS             | the RDS endpoint, with a URL-encoded password and `?ssl=require` (RDS forces TLS) |

## Conventions across phases

- **Region:** `ap-south-1` for every AWS resource.
- **Tags:** every resource is tagged `Project=notes-app`, so it can be found and torn down by tag.
- **Images:** build for `linux/amd64` (`docker buildx build --platform linux/amd64`). The dev Mac is
  arm64 and EC2 `t3` instances are x86_64; the wrong architecture fails with `exec format error`.
- **Reproducible infra:** scripts capture resource IDs into `infra/ids.env` (gitignored) and are safe
  to re-run. `teardown.sh` deletes in reverse dependency order.
- **Cost:** no NAT gateways unless a phase needs one. Tear everything down at the end of each
  session. A monthly AWS Budgets alert is set up.

## Secrets

- No keys, passwords or tokens in the repo, the image or any file. `.env`, `infra/ids.env`,
  `.mcp.json` and `.claude/settings.local.json` are gitignored.
- Machines get AWS permissions through IAM roles (an instance role in phase 1, OIDC for CI from
  phase 2), never long-lived access keys.
- The database password lives in AWS Secrets Manager, managed by RDS.
