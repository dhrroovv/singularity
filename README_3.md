# Phase 3: CD to ECS on Fargate

**Status:** planned. Back to the [project overview](README.md).

Phase 3 replaces the manual `docker run` from [phase 1](README_1.md). After it, a merge to `main`
that passes CI is deployed without anyone logging in to a server.

## End goal

A merge to `main` builds the image, runs the database migration and rolls the new version out to
ECS behind a load balancer, with no downtime. A version that fails to start is rolled back
automatically. Everything billable is removed at the end of each session.

By the end you should be able to explain, without notes:

- How a cluster, service, task definition and task relate
- The difference between the task execution role and the task role
- How a load balancer decides a task is healthy, and what a rolling deploy does with old tasks
- How a container gets a database password without it being in the repo or the image
- Why migrations run as a separate step, and what that demands of each schema change
- How a failed deploy is detected and rolled back

## Decisions

| Choice         | Picked                                                | Why                                                                              |
| -------------- | ----------------------------------------------------- | -------------------------------------------------------------------------------- |
| Platform       | ECS on Fargate                                        | No cluster fee and no servers to manage. EKS charges for the cluster by the hour |
| Load balancer  | Application Load Balancer, removed after each session | Stable address, health checks, rolling deploys                                   |
| Network        | Tasks in public subnets with a public IP              | Lets them reach ECR, Secrets Manager and CloudWatch without a NAT gateway        |
| Infrastructure | CLI scripts in `infra/`, as before                    | Infrastructure as code is phase 4                                                |

## Target architecture

```
 Internet ──HTTP:80──> [ALB, two public subnets]          alb-sg: 80 from my IP
                          │
                          ▼ :8000                          app-sg: 8000 from alb-sg only
                       [ECS service: Fargate task, public subnets]
                          │
                          ▼ :5432                          db-sg: 5432 from app-sg only
                       [RDS Postgres, private subnets]

 GitHub Actions (main):  checks -> build-and-push -> deploy
   deploy: register a task definition with the new image
           -> run `alembic upgrade head` as a one-off task
           -> update the service and wait until it is stable
```

## Plan

Each step ends with something you can check. Steps 2 to 4 create billable resources, so plan to do
them in one sitting, or tear down in between.

### Step 1: Build the database URL from parts (no AWS)

RDS generates the password and rotates it in Secrets Manager. Rather than store a second secret
holding a full URL, the app accepts the parts.

- `app/core/config.py` accepts either `DATABASE_URL`, or `DB_HOST`, `DB_NAME`, `DB_USER` and
  `DB_PASSWORD`, built with SQLAlchemy's `URL.create` so the password is escaped, with TLS required
- Add the new keys to `.env.example`, and a test for a password containing `@ : / ?`
- Merge this before any AWS work

Done when: tests pass with both forms, and local setup works unchanged.

### Step 2: Network and database

- `network.sh`: add a second public subnet (`10.0.4.0/24`, `ap-south-1b`)
- `security-groups.sh`: add `alb-sg` (80 from your IP). `app-sg` allows 8000 from `alb-sg` only,
  with no SSH
- `database.sh`: unchanged

Done when: the database is available and the security group rules read back as above.

### Step 3: Run the app on ECS by hand

New scripts `load-balancer.sh` (ALB, listener, target group with health check `/health`) and
`ecs.sh`:

- Cluster, and a CloudWatch log group with short retention
- Task execution role: pull from ECR, write logs, read the one database secret. The app calls no
  AWS APIs, so it needs no task role
- Task definition: 0.25 vCPU, 0.5 GB, x86_64. User and password come from the RDS secret's JSON
  keys through `secrets`, host and name as plain environment variables
- Run the migration once with `aws ecs run-task`
- Service with one task, and the deployment circuit breaker with rollback turned on

Done when: `/health` and the notes endpoints work through the load balancer's DNS name.

### Step 4: Deploy from GitHub Actions

- `ci-access.sh`: let the CI role describe and register task definitions, run and describe tasks,
  update and describe the service, and `iam:PassRole` for the execution role only
- Add a `deploy` job after `build-and-push`, on `main` only, with a `concurrency` group so two
  deploys cannot overlap
- The job copies the current task definition, swaps the image for the commit's, registers it, runs
  the migration, stops if the migration task exits non-zero, then updates the service and waits
- Run the job only when the repository variable `DEPLOY_ENABLED` is `true`, so merges do not fail
  while the infrastructure is torn down
- Do not use a GitHub environment for this job: it changes the token's `sub`, and the role's trust
  policy would reject it

Done when: merging a visible change updates the running app without a failed request.

### Step 5: Observe and tear down

- Watch a deploy in the ECS service events, target health and CloudWatch logs
- Time a deploy from merge to stable
- `teardown.sh`: delete the service, cluster, load balancer, target group, log group and database,
  and set `DEPLOY_ENABLED` to `false`. By default keep the free resources (OIDC provider, CI role,
  empty ECR repo); remove them only with `--all`

Done when: a scan finds nothing billable.

## Break it on purpose

Predict first, then confirm:

1. Deploy an image that exits on startup. What does ECS do, and what does a user see?
2. Make `/health` return 500. Who notices, and how is it different from experiment 1?
3. Stop the running task by hand. What brings it back? (Compare with phase 1's stopped container.)
4. Rotate the database secret while a task is running. When does the app break, and what fixes it?
5. Remove the database rule from `db-sg`. Does the load balancer notice, given that `/health` does
   not touch the database?

## Cost and safety

Approximate, in `ap-south-1`. Check the AWS pricing pages before relying on these.

| Resource                                                | Per hour (USD) |
| ------------------------------------------------------- | -------------- |
| Application Load Balancer and its public IPv4 addresses | 0.035          |
| One Fargate task and its public IPv4 address            | 0.02           |
| RDS `db.t3.micro`                                       | 0.03           |
| **Total while running**                                 | **about 0.09** |

A three-hour session costs about USD 0.30. Left running for a month it is about USD 65, above the
USD 50 budget, so tear down every time.

- The database password stays in Secrets Manager: not in the repo, image, workflow or task
  definition
- GitHub still holds no AWS keys
- The app has no authentication, so the load balancer only accepts your IP

## Progress checklist

- [ ] App builds the database URL from parts, with tests
- [ ] Second public subnet and updated security groups
- [ ] App served by ECS through the load balancer, deployed by hand
- [ ] Merge to `main` deploys, including the migration
- [ ] Break-it experiments done and noted below
- [ ] Teardown updated, run and verified

## Notes / what broke

_Write what you learned here as you go._
