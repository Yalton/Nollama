# syntax=docker/dockerfile:1.7
ARG UI_IMAGE
ARG GO_IMAGE
ARG RUNTIME_IMAGE=localai/localai:latest-gpu-nvidia-cuda-12@sha256:9556115962a2efe16511cac2832a3f9b3a14c5fae276b65d6bdea10957986c11

FROM ${UI_IMAGE} AS ui
WORKDIR /app
COPY core/http/react-ui/package*.json ./
RUN npm ci
COPY core/http/react-ui/ ./
RUN npm run build

FROM ${GO_IMAGE} AS builder
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl git make unzip \
 && rm -rf /var/lib/apt/lists/*
WORKDIR /build
COPY . .
COPY --from=ui /app/dist ./core/http/react-ui/dist
RUN make protogen-go
ARG SOURCE_COMMIT
RUN test "$(git rev-parse HEAD)" = "$SOURCE_COMMIT" \
 && CGO_ENABLED=0 go build -trimpath -tags auth \
      -ldflags "-s -w -X github.com/mudler/LocalAI/internal.Version=v4.9.0-compat -X github.com/mudler/LocalAI/internal.Commit=$SOURCE_COMMIT" \
      -o /build/local-ai ./cmd/local-ai

FROM ${RUNTIME_IMAGE}
COPY --from=builder /build/local-ai /local-ai
