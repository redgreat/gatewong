FROM node:22-bookworm-slim AS web
WORKDIR /build/web
COPY web/package.json web/package-lock.json ./
RUN npm ci --no-audit
COPY web/ ./
RUN npm run build

FROM erlang:28.0.1 AS beam
WORKDIR /build
COPY rebar.config rebar.lock ./
COPY config/ config/
COPY src/ src/
COPY apps/ apps/
COPY priv/migrations/ priv/migrations/
COPY --from=web /build/web/dist/ priv/static/
# Listen on the container interface. The host controls port publication.
RUN sed -i 's/{127, 0, 0, 1}/{0, 0, 0, 0}/' config/sys.config \
    && rebar3 as prod release

FROM debian:bookworm-slim
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates libssl3 libstdc++6 libncurses6 zlib1g \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /opt/gatewong
COPY --from=beam --chown=65534:65534 /build/_build/prod/rel/gatewong/ ./
USER 65534:65534
EXPOSE 8080
CMD ["bin/gatewong", "foreground"]
