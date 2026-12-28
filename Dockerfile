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
COPY priv/db/ priv/db/
COPY --from=web /build/web/dist/ priv/static/
# Listen on the container interface. The host controls port publication.
RUN sed -i 's/{127, 0, 0, 1}/{0, 0, 0, 0}/' config/sys.config \
    && rebar3 as prod release

FROM debian:bookworm-slim
# 国内网络可传入 --build-arg DEBIAN_MIRROR=mirrors.tuna.tsinghua.edu.cn 换源。
ARG DEBIAN_MIRROR=
RUN if [ -n "$DEBIAN_MIRROR" ]; then \
        sed -i "s|deb.debian.org|$DEBIAN_MIRROR|g" \
            /etc/apt/sources.list /etc/apt/sources.list.d/*.sources 2>/dev/null || true; \
    fi \
    && apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates libssl3 libstdc++6 libncurses6 zlib1g \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /opt/gatewong
# 以 65534 运行时 HOME 默认为 /nonexistent，Erlang 无处写 .erlang.cookie。
# WORKDIR 由 root 创建，必须连同属主一起放开。
RUN chown 65534:65534 /opt/gatewong
ENV HOME=/opt/gatewong
COPY --from=beam --chown=65534:65534 /build/_build/prod/rel/gatewong/ ./
USER 65534:65534
EXPOSE 8080
CMD ["bin/gatewong", "foreground"]
