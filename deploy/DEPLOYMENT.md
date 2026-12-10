# Deployment guide: insurance-graphql-gateway

How the GraphQL gateway (Apollo Router) is deployed to the dev environment on AWS. It is the **only public service** of the platform: it listens on port 80 of the platform's EC2 instance and routes each subgraph to the internal services by their ECS Service Connect names.

The platform (cluster, instance, database, roles) belongs to **insurance-platform-infrastructure**.
That repository also performed this service's first deployment. This repository owns its own
**task definition** and deploys new versions **on its own**, without touching other services.

```
Internet ──► http://<elastic-ip>:80/graphql
                 │
             gateway  (Apollo Router :4000, host port 80)
                 ├──► http://identity:8080/graphql   (internal, Service Connect)
                 └──► http://customer:8080/graphql   (internal, Service Connect)
```

## 1. How it works

| File | Role |
|---|---|
| `deploy/service.yaml` | Settings that are the same in every environment: name, port, memory, entry point |
| `deploy/environments/dev.yaml` | Settings for `dev`, deep-merged over `service.yaml`: region, cluster, environment variables, secrets |
| `.github/workflows/ci.yml` | Checks supergraph, router config and image; gate for Deploy |
| `.github/workflows/deploy.yml` | Runs after CI succeeds on `main`; calls the platform's reusable workflow `deploy-service.yml` |
| `Dockerfile`, `.dockerignore` | Deployable image: Apollo Router with `router/router.yaml` and `supergraph/supergraph.graphql` built in |

On a deploy, the platform's `scripts/deploy-service.sh`:

1. merges the two yaml files;
2. renders an ECS task definition from them (family `insurance-dev-gateway`);
3. replaces `{{ssm:...}}` with values published by the infrastructure;
4. builds the image for `linux/amd64`, tagged with the commit SHA, and pushes it to ECR `insurance/gateway`;
5. updates the ECS service `gateway` in cluster `insurance-dev` and waits until it is stable.

It fails if the new version does not become healthy. The ECS circuit breaker then rolls the service back
to the previous version.

`{{ssm:/insurance/...}}` values come from SSM parameters written by the infrastructure. Secrets in yaml are
**ARNs only**: ECS injects the values when the container starts. Never put a secret value in these files.

## 2. Prerequisites

- The infrastructure is deployed, including the stack `Insurance-dev-Gateway`. That stack created this
  service's ECS service, roles, log group, and the deploy role `insurance-dev-deploy-gateway`.
- Identity and Customer are deployed from their repositories. The router starts without them, but every request fails until they are up.
- Repository variable `AWS_ACCOUNT_ID` (Settings → Secrets and variables → Actions → Variables).

## 3. Set up

