# images/postgres-backup/Dockerfile
# Toolbox image for the backup CronJob and restore Job: PostgreSQL client tools
# plus AWS CLI v2. The backup logic itself lives in the Kubernetes manifests.
# Rebuild when either version changes, and monthly to pick up base image fixes.
# The PG major must match the server: pg_dump refuses to dump a newer server.
ARG PG_VERSION=18.7
ARG AWSCLI_VERSION=2.37.12

# Stage 1: the official AWS CLI image, used only as a source to copy from.
FROM amazon/aws-cli:${AWSCLI_VERSION} AS awscli

# Stage 2: the official Postgres image, for an exact client version match.
FROM postgres:${PG_VERSION}-trixie

ARG PG_VERSION
ARG AWSCLI_VERSION
LABEL org.opencontainers.image.title="postgres-backup" \
      org.opencontainers.image.description="PostgreSQL ${PG_VERSION} client tools + AWS CLI ${AWSCLI_VERSION} for S3 backups" \
      org.opencontainers.image.source="https://github.com/jhmbaska3231/k8s-platform"

# The CLI is a self-contained bundle (own Python), so copying its folder is enough.
COPY --from=awscli /usr/local/aws-cli /usr/local/aws-cli
RUN ln -s /usr/local/aws-cli/v2/current/bin/aws /usr/local/bin/aws \
 && aws --version \
 && pg_dump --version

# A toolbox, not a database server: drop the postgres entrypoint, run as the
# unprivileged postgres user (uid 999), and start a shell by default.
USER 999:999
WORKDIR /tmp
ENTRYPOINT []
CMD ["bash"]
