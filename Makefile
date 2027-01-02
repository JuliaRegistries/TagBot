.PHONY: test test-docker publish build-ApiFunction build-ReportsFunction

build-ApiFunction build-ReportsFunction:
	docker build --platform linux/arm64 --target lambda --output $(ARTIFACTS_DIR) .

test:
	julia --project=julia -e 'using Pkg; Pkg.test()'

test-docker:
	./bin/test-docker.sh

publish:
	julia bin/publish.jl
