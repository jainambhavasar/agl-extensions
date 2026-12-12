AGL ?= ../agl
AGENT ?= $(AGL)/bin/agent
AGENT_SDK ?= $(abspath $(AGL)/sdk)
BUNDLE := agl-extensions.bundle
PLUGINS := $(wildcard plugins/*/manifest)

.PHONY: all
all:
	@set -eu; for manifest in $(PLUGINS); do \
		AGENT_SDK="$(AGENT_SDK)" "$(AGENT)" plugin build "$${manifest%/manifest}" --targets=all --unsigned --small; \
	done
	"$(AGENT)" plugin bundle . -o $(BUNDLE)
