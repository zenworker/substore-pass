# syntax=docker/dockerfile:1

# 本仓库只维护部署相关文件，镜像构建时拉取上游源码与前端产物。
# 升级 Sub-Store 时改 SUBSTORE_REF：分支名（master）、tag（v2.44.16）或完整 commit sha。
ARG SUBSTORE_REF=master
# 前端在同组织另一个仓库单独发布（dist.zip），版本与后端各自独立
ARG FRONTEND_VERSION=latest

# 构建阶段：拉上游后端源码并打出单文件产物。
# dist/sub-store.bundle.js 把 cron、express 等动态加载的模块也内联进去，
# 构建生成的 runtime-manifest.json 中 npm 字段为空，所以运行阶段不需要 node_modules。
FROM node:24-alpine AS build
ARG SUBSTORE_REF
ARG FRONTEND_VERSION
ARG PNPM_VERSION=11.0.9

RUN apk add --no-cache curl tar unzip && npm install -g pnpm@${PNPM_VERSION}

WORKDIR /src
# codeload 对来自 CI IP 的未认证请求会间歇性返回 403/404，必须重试；
# 失败后回退到 api.github.com 的 tarball 端点。
RUN set -eu; \
    for attempt in 1 2 3 4 5; do \
        for url in \
            "https://codeload.github.com/sub-store-org/Sub-Store/tar.gz/${SUBSTORE_REF}" \
            "https://api.github.com/repos/sub-store-org/Sub-Store/tarball/${SUBSTORE_REF}"; do \
            if curl -fsSL --retry 3 --retry-all-errors --retry-delay 3 -o /tmp/upstream.tar.gz "$url" \
                && tar -xzf /tmp/upstream.tar.gz -C /src --strip-components=1; then \
                echo "downloaded $url (attempt ${attempt})"; \
                break 2; \
            fi; \
            echo "download failed (attempt ${attempt}): $url"; \
        done; \
        sleep 10; \
    done; \
    test -f /src/.node-version

# bundle-esbuild.js 会读取仓库根目录的 .node-version 写入 runtime-manifest.json
WORKDIR /src/backend
RUN pnpm install --frozen-lockfile \
    && pnpm bundle:esbuild \
    && test -s dist/sub-store.bundle.js

# 前端产物解压后是 dist/ 目录，同级放置 index.html 与静态资源
WORKDIR /src/frontend
RUN set -eu; \
    if [ "$FRONTEND_VERSION" = "latest" ]; then \
        URL="https://github.com/sub-store-org/Sub-Store-Front-End/releases/latest/download/dist.zip"; \
    else \
        URL="https://github.com/sub-store-org/Sub-Store-Front-End/releases/download/${FRONTEND_VERSION}/dist.zip"; \
    fi; \
    for attempt in 1 2 3 4 5; do \
        if curl -fsSL --retry 3 --retry-all-errors --retry-delay 3 "$URL" -o /tmp/frontend.zip \
            && unzip -q /tmp/frontend.zip -d /src/frontend; then \
            break; \
        fi; \
        echo "frontend download failed (attempt ${attempt})"; \
        sleep 10; \
    done; \
    test -f /src/frontend/dist/index.html

# 运行阶段：只需要 bundle、前端静态文件与备份工具
FROM node:24-alpine

# rclone 负责对象存储读写，tar/gzip 负责快照打包，coreutils 提供 sha256sum -c
RUN apk add --no-cache rclone tar gzip coreutils

WORKDIR /app
COPY --from=build /src/backend/dist/sub-store.bundle.js ./sub-store.bundle.js
COPY --from=build /src/frontend/dist ./frontend
COPY entrypoint.sh ./entrypoint.sh
RUN chmod +x ./entrypoint.sh && mkdir -p /data && chown -R node:node /app /data

# 默认同源部署：MERGE 模式下 3000 端口同时提供前端静态文件、/api 与 /share。
# 注意：后端对每个带 Origin 头的请求都做 CORS 白名单校验，同源请求（PATCH/PUT 等
# 非简单方法会带 Origin）也会被校验，不在列表里就返回 403 "CORS origin not allowed"。
# 因此镜像默认把 CORS 关掉（*），白名单只在你自己加了区间控制时才需要配。
ENV SUB_STORE_BACKEND_API_HOST=0.0.0.0 \
    SUB_STORE_BACKEND_API_PORT=3000 \
    SUB_STORE_DATA_BASE_PATH=/data \
    SUB_STORE_FRONTEND_PATH=/app/frontend \
    SUB_STORE_FRONTEND_BACKEND_PATH=/ \
    SUB_STORE_BACKEND_MERGE=1 \
    SUB_STORE_CORS_ALLOWED_ORIGINS='*' \
    BACKUP_INTERVAL_SECONDS=3600 \
    BACKUP_RETENTION=5

EXPOSE 3000
USER node
ENTRYPOINT ["/app/entrypoint.sh"]
CMD ["node", "/app/sub-store.bundle.js"]
