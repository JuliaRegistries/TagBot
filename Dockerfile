FROM julia:1.13.5-trixie@sha256:a3e5e489040e66658cbd27708daeefc0643274fa8524d925540708b35156bc54 AS builder

RUN apt-get update && apt-get install -y --no-install-recommends binutils gcc libc6-dev
COPY julia/juliac /juliac
RUN julia --project=/juliac -e 'using Pkg; Pkg.instantiate()'

WORKDIR /build/julia
COPY julia/Project.toml julia/Manifest.toml ./
# Without the source code, so that changes to it don't download the packages again.
RUN JULIA_PKG_PRECOMPILE_AUTO=0 julia --project=. -e 'using Pkg; Pkg.instantiate()'
COPY action.yml ./
COPY julia/src src
RUN julia --project=/juliac -e 'using JuliaC; JuliaC.main(ARGS)' -- \
    --output-exe tagbot --bundle /opt/tagbot --trim=safe --experimental \
    --cpu-target generic .
# Error reports use this to name the functions that an error passed through.
RUN nm --defined-only --print-size /opt/tagbot/bin/tagbot | grep ' [tT] julia_' | sort \
    > /opt/tagbot/bin/tagbot.sym
RUN find /opt/tagbot -type f \( -name '*.so*' -o -name tagbot \) -exec strip --strip-unneeded {} +

# The files for AWS Lambda.
FROM scratch AS lambda
COPY --from=builder /opt/tagbot /
COPY julia/bootstrap /

FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0 AS action
LABEL org.opencontainers.image.source="https://github.com/JuliaRegistries/TagBot"
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates git gpg gpg-agent openssh-client \
    && rm -rf /var/lib/apt/lists/*
COPY --from=builder /opt/tagbot /opt/tagbot
# Commands like `python -m tagbot.local` have to keep working.
COPY julia/python.sh /usr/local/bin/python
RUN ln -s python /usr/local/bin/tagbot
CMD ["tagbot"]

# The image with what its tests need.
FROM action AS test
RUN apt-get update && apt-get install -y --no-install-recommends openssl
COPY --from=builder /usr/local/julia /usr/local/julia
RUN ln -s /usr/local/julia/bin/julia /usr/local/bin/julia
COPY test/conformance/Project.toml test/conformance/Manifest.toml /repo/test/conformance/
RUN julia --project=/repo/test/conformance -e 'using Pkg; Pkg.instantiate()'
COPY action.yml /repo/
COPY test/conformance /repo/test/conformance
CMD ["julia", "--project=/repo/test/conformance", "/repo/test/conformance/runtests.jl"]

# Without another target, the image of the action is built.
FROM action
