# syntax=docker/dockerfile:1

# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

# The build and download stages produce platform-independent files (Java bytecode, the
# CodeSignTool zip), so they run natively; only the final stage is built for the target
# platform (linux/amd64 for Cloud Run), which keeps builds on Apple Silicon fast.
FROM --platform=$BUILDPLATFORM maven:3.10-eclipse-temurin-25 AS build
WORKDIR /src
COPY server/ ./
RUN --mount=type=cache,target=/root/.m2 mvn -B -ntp package

# SSL.com CodeSignTool, pinned by version and SHA-256.
FROM --platform=$BUILDPLATFORM debian:bookworm-slim AS codesigntool
ARG CODESIGNTOOL_VERSION=1.3.2
ARG CODESIGNTOOL_SHA256=f14b1e1ef14bfa1fd00279c363aab0debbf5dcfba0e4bcdce5d22bb771de0e3a
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl unzip \
 && rm -rf /var/lib/apt/lists/*
RUN curl -fsSL -o /tmp/cst.zip \
      "https://github.com/SSLcom/CodeSignTool/releases/download/v${CODESIGNTOOL_VERSION}/CodeSignTool-v${CODESIGNTOOL_VERSION}.zip" \
 && echo "${CODESIGNTOOL_SHA256}  /tmp/cst.zip" | sha256sum -c - \
 && mkdir /opt/codesigntool \
 && unzip -q /tmp/cst.zip -d /opt/codesigntool -x '__MACOSX/*' \
 && rm -rf /opt/codesigntool/logs
# ESIGNER_ENV=sandbox switches to SSL.com's eSigner sandbox endpoints.
ARG ESIGNER_ENV=production
COPY conf/sandbox.properties /tmp/sandbox.properties
# Logs go to standard output instead of an ever-growing ./logs in Cloud Run's in-memory disk.
COPY conf/log4j2.xml /opt/codesigntool/conf/log4j2.xml
RUN if [ "${ESIGNER_ENV}" = "sandbox" ]; then \
      cp /tmp/sandbox.properties /opt/codesigntool/conf/code_sign_tool.properties; \
    fi

FROM eclipse-temurin:25-jre-noble
# tini runs as PID 1: it forwards SIGTERM from Cloud Run to the JVM and reaps child processes.
RUN apt-get update \
 && apt-get install -y --no-install-recommends tini \
 && rm -rf /var/lib/apt/lists/*
RUN useradd --system --uid 10001 --home-dir /nonexistent --shell /usr/sbin/nologin signer
# Owned by root, so the server cannot change CodeSignTool or its configuration.
COPY --from=codesigntool /opt/codesigntool /opt/codesigntool
COPY --from=build /src/target/lib/ /app/lib/
COPY --from=build /src/target/cloudsigner.jar /app/cloudsigner.jar
ENV CODE_SIGN_TOOL_PATH=/opt/codesigntool
USER signer
# Files being signed sit in /tmp, which Cloud Run keeps in memory, and CodeSignTool runs in a
# second JVM capped at a quarter of memory (CodeSignTool.CHILD_JVM_OPTIONS), so the server
# keeps a small heap. Native access is for Conscrypt, which the Google Cloud client loads.
ENTRYPOINT ["/usr/bin/tini", "--", "java", "-XX:MaxRAMPercentage=15", "--enable-native-access=ALL-UNNAMED", "-jar", "/app/cloudsigner.jar"]
