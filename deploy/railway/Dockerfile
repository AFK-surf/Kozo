# The image Railway runs for https://kozo.afk.surf: the single-file `kozo` that
# .github/workflows/deploy.yml built on ubuntu-latest (Ubuntu 26.04), on the same Ubuntu (glibc 2.43).
# ca-certificates: OTP :ssl verify_peer to S3/R2 and the sign-in providers needs the system roots.
FROM ubuntu:26.04
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates && rm -rf /var/lib/apt/lists/*
COPY kozo /usr/local/bin/kozo
RUN chmod +x /usr/local/bin/kozo
ENV KOZO_BIND=0.0.0.0
EXPOSE 8080
CMD ["/bin/sh", "-c", "export KOZO_PORT=${KOZO_PORT:-${PORT:-8080}}; exec /usr/local/bin/kozo serve"]
