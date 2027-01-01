# Phase 1: Deploy a Containerised FastAPI App to AWS by Hand

**Status:** complete (2026-11-29), everything torn down. Back to the [project overview](README.md).

The scripts this phase produced live in [`infra/`](infra/): `network.sh`, `registry.sh`,
`security-groups.sh`, `database.sh`, `compute.sh` and `teardown.sh`.

## End goal

Understand what happens under the hood when an app goes from "works on my laptop" to "running on AWS".
We do every step manually (console + CLI, no Terraform, no CI/CD) so we feel the pain that later projects automate away.

By the end you should be able to explain, without notes:

- How a VPC, subnets, route tables, and an internet gateway fit together
- How security groups control who can talk to whom
- How an EC2 instance gets permission to pull from ECR (IAM role vs access keys)
- How an image travels: Dockerfile -> local build -> ECR -> EC2
- Why the database sits in a private subnet and how the app still reaches it

## Final architecture

```
                 Internet
                    |
             [Internet Gateway]
                    |
   +---------------- VPC (10.0.0.0/16) -----------------+
   |                                                    |
   |  Public subnet (10.0.1.0/24)                       |
   |    EC2 t3.micro  <- pulls image from ECR           |
   |    runs FastAPI container (port 8000)              |
   |    SG: allow 8000 from my IP, 22 from my IP        |
   |          |                                         |
   |          v  (5432, only from the app's SG)         |
   |  Private subnet A + B (10.0.2.0/24, 10.0.3.0/24)   |
   |    RDS Postgres (db.t3.micro)                      |
   |    SG: allow 5432 from app SG only                 |
   +----------------------------------------------------+

   ECR repo: stores the Docker image
   IAM role on EC2: allows ecr:GetAuthorizationToken + ecr:BatchGetImage
```

Redis is optional in this project. Run it as a second container on the EC2 box
(or skip it) to keep the scope small. ElastiCache comes in a later project.

## The app (a micro fastAPI app)

FastAPI service with:

- `GET /health` returns `{"status": "ok"}`
- `POST /notes` inserts a note into Postgres
- `GET /notes` lists notes (optionally cached in Redis)
  Config comes only from environment variables: `DATABASE_URL`, `REDIS_URL`.
  No secrets in the image or the repo.

## Plan

### Step 1: Run it locally

- Write the FastAPI app and a `Dockerfile`
- Write `docker-compose.yml` with app + Postgres (+ Redis)
- Verify with `curl localhost:8000/health` and a note create/list round trip
  Done when: `docker compose up` gives a working app on your laptop.

### Step 2: Network (the most educational step)

- Create a VPC (`10.0.0.0/16`)
- Create 1 public subnet and 2 private subnets in different AZs (RDS requires 2 AZs for its subnet group)
- Create an internet gateway, attach it to the VPC
- Public route table: `0.0.0.0/0 -> IGW`, associate with the public subnet
- Private route table: no internet route (local only)
  Done when: you can draw the VPC from memory and explain why the private subnets cannot reach the internet.

### Step 3: Registry

- Create an ECR repository
- Authenticate Docker to ECR, build, tag, and push the image

```bash
aws ecr get-login-password --region <region> | docker login --username AWS --password-stdin <account>.dkr.ecr.<region>.amazonaws.com
docker build -t notes-app .
docker tag notes-app:latest <account>.dkr.ecr.<region>.amazonaws.com/notes-app:latest
docker push <account>.dkr.ecr.<region>.amazonaws.com/notes-app:latest
```

Done when: the image shows up in the ECR console.

### Step 4: Database

- Create security groups first: `app-sg` and `db-sg`
- `db-sg` inbound: TCP 5432 from `app-sg` only (reference the SG, not an IP)
- Create an RDS subnet group using the two private subnets
- Launch RDS Postgres (`db.t3.micro`, not publicly accessible)
- Note the endpoint for `DATABASE_URL`
  Done when: RDS is "Available" and has no public access.

### Step 5: Compute

- Create an IAM role for EC2 with ECR read permissions, and attach it via an instance profile
- Launch a `t3.micro` in the public subnet with `app-sg`
  - `app-sg` inbound: 8000 and 22 from your IP only
- SSH in, install Docker, authenticate to ECR using the instance role (no access keys on the box)
- Pull the image and run it:

