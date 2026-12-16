FROM julia:1.13.5-trixie AS builder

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
RUN nm --defined-only /opt/tagbot/bin/tagbot | grep ' [tT] julia_' | sort \
    > /opt/tagbot/bin/tagbot.sym

FROM debian:trixie-slim
LABEL org.opencontainers.image.source="https://github.com/JuliaRegistries/TagBot"
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates git gnupg openssh-client \
    && rm -rf /var/lib/apt/lists/*
COPY --from=builder /opt/tagbot /opt/tagbot
# Commands like `python -m tagbot.local` have to keep working.
COPY julia/python.sh /usr/local/bin/python
RUN ln -s python /usr/local/bin/tagbot
CMD ["tagbot"]
