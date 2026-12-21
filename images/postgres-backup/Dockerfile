# images/postgres-backup/Dockerfile
# Toolbox image for the backup CronJob, both restore drills and the restore Job:
# PostgreSQL client tools, AWS CLI v2, curl (for the drills' report emails) and
# kubectl (the CNPG recovery drill creates and inspects a temporary Cluster).
# The backup logic itself lives in the Kubernetes manifests.
# Rebuild when any version changes, and monthly to pick up base image fixes.
# The PG major must match the server: pg_dump refuses to dump a newer server.
ARG PG_VERSION=18.7
ARG AWSCLI_VERSION=2.37.12
# Within one minor version of the cluster (RKE2 v1.37), like the server's kubectl.
ARG KUBECTL_VERSION=v1.37.4

# Stage 1: the official AWS CLI image, used only as a source to copy from.
FROM amazon/aws-cli:${AWSCLI_VERSION} AS awscli

# Stage 2: the official kubectl image (a single static binary at /bin/kubectl).
FROM registry.k8s.io/kubectl:${KUBECTL_VERSION} AS kubectl

# Stage 3: the official Postgres image, for an exact client version match.
FROM postgres:${PG_VERSION}-trixie

ARG PG_VERSION
ARG AWSCLI_VERSION
ARG KUBECTL_VERSION
LABEL org.opencontainers.image.title="postgres-backup" \
      org.opencontainers.image.description="PostgreSQL ${PG_VERSION} client tools + AWS CLI ${AWSCLI_VERSION} + kubectl ${KUBECTL_VERSION} + curl for backups and drills" \
      org.opencontainers.image.source="https://github.com/jhmbaska3231/k8s-platform"

# The CLI is a self-contained bundle (own Python), so copying its folder is enough.
COPY --from=awscli /usr/local/aws-cli /usr/local/aws-cli
COPY --from=kubectl /bin/kubectl /usr/local/bin/kubectl
# curl (with CA certificates) sends the restore drill's report email over SMTP.
# Removing the apt lists afterwards keeps package indexes out of the image.
RUN ln -s /usr/local/aws-cli/v2/current/bin/aws /usr/local/bin/aws \
 && apt-get update \
 && apt-get install -y --no-install-recommends curl ca-certificates \
 && rm -rf /var/lib/apt/lists/* \
 && aws --version \
 && pg_dump --version \
 && curl --version | head -1 \
 && kubectl version --client

# A toolbox, not a database server: drop the postgres entrypoint, run as the
# unprivileged postgres user (uid 999), and start a shell by default.
USER 999:999
WORKDIR /tmp
ENTRYPOINT []
CMD ["bash"]
