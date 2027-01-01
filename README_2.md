# Phase 2: CI with GitHub Actions

**Status:** complete (2027-01-02), with break-it experiments 2 to 4 skipped. Back to the [project overview](README.md).

Phase 2 replaces the manual build and push from [phase 1, Step 3](README_1.md#step-3-registry):
running `infra/registry.sh` on a Mac. After this phase, GitHub Actions checks every change and
publishes the image to ECR.

## End goal

Every pull request is checked automatically, and every merge to `main` builds the `linux/amd64`
image and pushes it to ECR, tagged with the commit SHA. GitHub stores no AWS keys.

By the end you should be able to explain, without notes:

- How a workflow, its jobs, steps and runners fit together, and what triggers each one
- How a service container gives a job a real Postgres to test against
- How GitHub Actions gets short-lived AWS credentials through OIDC, and why that beats access keys
- How a role's trust policy limits which repository and branch may assume it
- Why third-party actions are pinned to commit SHAs, and what immutable image tags protect against
- How branch protection turns CI from a suggestion into a gate

## Final pipeline

```
 Pull request ──> [checks] ruff, pyright, pytest (+ Postgres service container)
                      │
                      └─ must pass before the PR can merge (branch protection)

 Merge to main ──> [checks] ──> [build-and-push]
                                   1. request an OIDC token from GitHub
                                   2. AssumeRoleWithWebIdentity -> notes-app-github-ci
                                      (trust: repo dhrroovv/singularity, branch main only)
                                   3. log in to ECR
                                   4. buildx --platform linux/amd64 --provenance=false
                                   5. push notes-app:<sha> (tags immutable)

 AWS (ap-south-1): OIDC provider token.actions.githubusercontent.com
                   IAM role notes-app-github-ci (push to the notes-app repo only)
                   ECR repo notes-app
```

No VPC, RDS or EC2 is needed in this phase.

## Plan

### Step 1: Checks workflow (no AWS)

- Add a minimal pytest suite: `GET /health`, and a `POST /notes` then `GET /notes` round trip
  against a real Postgres
- Add `.github/workflows/ci.yml`, triggered on pull requests and pushes to `main`:
  set up `uv` (with its cache), `uv sync`, `ruff check`, `ruff format --check`, `pyright`,
  `alembic upgrade head`, then `pytest`
- Run Postgres 16 as a service container with a health check, the same way `compose.yaml` does
  Done when: a pull request shows a green check, and the job log shows every step.

### Step 2: Protect `main`

- Require the checks job to pass before a pull request can merge
- From here on, work on branches and open pull requests instead of pushing to `main`
  Done when: a pull request with a failing check cannot be merged.

### Step 3: AWS trust for GitHub (OIDC)

New script `infra/ci-access.sh`, safe to re-run, everything tagged `Project=notes-app`:

- Create the IAM OIDC identity provider for `token.actions.githubusercontent.com`
  (audience `sts.amazonaws.com`)
- Create role `notes-app-github-ci` whose trust policy allows `sts:AssumeRoleWithWebIdentity` only
  when the token's `sub` is
  `repo:dhrroovv@228370600/singularity@1470618568:ref:refs/heads/main` (the numbers are GitHub's
  permanent owner and repo IDs, which this repo includes in its tokens)
- Inline policy: `ecr:GetAuthorizationToken` on `*`, and on the `notes-app` repo only:
  `BatchCheckLayerAvailability`, `InitiateLayerUpload`, `UploadLayerPart`,
  `CompleteLayerUpload`, `PutImage`, `BatchGetImage`
- Recreate the ECR repo with `infra/registry.sh`, this time with tag immutability on and without
  pushing `latest` (an immutable tag cannot be pushed a second time)
- Store the role ARN as a repository variable (an ARN is not a secret)
- `teardown.sh` removes the role and the provider
  Done when: the provider and role exist, and nothing in GitHub holds an AWS key.

### Step 4: Build and push job

- Add a `build-and-push` job that runs only on pushes to `main`, after the checks job passes
- Give it `permissions: id-token: write, contents: read`, and nothing more
- Steps: `aws-actions/configure-aws-credentials` (assume the role through OIDC),
  `aws-actions/amazon-ecr-login`, `docker/setup-buildx-action`, then `docker/build-push-action`
  with `platforms: linux/amd64`, `provenance: false`, tag `<sha>`, and the GitHub Actions build
  cache
- Pin every third-party action to a full commit SHA, with the version in a comment
  Done when: merging a pull request produces `notes-app:<sha>` in ECR, pushed by the workflow.

### Step 5: Test and observe

- Read the workflow logs for each job and step, and find the assumed role session in CloudTrail
  (`AssumeRoleWithWebIdentity`)
- Check the image's tags, size and scan results in ECR
- Compare a cached build's duration with an uncached one

## Break it on purpose

For each, predict the failure first, then confirm it:

1. Open a pull request with a lint error. What blocks the merge, and where do you see why?
2. Remove `permissions: id-token: write` from the build job. What does the AWS credentials step
   say?
3. Run the build job from a branch other than `main`. How does the role's trust policy reject it?
4. Remove `ecr:PutImage` from the role. Compare the error with phase 1's `NoCredentials`.
5. Push the same SHA tag twice. What does tag immutability do?

## Cost and safety

- Close to $0. The OIDC provider and IAM role are free. ECR storage for at most 5 images (the
  lifecycle policy) is a few cents a month. GitHub Actions minutes are free for public repos.
- No AWS access keys anywhere: not in GitHub secrets, variables or the repo.
- The role can push to one repository only, and only from `main` of this repository.
- Pull requests from forks never get AWS credentials: the trust policy only accepts `main`.

## Progress checklist

- [x] pytest suite passes locally against Postgres
- [x] Checks workflow green on a pull request
- [x] `main` protected: failing checks block the merge (admin and the Claude app can bypass)
- [x] OIDC provider and `notes-app-github-ci` role created by `infra/ci-access.sh`
- [x] ECR repo recreated with immutable tags
- [x] Merge to `main` pushes `notes-app:<sha>` to ECR through OIDC, with no stored keys
- [ ] All five "break it" experiments done and noted below (1 and 5 done; 2 to 4 skipped)
- [ ] Teardown updated and tested (updated, not run)

## Notes / what broke

### Break it 1: lint error on a pull request

An unused `import os` failed `ruff check` with F401. The later steps (format, pyright, migration,
pytest) were skipped, because a step runs only if the earlier ones succeeded, so one failure can
hide others. The Postgres container was still stopped. The pull request showed as blocked; anyone
on the ruleset's bypass list can still merge it.

### Break it 5: same SHA tag twice

Rerunning the merge run succeeded. Every layer came from the cache, so the manifest digest was
identical and ECR still held one image. Immutability stops a tag from moving to a different digest,
not a repeat push of the same one. Without the cache a rebuild would likely differ and be rejected,
so the job now skips the build and push when the commit's tag already exists. Confirmed on a
rerun: both build steps were skipped and the job passed. The rejection itself was not observed.

### What else was observed

- CloudTrail recorded `AssumeRoleWithWebIdentity` with this repo's `main` as the `sub`, from the
  runner's IP, with session name `GitHubActions`.
- The first pushed image was about 128 MB. The scan reported 2 critical and 7 high findings, all in
  Debian packages from the base image (`perl`, `glibc`, `util-linux`). The workflow does not read
  scan results, so findings do not block a push.
- Cached and uncached build times were not compared.

### State left in AWS

The OIDC provider, the `notes-app-github-ci` role and the empty ECR repo remain; the images were
deleted to avoid storage cost. To push one again, merge a pull request, or rerun the latest run on
`main` (GitHub allows reruns for 30 days).
