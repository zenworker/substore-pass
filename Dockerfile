# syntax=docker/dockerfile:1

# 本仓库只维护部署相关文件，镜像构建时从上游拉取源码。
# 升级 Sub-Store 时改 SUBSTORE_REF：可以是分支名（master）、tag（v2.44.16）或完整 commit sha。
ARG SUBSTORE_REF=master

# 构建阶段：拉上游源码并打出单文件后端产物。
# dist/sub-store.bundle.js 把 cron、express 等动态加载的模块也内联进去，
# 构建生成的 runtime-manifest.json 中 npm 字段为空，所以运行阶段不需要 node_modules。
FROM node:24-alpine AS build
ARG SUBSTORE_REF
ARG PNPM_VERSION=11.0.9

RUN apk add --no-cache curl tar && npm install -g pnpm@${PNPM_VERSION}
WORKDIR /src

# codeload 地址同时支持分支与 tag，避免区分 refs/heads 与 refs/tags
RUN curl -fsSL "https://codeload.github.com/sub-store-org/Sub-Store/tar.gz/${SUBSTORE_REF}" \
        | tar -xz --strip-components=1

# bundle-esbuild.js 会读取仓库根目录的 .node-version 写入 runtime-manifest.json
RUN test -f .node-version && test -f backend/pnpm-lock.yaml

WORKDIR /src/backend
RUN pnpm install --frozen-lockfile \
    && pnpm bundle:esbuild \
    && test -s dist/sub-store.bundle.js

# 运行阶段：只需要 bundle 与备份工具，node_modules 留在构建层
FROM node:24-alpine

# rclone 负责对象存储读写，tar/gzip 负责快照打包，coreutils 提供 sha256sum -c
RUN apk add --no-cache rclone tar gzip coreutils

WORKDIR /app
COPY --from=build /src/backend/dist/sub-store.bundle.js ./sub-store.bundle.js
COPY entrypoint.sh ./entrypoint.sh
RUN chmod +x ./entrypoint.sh && mkdir -p /data && chown -R node:node /app /data

ENV SUB_STORE_BACKEND_API_HOST=0.0.0.0 \
    SUB_STORE_BACKEND_API_PORT=3000 \
    SUB_STORE_DATA_BASE_PATH=/data \
    BACKUP_INTERVAL_SECONDS=3600 \
    BACKUP_RETENTION=5

EXPOSE 3000
USER node
ENTRYPOINT ["/app/entrypoint.sh"]
CMD ["node", "/app/sub-store.bundle.js"]
