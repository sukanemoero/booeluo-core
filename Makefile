.PHONY: build up down restart status logs test
.DEFAULT_GOAL := status

build up down restart status logs test:
	@./scripts/core-lifecycle $@
