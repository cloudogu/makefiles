##@ Releases

# This makefile holds the dogu-release target for starting a new dogu release

.PHONY: dogu-release
dogu-release: $(BINARY_JQ) ## Start a dogu release
	PATH="$(UTILITY_BIN_PATH):$$PATH" build/make/release.sh dogu "${FIXED_CVE_LIST}" $(DRY_RUN)

.PHONY: node-release
node-release: $(BINARY_JQ) ## Start a node package release
	PATH="$(UTILITY_BIN_PATH):$$PATH" build/make/release.sh node-pkg

.PHONY: go-release
go-release: $(BINARY_JQ) ## Start a go tool release
	PATH="$(UTILITY_BIN_PATH):$$PATH" build/make/release.sh go-tool

.PHONY: image-release
image-release: $(BINARY_JQ) ## Start a go tool release
	PATH="$(UTILITY_BIN_PATH):$$PATH" build/make/release.sh image

.PHONY: dogu-cve-release
dogu-cve-release: $(BINARY_JQ) ## Start a dogu release of a new build if the local build fixes critical CVEs
	@PATH="$(UTILITY_BIN_PATH):$$PATH" bash -c "build/make/release_cve.sh \"${REGISTRY_USERNAME}\" \"${REGISTRY_PASSWORD}\" \"${TRIVY_IMAGE_SCAN_FLAGS}\" \"${DRY_RUN}\" \"${CVE_SEVERITY}\""
