FROM golang:1.27.5-alpine3.25@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa AS go-build
ARG TARGETOS
ARG TARGETARCH
ARG TARGETVARIANT
ARG VERSION
ARG REVISION
ARG BUILD_DATE
COPY . /go/src/github.com/keel-hq/keel
WORKDIR /go/src/github.com/keel-hq/keel

# Install build dependencies for musl-based static compilation
RUN apk add --no-cache git build-base musl-dev binutils-gold

# Build with CGO support for sqlite using musl - native build per platform
RUN git config --global --add safe.directory /go/src/github.com/keel-hq/keel && \
    EFFECTIVE_REVISION=${REVISION:-$(git rev-parse --short HEAD 2>/dev/null || echo "unknown")} && \
    EFFECTIVE_VERSION=${VERSION:-$(git describe --tags --abbrev=0 2>/dev/null || echo "dev")} && \
    EFFECTIVE_BUILD_DATE=${BUILD_DATE:-$(date -u +%Y-%m-%dT%H%M%SZ)} && \
    CGO_ENABLED=1 GOOS=${TARGETOS} GOARCH=${TARGETARCH} GOARM=${TARGETVARIANT#v} \
    go build -trimpath -tags netgo \
    -ldflags "-w -s -linkmode external -extldflags '-static' -X github.com/keel-hq/keel/version.Version=${EFFECTIVE_VERSION} -X github.com/keel-hq/keel/version.Revision=${EFFECTIVE_REVISION} -X github.com/keel-hq/keel/version.BuildDate=${EFFECTIVE_BUILD_DATE}" \
    -o /go/bin/keel ./cmd/keel

ARG BUILDPLATFORM
FROM --platform=$BUILDPLATFORM node:24-alpine@sha256:deb5d6677935319519001805859a80efb24b45a7e9e291f574809f3b938eba6f AS ui-build
WORKDIR /app
COPY ui/package.json ui/package-lock.json /app/
RUN npm ci --ignore-scripts --no-audit --no-fund
COPY ui /app
RUN npm run typecheck && npm run lint && npm test && npm run build

FROM alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e
ARG USERNAME=keel
ARG USER_ID=666
ARG GROUP_ID=$USER_ID
ARG TARGETARCH

# The base image is pinned, so apply the Alpine updates released since.
RUN apk --no-cache upgrade && apk --no-cache add ca-certificates
RUN addgroup --gid $GROUP_ID $USERNAME \
    && adduser --home /data --ingroup $USERNAME --disabled-password --uid $USER_ID $USERNAME \
    && mkdir -p /data /run/secrets/kubernetes.io \
    && chown $USERNAME:0 /data \
    && chmod g=u /data \
    && chmod 0755 /run/secrets /run/secrets/kubernetes.io

COPY --from=go-build /go/bin/keel /bin/keel
COPY --from=ui-build /app/dist /www

USER $USER_ID

VOLUME /data
ENV XDG_DATA_HOME=/data

ENTRYPOINT ["/bin/keel"]
EXPOSE 9300
