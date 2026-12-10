##@ Renovate

# Files that contain <PREFIX>_URL/<PREFIX>_CHECKSUM pairs, see docs/development/renovate-dockerfile-checksums.md
CHECKSUM_FILES?=Dockerfile

.PHONY: update-dockerfile-checksums
update-dockerfile-checksums: ## Update the sha256 checksums of downloads whose resolved URL changed since the last commit
	@build/make/renovate.sh update-dockerfile-checksums $(CHECKSUM_FILES)
