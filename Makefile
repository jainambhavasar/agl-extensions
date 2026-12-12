AGL ?= ../agl
AGENT ?= $(AGL)/bin/agent
AGENT_SDK ?= $(abspath $(AGL)/sdk)
BUNDLE := agl-plugins.bundle
BUILTIN := session-manager plugin-manager
PLUGINS := $(wildcard plugins/*/manifest)

.PHONY: all
all:
	$(MAKE) -C "$(AGL)" agent
	@set -eu; stage=$$(mktemp -d .stage.XXXXXX); \
	trap 'rm -rf "$$stage"' EXIT; \
	mkdir "$$stage/plugins"; cp bundle "$$stage/"; \
	for manifest in $(PLUGINS); do \
		dir="$${manifest%/manifest}"; \
		AGENT_SDK="$(AGENT_SDK)" "$(AGENT)" plugin build "$$dir" --targets=all --unsigned --small; \
		cp "$$dir"/*.plugin "$$stage/plugins/"; \
	done; \
	for p in $(BUILTIN); do cp "$(AGL)/plugins/$$p/agl.$$p.plugin" "$$stage/plugins/"; done; \
	"$(AGENT)" plugin bundle "$$stage" -o $(BUNDLE)
