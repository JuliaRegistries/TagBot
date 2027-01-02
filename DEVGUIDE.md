# TagBot Developer Guide

> **For AI Agents**: This document serves as both DEVGUIDE.md and AGENTS.md (symlinked).

## Table of Contents

1. [Overview](#overview)
2. [Architecture](#architecture)
3. [Special Features](#special-features)
4. [Error Handling](#error-handling)
5. [Release Process](#release-process)
6. [Deploying the Web Service](#deploying-the-web-service)
7. [Agent Guidelines](#agent-guidelines)

---

## Overview

TagBot automatically creates Git tags and GitHub releases for Julia packages when they are registered in a Julia registry (typically [General](https://github.com/JuliaRegistries/General)).

**Flow**: Package registered → TagBot queries registry for tree-sha1 → finds matching commit → creates tag + release.

---

## Architecture

TagBot has three components:

| Component | Location | Purpose |
|-----------|----------|---------|
| GitHub Action | `julia/` | Main functionality, runs in Docker |
| Local CLI | `julia/src/local.jl` | Manual usage outside GitHub Actions |
| Web Service | `julia/src/web.jl` | Error reporting API on AWS Lambda (julia-tagbot.com) |

All three are the same program, written in Julia.

### File Structure

```
julia/
├── Project.toml, Manifest.toml
├── juliac/               # Version of the compiler
├── python.sh             # The image's `python` command, see below
├── bootstrap             # Starts the web service on AWS Lambda
├── src/
│   ├── TagBot.jl         # Entrypoint
│   ├── action.jl         # The action: reads the inputs and releases all new versions
│   ├── local.jl          # Command line interface
│   ├── registry.jl       # Finds new versions and their commits
│   ├── release.jl        # Creates releases, merges release branches
│   ├── changelog.jl      # Data for changelog templates, GitHub's generated notes
│   ├── conventional.jl   # Changelogs from conventional commits
│   ├── web.jl            # Web service
│   ├── report.jl         # Error reports and issues for manual intervention
│   ├── repo.jl           # Configuration, tags and other data of the repository
│   ├── git.jl, keys.jl   # Git commands, SSH and GPG keys
│   ├── host.jl, http.jl  # GitHub and GitLab APIs, requests with retries
│   └── ...
└── test/                 # Tests of helper functions
bin/publish.jl            # Publishes a release
test/conformance/         # Tests of the whole program
```

### The Julia Program

- It is compiled with `juliac --trim`, see `Dockerfile`. The compiler rejects calls that it can't resolve, so values from JSON, TOML and templates are narrowed with `isa`. It doesn't report calls that always fail; [JET.jl](https://github.com/aviatesk/JET.jl) does.
- TagBot used to be written in Python. `julia/python.sh` is the image's `python` command, so that `python -m tagbot.local` keeps working.
- Changelog templates are Jinja templates. [JinjaTemplates.jl](https://github.com/IanButterworth/JinjaTemplates.jl) renders them, and gives a clear error for the features that it doesn't support.

---

## Special Features

**Subpackages**: For monorepos with `subdir` input, tag format is `SubPkgA-v1.0.0`.

**Private registries**: With `registry_ssh` input, the registry is cloned via SSH instead of the API.

**GitLab support**: Only tags can be created, not releases.

**SSH keys**: Used when `GITHUB_TOKEN` can't push (e.g. protected branches, workflow files).

**GPG signing**: Optional tag signing via the `gpg` input.

---

## Error Handling

Errors are classified as expected (`Abort`), transient (network/5xx), or reportable. Reportable errors are POSTed to `julia-tagbot.com/report`, where the web service deduplicates by stacktrace similarity and creates/updates issues in [TagBotErrorReports](https://github.com/JuliaRegistries/TagBotErrorReports).

When auto-tagging fails due to workflow file changes or other manual intervention requirements, TagBot creates an issue with ready-to-run commands.

---

## Release Process

### Creating a TagBot Release

1. Merge PRs to master
2. Go to [publish.yml workflow](https://github.com/JuliaRegistries/TagBot/actions/workflows/publish.yml)
3. Run with desired version bump (major/minor/patch) and approve the `production` environment gate
4. The workflow builds and pushes the versioned Docker image, commits the version bump to master, creates the Git tag and GitHub release, pushes floating Docker tags (`latest`, `{major}`, `{major}.{minor}`), and commits updated SHA pins to `example.yml`, `README.md`, and other doc files

### Release Credentials

- `SSH_KEY`: private half of this repo's only write deploy key. It pushes to master and moves the `v*` and `latest` tags, which a tag ruleset blocks for everyone else.
- `GPG_SIGNING_KEY`: signs the release commits.
- Docker images are pushed with the workflow's `GITHUB_TOKEN`. This needs the TagBot repo to have the Write role under "Manage Actions access" in the container package's settings. That role covers every workflow in the repo, so image pushes are not limited to approved releases.

Keep these secrets in the `production` environment, not at repository level, where any workflow on any branch can read them. Don't add other write deploy keys: the ruleset bypass applies to all of them.

---

## Deploying the Web Service

The web service runs on AWS Lambda via AWS SAM.

### Prerequisites

- AWS SAM CLI (`brew install aws-sam-cli`)
- AWS credentials with the AdministratorAccess role (PowerUserAccess lacks `iam:GetRole`, so the deploy rolls back)
- Docker with buildx, to compile the program. The functions run on arm64, so this is slow on other machines

### Setup

```bash
aws configure --profile julia_tagbot        # region: us-east-1, for logs and checks
aws configure --profile julia_tagbot_admin  # region: us-east-1, for deploys
```

### Deployment

```bash
# Production (with custom domain julia-tagbot.com)
sam build && sam deploy --config-env prod \
  --parameter-overrides "TagbotCommit=$(git rev-parse HEAD)" \
  --profile julia_tagbot_admin

# Dev
sam build && sam deploy \
  --parameter-overrides "TagbotCommit=$(git rev-parse HEAD)" \
  --profile julia_tagbot_admin
```

Both functions are the same program on the `provided.al2023` runtime, and `Handler` in `template.yaml` selects what it does. To try the result of `sam build` in an imitation of Lambda, run `./bin/test-lambda.sh`.

### Configuration

| File | Purpose |
|------|---------|
| `template.yaml` | SAM template: Lambda functions, API Gateway, IAM |
| `samconfig.toml` | Deploy config per environment |

**Parameters** (in template.yaml, pass via `--parameter-overrides`):
- `GithubTokenParam` - SSM parameter name for the GitHub token (default: `/tagbot/github-token`)
- `TagbotRepo` - Main repo (default: JuliaRegistries/TagBot)
- `TagbotIssuesRepo` - Error reports repo (default: JuliaRegistries/TagBotErrorReports)
- `TagbotCommit` - Git commit SHA shown on index page (default: unknown)

The GitHub token is stored in SSM Parameter Store as a SecureString at `/tagbot/github-token` and read at runtime by the reports Lambda.

### Troubleshooting

**Stale cached state**: Try `rm -rf .aws-sam/` and rebuild.

### Checking Logs

Log group names include CloudFormation-generated suffixes. Discover them first:

```bash
aws logs describe-log-groups --profile julia_tagbot --region us-east-1 \
  --log-group-name-prefix /aws/lambda/TagBotWeb-prod \
  --query 'logGroups[*].logGroupName' --output text
```

Then query with the actual names:

```bash
# Recent API function logs (last 5 min)
aws logs filter-log-events --profile julia_tagbot --region us-east-1 \
  --log-group-name /aws/lambda/TagBotWeb-prod-ApiFunction-XXXX \
  --start-time $(($(date +%s) * 1000 - 300000)) \
  --query 'events[*].message' --output text

# Reports function logs
aws logs filter-log-events --profile julia_tagbot --region us-east-1 \
  --log-group-name /aws/lambda/TagBotWeb-prod-ReportsFunction-XXXX \
  --start-time $(($(date +%s) * 1000 - 300000)) \
  --query 'events[*].message' --output text
```

Or view in [AWS Console](https://console.aws.amazon.com/cloudwatch/home?region=us-east-1#logsV2:log-groups).

### Updating the GitHub Token

The reports Lambda reads the GitHub PAT from SSM at runtime and caches it globally. After updating the token, you must force a cold start:

```bash
# Update the token
aws ssm put-parameter --profile julia_tagbot --region us-east-1 \
  --name /tagbot/github-token --type SecureString \
  --value "ghp_XXXXX" --overwrite

# Force cold start (updates description to invalidate warm instances)
aws lambda update-function-configuration --profile julia_tagbot --region us-east-1 \
  --function-name TagBotWeb-prod-ReportsFunction-XXXX \
  --description "Force cold start $(date +%s)"
```

---

## Agent Guidelines

### Quick Reference

| Item | Value |
|------|-------|
| Language | Julia 1.13 |
| Tests | `julia/test/`, `test/conformance/` |
| Package Manager | Pkg (`julia/Project.toml`) |

### Coding Conventions

**Logging**:
- Use `log_info`, `log_warning` etc., or `web_log` in the web service
- Never log secrets (use `sanitize`)

### Design Principles

1. **YAGNI** - Don't add features "just in case"
2. **KISS** - Simple over clever
3. **DRY** - Use caching for repeated operations
4. **SRP** - Each method does one thing

### Testing

**Conformance tests** (`test/conformance/`) run TagBot as a program against a local imitation of GitHub and AWS and real git repositories, and compare the results with recorded ones. Those of the action were mostly recorded with the Python version, so a change in them can be a change for users.

```bash
# Build the image and run them in it
make test-docker

# Run some of them
./bin/test-docker.sh first_release gpg

# Record new results after an intended change
TAGBOT_RECORD=1 make test-docker

# Test helper functions
make test
```

### What NOT to Do

- ❌ Print statements (use the logging functions)
- ❌ API calls in loops without caching
- ❌ Store secrets longer than necessary

### Checklist

- [ ] Understand the data flow
- [ ] Check if caching exists for your use case
- [ ] Write tests
- [ ] Run `make test` and `make test-docker`
- [ ] Update DEVGUIDE.md if architecture changes
