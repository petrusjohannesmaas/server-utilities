SHELL := bash
PREFIX ?= /usr/local
LIBDIR = $(DESTDIR)$(PREFIX)/lib/server-utils
BINDIR = $(DESTDIR)$(PREFIX)/bin

SCRIPTS := $(shell find . -type f \( -name '*.sh' -o -name 'server-utils' \) \
	-not -path './.git/*' -not -path './var/*' -not -path './examples/*' | sort)

.PHONY: all check lint test install uninstall help

all: check

help:
	@printf 'Targets:\n'
	@printf '  check     Syntax-check every script with bash -n\n'
	@printf '  lint      Run shellcheck on every script\n'
	@printf '  test      Run the test suite (includes check)\n'
	@printf '  install   Install under PREFIX (default: /usr/local)\n'
	@printf '  uninstall Remove an installed copy\n'

check:
	@for script in $(SCRIPTS); do \
		bash -n "$$script" || exit 1; \
	done
	@printf 'syntax: %s script(s) OK\n' "$(words $(SCRIPTS))"

lint:
	shellcheck -x $(SCRIPTS)

test: check
	bash tests/run.sh

install:
	install -d "$(LIBDIR)" "$(BINDIR)"
	cp -a bin backup benchmarking deployment examples maintenance monitoring network security shared "$(LIBDIR)/"
	install -d "$(LIBDIR)/etc"
	install -m 644 etc/server-utils.conf.example etc/sync.conf.example "$(LIBDIR)/etc/"
	install -m 644 README.md LICENSE "$(LIBDIR)/"
	ln -sfn "$(PREFIX)/lib/server-utils/bin/server-utils" "$(BINDIR)/server-utils"
	@printf 'installed server-utils in %s\n' "$(LIBDIR)"

uninstall:
	rm -rf -- "$(LIBDIR)"
	rm -f -- "$(BINDIR)/server-utils"
