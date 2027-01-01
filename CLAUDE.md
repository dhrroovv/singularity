# CLAUDE.md

## Who I am and what this project is

I'm Dhruv, a backend engineer (Python, FastAPI, Postgres, Redis) learning cloud, DevOps, CI/CD and AWS by building small projects.

This repo is **Project 1**: deploy a small containerised FastAPI notes app to AWS **by hand, using the AWS CLI only** (no Terraform, no CI/CD yet). The point is to understand what happens under the hood: VPCs, subnets, security groups, IAM roles, ECR, RDS, EC2. Later projects will automate each manual step (GitHub Actions, ECS/EKS, Terraform, observability).

`README.md` is the project overview: phases, local setup and conventions shared by every phase. Each phase has its own `README_<phase>.md` with its plan, "done when" checks, experiments and notes. `README_1.md` is the project 1 plan, architecture diagram and "break it on purpose" write-ups. Read `README.md` first, then the current phase's file.

## Target architecture (summary)

- VPC `10.0.0.0/16` with 1 public subnet and 2 private subnets (two AZs, RDS needs that) and an internet gateway. No NAT gateway.
- ECR repo holds the app image.
- RDS Postgres (`db.t3.micro`) in the private subnets, not publicly accessible. `db-sg` allows 5432 only from `app-sg`.
- One EC2 instance in the public subnet with an IAM instance role that can pull from ECR (no access keys on the box). It runs the container and gets `DATABASE_URL` from an env var.

## Current state

Done:

- App scaffolded and tested locally: FastAPI, async SQLAlchemy, asyncpg, Alembic. Endpoints: `GET /health`, `GET /notes`, `POST /notes`.
- `Dockerfile` (python:3.12-slim, uv, `fastapi run` on port 8000) and `compose.yaml` (app + Postgres 16) work locally.
- AWS account is set up, with a monthly budget of USD 50 and alerts.
- Decision: do everything via the AWS CLI and cross-check results in the console.

- Phase 1 complete (2026-11-29): deployed by hand with the scripts in `infra/`, all five "break it" experiments written up in `README_1.md`, everything torn down.

- Phase 2 complete (2027-01-02): GitHub Actions checks every pull request, and a merge to `main` pushes the image to ECR through OIDC. Break-it experiments 2 to 4 were skipped. Notes are in `README_2.md`.
- `main` is protected by a ruleset; the admin role and the Claude app are on its bypass list on purpose. Work on branches and open pull requests.

Next:

- Phase 3: CD to ECS on Fargate behind a load balancer. The plan is in `README_3.md`; no step started yet.

## How I want you to work

- **Teach as you go.** My goal is understanding, not just a working deployment. Before each step, briefly say what we're doing and why. After it, explain what happened under the hood. When something breaks, help me reason about the cause before giving the fix.
- **Ask before changing AWS.** Read-only commands (`describe-*`, `list-*`, `get-*`, `sts get-caller-identity`) are fine. For anything that creates, modifies or deletes a resource, tell me what it does and wait for my OK.
- **Never touch secrets.** Don't read or print `.env` or AWS credentials. Never put keys or passwords in files, the image, or the repo. The instance gets permissions through an IAM role.
- **Keep the CLI scripts reproducible.** Capture IDs into shell variables with `--query ... --output text` and persist them to an untracked env file. Tag every resource with `Project=notes-app`. Maintain a `teardown.sh` in reverse dependency order as we build.
- **Watch cost.** No NAT gateways. Say what is billable. Remind me to tear down at the end of a session.
- **Use one region** for everything. Set it explicitly and state it before running commands.

## Things specific to this repo

- My laptop is an Apple Silicon Mac (arm64) and EC2 `t3.micro` is x86_64. Build images with `docker buildx build --platform linux/amd64`, or the container will fail on EC2 with `exec format error`.
- `DATABASE_URL` must use the `postgresql+asyncpg://` scheme. Locally compose points it at host `db`; on AWS it must point at the RDS endpoint.
- Tables are created by **Alembic migrations, not on app startup**. RDS sits in a private subnet and is unreachable from my laptop, so run `alembic upgrade head` from the container on EC2 (the image includes alembic and `migrations/`).
- The Dockerfile pulls `uv:latest`. Pin a version if reproducibility matters.
- `.env` is gitignored and dockerignored. `.env.example` lists every setting the app reads.
- Tooling: `uv` for dependencies, `ruff` for lint, `pyright` for types.

## Definition of done for this project

The app is reachable at the EC2 public IP (`/health` and the notes endpoints work), talking to RDS in the private subnet, with the image pulled from ECR through the instance role. I can draw the architecture from memory and explain each piece. I have completed the break-it experiments and written down what happened. Everything is torn down and the billing alarm is confirmed.
