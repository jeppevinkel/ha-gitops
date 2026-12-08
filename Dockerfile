FROM alpine:3.23

RUN apk add --no-cache bash git openssh-client curl jq sops age tini coreutils \
 && git config --system safe.directory '*' \
 && git config --system init.defaultBranch main

COPY --chmod=755 ha-gitops /usr/local/bin/ha-gitops
COPY template /usr/share/ha-gitops/template

ARG VERSION=dev
ENV HA_GITOPS_VERSION=$VERSION

ENTRYPOINT ["/sbin/tini", "--", "/usr/local/bin/ha-gitops"]
CMD ["run"]
