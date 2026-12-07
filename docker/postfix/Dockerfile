# Pinned by digest, the same base as the other yarilomail images; dependabot
# moves it. apk upgrade takes the security fixes newer than the base.
FROM alpine:3.25@sha256:69447917796609cfd4bc55d0e4989e311549510ca3c5ee4eb768e25dce5f78bc
RUN apk upgrade --no-cache \
    && apk add --no-cache \
    postfix \
    postfix-mysql \
    postfix-pcre \
    ca-certificates \
    cyrus-sasl \
    cyrus-sasl-login \
    db \
    && mkdir -p /etc/postfix/sasl /etc/sasl2
COPY scripts/entrypoint.sh /entrypoint.sh
COPY scripts/common.sh /common.sh
COPY scripts/own-ar-regexp.sh /own-ar-regexp.sh
COPY scripts/configure-mx.sh /configure-mx.sh
COPY scripts/configure-mta.sh /configure-mta.sh
COPY scripts/configure-fwd.sh /configure-fwd.sh
COPY scripts/configure-fwd-out.sh /configure-fwd-out.sh
RUN chmod +x /entrypoint.sh /configure-mx.sh /configure-mta.sh /configure-fwd.sh /configure-fwd-out.sh
ENTRYPOINT ["/entrypoint.sh"]