Add the files from the [appendix](#appendix-source-files) to this repository and push them to `main`.

The image runs the router **without `--dev`**, so introspection, Sandbox and subgraph error details stay off as `router/router.yaml` intends. Local `docker compose` keeps `--dev`.

Check the image locally before the first deploy:

```bash
docker build -t gateway-test .
docker run --rm -p 4000:4000 -p 8088:8088 \
  -e IDENTITY_SUBGRAPH_URL=http://host.docker.internal:5007/graphql \
  -e CUSTOMER_SUBGRAPH_URL=http://host.docker.internal:5001/graphql \
  gateway-test
curl -fsS http://localhost:8088/health
```

## 4. Deploy

**Automatically:** every push to `main` runs **CI** (`.github/workflows/ci.yml`): `make check` (supergraph up to date), `make validate` (router config), and an image build with a `/health` smoke test. When CI succeeds, **Deploy** runs on exactly the commit CI checked. Pull requests run CI only.

**By hand from GitHub:** Actions → **Deploy** → Run workflow (on `main`).

**From a workstation** (needs Docker running, `jq`, and `yq` v4). Check out
`insurance-platform-infrastructure` next to this repository, then run:

```bash
# Preview the task definition (no build, no AWS changes)
RENDER_ONLY=1 ../insurance-platform-infrastructure/scripts/deploy-service.sh . dev

# Deploy. The working tree must be clean, because the image tag is the commit SHA.
../insurance-platform-infrastructure/scripts/deploy-service.sh . dev
```

## 5. Verify

```bash
aws ecs describe-services --cluster insurance-dev --services gateway \
  --query "services[0].deployments[0].[taskDefinition,rolloutState,runningCount]" --output table
aws logs tail /insurance/dev/gateway --since 10m
```

```bash
IP=$(aws ssm get-parameter --name /insurance/dev/platform/public-ip --query Parameter.Value --output text)
curl -s http://$IP/graphql -H 'content-type: application/json' -d '{"query":"{ __typename }"}'
```

## 6. Changing the deployment

| Change | Where |
|---|---|
| Memory | `container.memoryReservationMiB` / `memoryLimitMiB` in `deploy/service.yaml`. The instance is shared, so check the other services' reservations. |
| Environment variable | `container.environment` in `deploy/environments/dev.yaml`, or in `service.yaml` if it is the same everywhere |
| Secret | `container.secrets` in `deploy/environments/dev.yaml`. The secret must first be created **and granted** to this service in the infrastructure. |
| Subgraph URL, CORS origin | `container.environment` in `deploy/environments/dev.yaml` |
| Router config or supergraph | `router/router.yaml`, `supergraph/` (then push: they are baked into the image) |

Desired count, Service Connect name and public port are ECS **service** settings. They belong to the
infrastructure, not to this repository.

## 7. Notes

### Routing: gateway outside, services inside

- `deploy/environments/dev.yaml` maps each subgraph to an internal URL: `IDENTITY_SUBGRAPH_URL`, `CUSTOMER_SUBGRAPH_URL`. `router/router.yaml` reads them in `override_subgraph_url`, so the `routing_url` in the supergraph (`host.docker.internal`, for local runs) is never used on AWS.
- The names `identity` and `customer` are ECS Service Connect aliases, created by the infrastructure's service stacks. They resolve only inside the cluster. Neither service has a public port.
- Only the gateway is published: `container.hostPort: 80`. It must equal `gateway.publicPort` in the infrastructure config, which is the port its security group opens.
- CORS: `FRONTEND_ORIGIN` must be the deployed frontend's origin once it exists.

### Adding a subgraph

1. Infrastructure: add a service stack for it (`PlatformService` with `exposeInternally: true`). This creates the Service Connect name, for example `policy`.
2. Here: add it to `config/development.yaml`, then run `make compose`. Add it to `override_subgraph_url` in `router/router.yaml` (for example `policy: ${env.POLICY_SUBGRAPH_URL}`). Add `POLICY_SUBGRAPH_URL: http://policy:8080/graphql` to `deploy/environments/dev.yaml`.
3. Deploy the new service first, then the gateway.

### Other notes

- **Downtime on deploy**: the old and new router cannot both hold port 80 on one instance. ECS stops the old task first, so expect a few seconds of downtime per gateway deploy.
- **No HTTPS** in dev. The gateway is plain HTTP on port 80.
- The router passes `Authorization` through and does not validate it. Each service validates tokens itself.

---

## Appendix: source files

### `Dockerfile`

```dockerfile
# syntax=docker/dockerfile:1

# Deployable gateway image: Apollo Router with this repository's config and composed supergraph baked in.
# Subgraph URLs and the CORS origin come from environment variables (see router/router.yaml):
# docker-compose sets them locally, the ECS task definition sets them on AWS.
#
# Rebuild after `make compose` changes supergraph/supergraph.graphql.
ARG ROUTER_VERSION=v2.19.1
FROM ghcr.io/apollographql/router:${ROUTER_VERSION}

COPY router/router.yaml /dist/config/router.yaml
COPY supergraph/supergraph.graphql /dist/schema/supergraph.graphql

ENV APOLLO_TELEMETRY_DISABLED=true

# 4000 GraphQL, 8088 health check, 9090 Prometheus metrics
EXPOSE 4000 8088 9090

# Production mode: no --dev, so introspection, Sandbox and subgraph error details stay off.
CMD ["--config", "/dist/config/router.yaml", "--supergraph", "/dist/schema/supergraph.graphql"]
```

### `.dockerignore`

```
*
!router/router.yaml
!supergraph/supergraph.graphql
```

### `deploy/service.yaml`

```yaml
# Deployment descriptor of insurance-graphql-gateway (project metadata, not a CloudFormation template).
#
# insurance-platform-infrastructure/scripts/deploy-service.sh turns this file, with
# environments/<env>.yaml merged over it, into an ECS task definition and deploys it to the ECS service
# that the infrastructure created (stack Insurance-<env>-Gateway). Run by .github/workflows/deploy.yml.
#
# The image (see ../Dockerfile) carries router/router.yaml and supergraph/supergraph.graphql.
service:
  name: gateway
  repository: insurance-graphql-gateway
  healthCheckPath: /health # on port 8088, not published

ecs:
  service: gateway
  ecrRepository: insurance/gateway

container:
  port: 4000 # supergraph.listen in router/router.yaml
  memoryReservationMiB: 256
  memoryLimitMiB: 512
  environment:
    APOLLO_TELEMETRY_DISABLED: "true"
```

### `deploy/environments/dev.yaml`

```yaml
# dev environment, merged over ../service.yaml.
#
#   Internet ──► http://<public-ip>:80 ──► gateway (Apollo Router, :4000)
#                                             ├──► http://identity:8080/graphql
#                                             └──► http://customer:8080/graphql
#
# The gateway is the only service published outside: hostPort 80 on the ECS instance (open in its security
# group). Identity and Customer have no public port; the gateway reaches them by their ECS Service Connect
# names. Each URL below fills override_subgraph_url in router/router.yaml, so the supergraph's routing_url
# (host.docker.internal, for local runs) is never used here.
#
# Adding a subgraph: expose it in the infrastructure (Service Connect name), add it to
# config/<env>.yaml + `make compose`, to override_subgraph_url in router/router.yaml, and here.
region: ap-southeast-1

ecs:
  cluster: insurance-dev

container:
  hostPort: 80 # must equal gateway.publicPort in the infrastructure's config (the port its security group opens)
  environment:
    IDENTITY_SUBGRAPH_URL: http://identity:8080/graphql
    CUSTOMER_SUBGRAPH_URL: http://customer:8080/graphql
    # Browser origin allowed by CORS. Set it to the deployed frontend's URL once it exists.
    FRONTEND_ORIGIN: http://localhost:3000
```

### `.github/workflows/deploy.yml`

```yaml
name: Deploy

# Deploys this service on its own: builds the image, renders deploy/service.yaml +
# deploy/environments/dev.yaml into an ECS task definition, and updates this service's ECS service.
# The steps live in insurance-platform-infrastructure (reusable workflow + scripts/deploy-service.sh).
#
# Setup (once): repository variable AWS_ACCOUNT_ID. The infrastructure stack for this service must be
# deployed first: it creates the ECS service and the deploy role this workflow assumes.
on:
  push:
    branches: [main]
  workflow_dispatch:

permissions:
  contents: read
  id-token: write # GitHub OIDC -> AWS

jobs:
  deploy-dev:
    uses: binhln95/insurance-platform-infrastructure/.github/workflows/deploy-service.yml@main
    with:
      environment: dev
      aws-account-id: ${{ vars.AWS_ACCOUNT_ID }}
      ref: ${{ github.sha }}
```
