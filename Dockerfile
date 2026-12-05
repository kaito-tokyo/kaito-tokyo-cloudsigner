# syntax=docker/dockerfile:1

# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

# SSL.com CodeSignTool, pinned by version and SHA-256. ADD fails the build on a checksum
# mismatch but does not unpack a downloaded zip, so busybox does.
FROM busybox:stable AS codesigntool
ARG CODESIGNTOOL_VERSION=1.3.2
ARG CODESIGNTOOL_SHA256=f14b1e1ef14bfa1fd00279c363aab0debbf5dcfba0e4bcdce5d22bb771de0e3a
ADD --checksum=sha256:${CODESIGNTOOL_SHA256} \
    https://github.com/SSLcom/CodeSignTool/releases/download/v${CODESIGNTOOL_VERSION}/CodeSignTool-v${CODESIGNTOOL_VERSION}.zip \
    /tmp/codesigntool.zip
RUN mkdir -p /opt/codesigntool \
    && unzip -q /tmp/codesigntool.zip -d /opt/codesigntool \
    && rm -rf /opt/codesigntool/__MACOSX /opt/codesigntool/logs

# The server. Java bytecode does not depend on the platform, so Maven runs natively instead of
# under emulation when the image is built on Apple Silicon.
FROM --platform=$BUILDPLATFORM maven:3.10-eclipse-temurin-25 AS build
WORKDIR /src
COPY server/ ./
RUN --mount=type=cache,target=/root/.m2 mvn -B -ntp package

FROM eclipse-temurin:25-jre-noble

# tini runs as PID 1: it forwards SIGTERM from Cloud Run to the JVM and reaps child processes.
RUN apt-get update \
    && apt-get install -y --no-install-recommends tini \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --system --uid 10001 --home-dir /nonexistent --shell /usr/sbin/nologin signer

# CodeSignTool and its configuration, owned by root so that the server cannot change them.
# log4j2.xml sends its logs to standard output instead of ./logs on Cloud Run's in-memory disk.
# ESIGNER_ENV=sandbox switches to SSL.com's eSigner sandbox endpoints.
ARG ESIGNER_ENV=production
COPY --from=codesigntool /opt/codesigntool /opt/codesigntool
COPY conf/log4j2.xml /opt/codesigntool/conf/log4j2.xml
RUN --mount=type=bind,source=conf/sandbox.properties,target=/tmp/sandbox.properties \
    if [ "$ESIGNER_ENV" = sandbox ]; then \
        cp /tmp/sandbox.properties /opt/codesigntool/conf/code_sign_tool.properties; \
    fi
ENV CODE_SIGN_TOOL_PATH=/opt/codesigntool

COPY --from=build /src/target/lib/ /app/lib/
COPY --from=build /src/target/cloudsigner.jar /app/cloudsigner.jar

# Files being signed sit in /tmp, which Cloud Run keeps in memory, and CodeSignTool runs in a
# second JVM capped at a quarter of memory (CodeSignTool.CHILD_JVM_OPTIONS), so the server
# keeps a small heap. Native access is for Conscrypt, which the Google Cloud client loads.
USER signer
ENTRYPOINT [ \
    "/usr/bin/tini", "--", \
    "java", "-XX:MaxRAMPercentage=15", "--enable-native-access=ALL-UNNAMED", \
    "-jar", "/app/cloudsigner.jar" \
]
