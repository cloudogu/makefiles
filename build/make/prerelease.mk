# used to create switch the dogu to a prerelease namespace
# e.g. official/usermgmt -> prerelease_official/usermgmt

.PHONY: prerelease_namespace
prerelease_namespace: $(BINARY_JQ)
	PATH="$(UTILITY_BIN_PATH):$$PATH" build/make/prerelease.sh prerelease_namespace