SEVERITIES = HIGH,CRITICAL

BUILDDIR ?= $(CURDIR)/build

UNAME_M = $(shell uname -m)
ifndef TARGET_PLATFORMS
	ifeq ($(UNAME_M), x86_64)
		TARGET_PLATFORMS:=linux/amd64
	else ifeq ($(UNAME_M), aarch64)
		TARGET_PLATFORMS:=linux/arm64
	else 
		TARGET_PLATFORMS:=linux/$(UNAME_M)
	endif
endif


BUILD_META=-build$(shell date +%Y%m%d)

TAG ?= ${GITHUB_ACTION_TAG}

ifeq ($(TAG),)
TAG := $(shell cat TAG)$(BUILD_META)
endif

REPO ?= rancher

IID_FILE_FLAG ?=
IID_FILE_PATH := $(word 2,$(IID_FILE_FLAG))

LABEL_ARGS = $(foreach label,$(META_LABELS),--label $(label))
IMAGES := cilium clustermesh-apiserver hubble-relay operator-aws operator-azure operator-generic
.DEFAULT_GOAL := image-build

ifeq (,$(filter %$(BUILD_META),$(TAG)))
$(error TAG $(TAG) needs to end with build metadata: $(BUILD_META))
endif

$(BUILDDIR):
	mkdir $(BUILDDIR)

.PHONY: images image-build image-scan push-image manifest-push
images:
	@printf '%s\n' $(IMAGES)

image-build: $(addprefix image-build-,$(IMAGES))
image-scan: $(addprefix image-scan-,$(IMAGES))
push-image: $(addprefix push-image-,$(IMAGES))
manifest-push: $(addprefix manifest-push-,$(IMAGES))

metadata = $(BUILDDIR)/$(1)-$(subst /,-,$(2)).json
image = $(REPO)/hardened-cilium-$(1)
target = $(if $(filter operator-%,$(1)),operator,$(1))-image
build_args = --pull --platform "$(TARGET_PLATFORMS)" --target "$(call target,$(1))" \
	--build-arg "TAG=$(TAG:$(BUILD_META)=)" --build-arg "COMPONENT=$(1)" --label "org.opencontainers.image.version=$(TAG)" \
	--label "org.opencontainers.image.source=https://github.com/rancher/image-build-cilium" $(LABEL_ARGS)

define image_targets
.PHONY: image-build-$(1)
image-build-$(1):
	docker buildx build $(call build_args,$(1)) --load -t "$(call image,$(1)):$(TAG)" .

.PHONY: image-scan-$(1)
image-scan-$(1):
	trivy image --platform "$(TARGET_PLATFORMS)" --severity $(SEVERITIES) --no-progress --ignore-unfixed "$(if $(SCAN_IMAGE),$(SCAN_IMAGE),$(call image,$(1)):$(TAG))"

.PHONY: push-image-$(1)
push-image-$(1):
	mkdir -p "$(BUILDDIR)"
	docker buildx build $(call build_args,$(1)) $(IID_FILE_FLAG) --sbom=true --provenance=mode=max \
		--output "type=image,name=$(call image,$(1)),push-by-digest=true,name-canonical=true,push=true" \
		--metadata-file "$(call metadata,$(1),$(TARGET_PLATFORMS))" .

.PHONY: manifest-push-$(1)
manifest-push-$(1):
	@set -eu; set --; \
	for arch in $(MULTI_ARCH); do \
		digest=$$$$(jq -er '."containerimage.digest" | select(test("^sha256:[a-f0-9]{64}$$$$"))' "$(BUILDDIR)/$(1)-linux-$$$$arch.json"); \
		set -- "$$$$@" "$(call image,$(1))@$$$$digest"; \
	done; \
	docker buildx imagetools create -t "$(call image,$(1)):$(TAG)" "$$$$@"; \
	if [ -n "$(IID_FILE_PATH)" ]; then \
		docker buildx imagetools inspect --format '{{json .Manifest}}' "$(call image,$(1)):$(TAG)" | jq -er .digest > "$(IID_FILE_PATH)"; \
	fi
endef

$(foreach component,$(IMAGES),$(eval $(call image_targets,$(component))))
