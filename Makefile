.PHONY: all build release update-version \
	docker-push-version docker-push-major docker-push-latest \
	publish-version publish-major publish-latest

# Keep `release` ahead of the pushes even when run with -j
.NOTPARALLEL:

VERSION ?= $(shell cat VERSION)
MAJOR ?= $(shell cat VERSION | cut -d. -f1)
IMAGE ?= asoluter/postgresql

all: build

build:
	@docker build --tag=$(IMAGE):latest .

release:
	@docker build --pull --no-cache --build-arg PG_VERSION=$(MAJOR) --tag=$(IMAGE):$(VERSION) --tag=$(IMAGE):$(MAJOR) --tag=$(IMAGE):latest .

docker-push-version:
	@docker push $(IMAGE):$(VERSION)

docker-push-major: docker-push-version
	@docker push $(IMAGE):$(MAJOR)

docker-push-latest: docker-push-major
	@docker push $(IMAGE):latest

publish-version: release docker-push-version

publish-major: release docker-push-major

publish-latest: release docker-push-latest

update-version:
	@./scripts/update-version.sh $(VERSION)
