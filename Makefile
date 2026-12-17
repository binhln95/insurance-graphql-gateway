ENV           ?= development
ROVER         := npx -y @apollo/rover@latest
ROVER_ENV     := APOLLO_ELV2_LICENSE=accept APOLLO_TELEMETRY_DISABLED=1
ROUTER_IMAGE  := ghcr.io/apollographql/router:v2.19.1
SUPERGRAPH    := supergraph/supergraph.graphql

.PHONY: help compose sync check validate up down logs health smoke-auth

# Default introspection URL per subgraph (host ports from config/development.yaml)
introspect-identity: URL ?= http://localhost:5007/graphql
introspect-customer: URL ?= http://localhost:5001/graphql
introspect-product: URL ?= http://localhost:5002/graphql
introspect-quotation: URL ?= http://localhost:5003/graphql
introspect-underwriting: URL ?= http://localhost:5004/graphql
introspect-policy: URL ?= http://localhost:5005/graphql
introspect-billing: URL ?= http://localhost:5006/graphql
introspect-claims: URL ?= http://localhost:5008/graphql

help: ## List targets
	@grep -E '^[a-z%-]+:.*##' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  %-12s %s\n", $$1, $$2}'

compose: ## Compose the supergraph schema from config/$(ENV).yaml
	$(ROVER_ENV) $(ROVER) supergraph compose --config config/$(ENV).yaml --output $(SUPERGRAPH)

introspect-%: ## Snapshot a running subgraph's SDL, e.g. make introspect-identity URL=http://localhost:5007/graphql
	$(ROVER_ENV) $(ROVER) subgraph introspect $(URL) --output subgraphs/$*.graphql

sync: introspect-identity introspect-customer introspect-product introspect-quotation introspect-underwriting introspect-policy introspect-billing introspect-claims compose ## Re-snapshot every running subgraph and recompose (router hot-reloads)

check: compose ## Fail if the committed supergraph is out of date (for CI)
	git diff --exit-code -- $(SUPERGRAPH)

# Placeholder values so ${env.*} in router.yaml expands; only the shape is checked.
VALIDATE_ENV  := -e IDENTITY_SUBGRAPH_URL=http://validate.local/graphql \
                 -e CUSTOMER_SUBGRAPH_URL=http://validate.local/graphql \
                 -e PRODUCT_SUBGRAPH_URL=http://validate.local/graphql \
                 -e QUOTATION_SUBGRAPH_URL=http://validate.local/graphql \
                 -e UNDERWRITING_SUBGRAPH_URL=http://validate.local/graphql \
                 -e POLICY_SUBGRAPH_URL=http://validate.local/graphql \
                 -e BILLING_SUBGRAPH_URL=http://validate.local/graphql \
                 -e CLAIMS_SUBGRAPH_URL=http://validate.local/graphql

validate: ## Validate router/router.yaml against the router version in use
	docker run --rm $(VALIDATE_ENV) -v $(CURDIR)/router:/cfg:ro $(ROUTER_IMAGE) config validate /cfg/router.yaml

up: ## Start Apollo Router
	docker compose up -d

down: ## Stop Apollo Router
	docker compose down

logs: ## Follow router logs
	docker compose logs -f router

health: ## Query the router health check
	curl -fsS http://localhost:8088/health && echo

smoke-auth: ## End-to-end JWT check via the gateway (needs SMOKE_EMAIL, SMOKE_PASSWORD)
	@./scripts/smoke-auth.sh
