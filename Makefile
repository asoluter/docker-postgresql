.PHONY: all build release publish-version publish docker-push update-version

VERSION ?= $(shell cat VERSION)
MAJOR ?= $(shell cat VERSION | cut -d. -f1)
IMAGE ?= asoluter/postgresql

all: build

build:
	@docker build --tag=$(IMAGE):latest .

release:
	@docker build --pull --no-cache --build-arg PG_VERSION=$(MAJOR) --tag=$(IMAGE):$(VERSION) --tag=$(IMAGE):$(MAJOR) --tag=$(IMAGE):latest .

publish-version: release
	@docker push $(IMAGE):$(VERSION)

publish: release
	@docker push $(IMAGE):$(VERSION)
	@docker push $(IMAGE):$(MAJOR)
	@docker push $(IMAGE):latest

docker-push: publish

update-version:
	@./scripts/update-version.sh $(VERSION)
