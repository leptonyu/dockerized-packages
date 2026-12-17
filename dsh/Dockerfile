FROM docker.io/library/node:24.22.3-bookworm-slim

ARG DSH_VERSION=0.3.0-rc.2
ARG TERRAFORM_VERSION=1.16.4
ARG KUBECTL_VERSION=1.37.4
ARG UV_VERSION=0.13.15
ARG TARGETARCH
ARG DSH_UID=501
ARG DSH_GID=20

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    TZ=Asia/Shanghai

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl git openssh-client jq ripgrep bubblewrap util-linux \
      python3 python3-pip python3-venv openssl unzip iproute2 procps \
 && rm -rf /var/lib/apt/lists/*

RUN npm install -g @deepseek-ai/dsh@${DSH_VERSION} \
 && npm cache clean --force

RUN python3 -m pip install --no-cache-dir --break-system-packages \
      uv==${UV_VERSION} ansible

RUN curl -fsSL -o /tmp/terraform.zip \
      https://releases.hashicorp.com/terraform/${TERRAFORM_VERSION}/terraform_${TERRAFORM_VERSION}_linux_${TARGETARCH}.zip \
 && unzip -q /tmp/terraform.zip -d /usr/local/bin terraform \
 && rm -f /tmp/terraform.zip \
 && curl -fsSL -o /usr/local/bin/kubectl \
      https://dl.k8s.io/release/v${KUBECTL_VERSION}/bin/linux/${TARGETARCH}/kubectl \
 && chmod 0755 /usr/local/bin/kubectl

RUN mkdir -p /Users && chmod 1777 /Users \
 && useradd -u "${DSH_UID}" -g "${DSH_GID}" -d /home/dsh -m -s /bin/bash dsh \
 && mkdir -p /home/dsh/.dsh /home/dsh/.agents /var/cache/dsh \
 && chown -R "${DSH_UID}:${DSH_GID}" /home/dsh /var/cache/dsh

COPY entrypoint.sh /usr/local/bin/dsh-entrypoint
COPY bwrap-deny-read.sh /usr/local/bin/bwrap-deny-read.sh
COPY container.patch.yml /usr/local/share/dsh-container.patch.yml
RUN chmod 0755 /usr/local/bin/dsh-entrypoint /usr/local/bin/bwrap-deny-read.sh

USER dsh
ENV HOME=/home/dsh
WORKDIR /home/dsh
ENTRYPOINT ["/usr/local/bin/dsh-entrypoint"]
