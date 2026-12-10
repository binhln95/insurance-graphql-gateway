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