```bash
docker run -d --name notes -p 8000:8000 \
  -e DATABASE_URL="postgresql://user:pass@<rds-endpoint>:5432/notes" \
  <account>.dkr.ecr.<region>.amazonaws.com/notes-app:latest
```

Done when: `curl http://<ec2-public-ip>:8000/health` works from your phone or laptop.

### Step 6: Test and observe

- Create and list notes through the public IP
- Read logs with `docker logs notes`
- Check which security group rules and routes made the traffic possible

## Break it on purpose

For each, predict the failure first, then confirm it:

1. Remove the `app-sg -> db-sg` rule: the app should lose its DB connection. Where do you see the error?
2. Detach the IAM role from the EC2 instance: `docker pull` should fail. What does the error say?
3. Stop the container: who notices? (Nobody. This motivates health checks and orchestration in later projects.)
4. Change the SG source to a different IP: the app becomes unreachable from the internet.
5. Reboot the instance: does the container come back? (Hint: it won't without `--restart unless-stopped`.)

## Cost and safety

- Everything fits in the free tier with `t3.micro` and `db.t3.micro`. Check your account's current free tier terms.
- **Day one:** set a billing alarm (AWS Budgets) at a small threshold.
- Don't create a NAT gateway for this project. It bills hourly and isn't needed.
- **Teardown at the end of every session:** terminate EC2, delete RDS (skip the final snapshot), delete the ECR images, then the VPC.
- Never commit AWS keys. Use an IAM user or Identity Center with CLI profiles, and keep the root account unused.

## What this sets up

Each later phase automates one part of this one. The roadmap is in the
[project overview](README.md#phases).

## Progress checklist

- [x] App runs locally with docker compose
- [x] VPC, subnets, IGW, route tables created
- [x] Image pushed to ECR
- [x] RDS running in private subnets, locked to `app-sg`
- [x] EC2 running the container via IAM role (no keys)
- [x] App reachable from the public IP
- [x] All five "break it" experiments done and noted below
- [x] Everything torn down, billing alarm confirmed

## Notes / what broke

_Write what you learned here as you go._

### Break-it #1: remove the `app-sg -> db-sg` rule

**Predicted:** new DB connections time out (dropped, not refused), and the error shows in
`docker logs`. Already-open connections keep working for a while.

**What happened** (2026-11-29):

| Action                                                        | Result                        |
| ------------------------------------------------------------- | ----------------------------- |
| Revoked 5432-from-`app-sg` on `db-sg` (no inbound rules left) | —                             |
| `GET /notes` on the existing pooled connection                | 200 in ~0.1 s, three times    |
| `docker restart notes` (empty pool), then `GET /health`       | 200 (it doesn't touch the DB) |
| `GET /notes` (needs a new connection)                         | 500 after 60.1 s              |
| Re-ran `security-groups.sh`, then `GET /notes`                | 200 in 0.12 s                 |

**Why:**

- **Timeout, not "connection refused".** A security group silently drops packets. The SYN to
  `10.0.2.83:5432` got no reply at all, so asyncpg waited out its default 60 s connect timeout
  (`TimeoutError`). A drop looks the same as a dead host. A DB timeout usually means: check
  security groups and routes first.
- **Old connections survive.** Security groups are stateful: an allowed connection is tracked, and
  removing the rule doesn't end tracked connections. Tightening a security group won't cut off
  someone already connected. Use a network ACL (stateless) or kill the connections.
- **Where the error shows.** The client only sees a bare `500 Internal Server Error` after a minute.
  The full chain (SQLAlchemy -> asyncpg `connect` -> `TimeoutError`) is only in `docker logs`.
- **`/health` stayed green throughout.** A load balancer would keep sending traffic to an app that
  can't serve notes. A readiness check should run `SELECT 1`.

**To improve later:** `connect_args={"timeout": 5}` and `pool_pre_ping=True` on the engine, so the
app fails fast and notices dead pooled connections. A DB-backed readiness endpoint.

### Break-it #2: detach the IAM role from the instance

**Predicted:** credentials aren't revoked immediately, so `sts get-caller-identity` keeps working.
`docker pull` keeps working until the saved ECR token expires. The eventual error is a timeout.

**What happened** (2026-11-29, times UTC):

| Time     | Check                                              | Result                                                                          |
| -------- | -------------------------------------------------- | ------------------------------------------------------------------------------- |
| 14:12:37 | Baseline                                           | IMDS lists `notes-app-ec2-role`, credentials expire 19:58:18; `sts` and pull OK |
| 14:12:48 | `disassociate-iam-instance-profile`                | association gone by 14:13:03                                                    |
| 14:13:15 | IMDS `iam/info`                                    | 404, no role listed                                                             |
|          | `aws sts get-caller-identity`                      | `NoCredentials: Unable to locate credentials`                                   |
|          | `docker pull` with the saved login                 | still works                                                                     |
|          | `docker logout`, then `aws ecr get-login-password` | `NoCredentials`                                                                 |
|          | `docker pull` with no login                        | `no basic auth credentials`                                                     |
| 14:13:38 | After `associate-iam-instance-profile`             | IMDS 200, new credentials (expire 20:48:30); login and pull OK                  |
|          | The app                                            | `GET /notes` 200 throughout; the container doesn't use AWS                      |

**Why:**

- **Credentials aren't revoked, they just stop being handed out.** The session that expires at 19:58
  stays valid. But each new `aws` process asks IMDS for credentials, and IMDS now returns 404. So
  `sts` failed straight away, with "can't _find_ credentials", not "credentials rejected". A
  long-running process that already held them would keep working until they expire.
- **Detaching a role is not a kill switch.** If credentials leak, revoke the role's active sessions
  in IAM (a deny on tokens issued before a given time).
- **`docker pull` doesn't ask IAM.** `docker login` saved a 12-hour ECR token in
  `~/.docker/config.json`, and Docker sends it straight to the registry. Pulls fail only once that
  token is gone or expired.
- **The error is not a timeout.** No request reached IAM, so it failed instantly with "no credentials".
  Timeout means the network (security groups, routes). `AccessDenied` means a policy.
  `NoCredentials` or `no basic auth credentials` means no identity.

**To improve later:** `compute.sh` skips an existing instance, so it doesn't notice a detached
profile. Restoring it needed a manual `associate-iam-instance-profile`. Use
`amazon-ecr-credential-helper` so no ECR token sits on disk.

### Break-it #3: stop the container

**Expected** (from the hint above): nobody notices.

**What happened** (2026-11-29, times UTC):

| Time                       | Observation                                                                                                  |
| -------------------------- | ------------------------------------------------------------------------------------------------------------ |
| 14:29:50                   | `docker stop notes`: Uvicorn shut down cleanly, `Exited (0)`, restart policy `no`. Nothing listening on 8000 |
| 14:29:51                   | From the laptop: curl failed in 0.03 s; `nc` said `Connection refused` on 8000, but port 22 succeeded        |
|                            | AWS: instance `running`; instance, system and EBS status checks all `ok`; no CloudWatch alarms               |
| After `docker start notes` | `Up 3 seconds`, `/health` and `/notes` 200 (env vars, including `DATABASE_URL`, kept)                        |

**Why:**

- **Refused, not a timeout.** The security group allowed the packet, so it reached the instance.
  Nothing was listening, so the kernel answered with a TCP RST straight away. Refused means the
  network path works and the app isn't running. A timeout (#1) means something on the path drops
  packets. Port 22 still working rules out the network.
- **EC2 status checks only see the VM** (hypervisor, OS answering, disks), not the process. A dead
  app on a healthy VM looks fine to AWS.
- **No restart.** It exited cleanly (code 0) and the restart policy was `no`. `--restart
  unless-stopped` wouldn't help here either: a manual `docker stop` is respected. That policy is
  for crashes and reboots (#5).
- **Nobody noticed.** No alarm, no health check, no orchestrator. You only find out when a user
  complains.

**To improve later:** a load balancer health check, so a dead target is taken out of service. ECS,
so a dead task is replaced. A CloudWatch alarm or uptime check that alerts someone.

### Break-it #4: change the security group's source IP

**Expected** (from the hint above): the app becomes unreachable from the internet.

**What happened** (2026-11-29, times UTC). The port-8000 rule on `app-sg` was changed from my IP
to `203.0.113.10/32`, an address reserved for documentation that no real host uses:

| Time     | Where  | Test                                      | Result                                      |
| -------- | ------ | ----------------------------------------- | ------------------------------------------- |
| 14:33:51 | Laptop | `curl :8000/health`                       | no response, curl gave up at its 15 s limit |
|          | Laptop | `nc :8000` / `nc :22`                     | `Operation timed out` / succeeded           |
|          | Box    | `curl localhost:8000/health` and `/notes` | 200, note returned (RDS fine)               |
|          | Box    | `curl` to its own public IP on port 8000  | timed out                                   |
| 14:35:51 | Laptop | after re-running `security-groups.sh`     | 200 in 0.08 s                               |

**Why:**

- **Timeout, not refused.** The app was running (unlike #3). The security group dropped the packets
  before they reached the instance, the same as #1. The same symptom can come from either the
  app's security group or the database's.
- **Rules apply per port.** Port 22 from my IP kept working.
- **Healthy from the inside.** `localhost` never goes through the network interface, so security
  groups don't see it. The app's connection to RDS uses a different rule (`db-sg` allows sources
  carrying `app-sg`). Inside-only checks would miss this. A check from outside catches it.
- **The box can't reach itself through its own public IP.** The request goes out, is translated to
  `15.206.82.151`, and comes back from an address the rule doesn't allow. Inside the VPC, use
  private IPs or security-group references.
- **Real-life cause:** my home IP changes, or I switch to another Wi-Fi. Re-running
  `security-groups.sh` fixes it (it removed `203.0.113.10` and added my current IP).

**To improve later:** put a load balancer in front, open to everyone on 443, and let the app accept
traffic only from the load balancer's security group. Use SSM Session Manager instead of SSH from
my IP.

### Break-it #5: reboot the instance

**Expected** (from the hint above): the container doesn't come back without
`--restart unless-stopped`.

**What happened** (2026-11-29, times UTC). Rebooted twice: first with restart policy `no`, then
after `docker update --restart unless-stopped notes`:

|                           | Reboot 1 (restart `no`)                              | Reboot 2 (restart `unless-stopped`) |
| ------------------------- | ---------------------------------------------------- | ----------------------------------- |
| `reboot-instances`        | 14:42:18                                             | 14:51:49                            |
| SSH back                  | +26 s                                                | +19 s                               |
| Boot ID                   | `d68a5110…` -> `76f372e7…`                           | -> `d57426e4…`                      |
| Public / private IP       | unchanged (15.206.82.151 / 10.0.1.165)               | unchanged                           |
| Docker daemon             | enabled, active                                      | enabled, active                     |
| Container                 | `Exited (0)`, 0 listeners on 8000                    | `Up`, started 14:52:07              |
| `/health` from the laptop | refused (0.06 s) until a manual `docker start notes` | 200 at +23 s, no manual step        |
| Data                      | note 1 still there                                   | note 1 still there                  |

**Why:**

- **A reboot is not a new instance.** The same root disk, network interface and public IP survive
  it. The public IP would change on a stop and start, unless it's an Elastic IP. The image, the
  stopped container and its env vars were still on disk, so a plain `docker start` worked.
- **Docker came back because systemd brought it back** (`systemctl enable docker` in user data).
  But the daemon only starts containers whose restart policy says to. With `no`, `notes` stayed
  stopped.
- **A clean exit (code 0).** The OS sent SIGTERM at shutdown and Uvicorn shut down gracefully, the
  same as `docker stop` in #3. The symptom was also the same as #3: refused, not a timeout.
- **`unless-stopped`:** when the daemon starts, it restores every container that was running,
  except ones stopped by hand. Its `DATABASE_URL` and port mapping are saved with the container,
  so no secret has to be fetched again. `RestartCount` stayed 0: it only counts restarts after a
  crash while the daemon is running.
- **The database didn't care.** The data lives in RDS, not on the instance.

**What it doesn't fix:** a replaced instance (a new instance starts empty, so it means repeating
the deploy by hand). An app that hangs while its process is still running (Docker restarts
processes that exit, not ones that stop responding). A container I stopped myself stays down
after a reboot, on purpose.

**To improve later:** add `--restart unless-stopped` to the `docker run` command. The live
container has it, but nothing in the repo records it. A container `HEALTHCHECK`. Then automate the
deploy so a fresh instance sets itself up (a startup script, ECS task definitions, Auto Scaling
groups).
