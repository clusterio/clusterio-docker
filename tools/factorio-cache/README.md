# Local cache for Factorio downloads

For development: each Factorio version is downloaded from factorio.com once, and every later
download on this machine comes from a Docker volume. factorio.com answers HTTP 429 to an
address that keeps downloading, which happens easily while clusters are created and removed.

Neither the images nor Clusterio are changed. The cache answers for `factorio.com` and
`www.factorio.com` on the Docker network `factorio-cache`, and the containers that use it trust
its certificate.

## Use it

Start the cache:

```bash
docker compose -f tools/factorio-cache/compose.yml up -d --wait
```

Start a cluster whose hosts use it:

```bash
docker compose -f docker-compose.yml -f tools/factorio-cache/cluster.yml up -d
```

Any other container, for example one that runs Clusterio's own tests, needs the network and
the certificate:

```bash
docker run --rm --network factorio-cache -v factorio-cache-cert:/factorio-cache-cert:ro \
  -e NODE_EXTRA_CA_CERTS=/factorio-cache-cert/cert.pem \
  -e CURL_CA_BUNDLE=/factorio-cache-cert/bundle.pem \
  <image> ...
```

What it did is in `docker logs factorio-cache`; what it holds:

```bash
docker exec factorio-cache curl -ks https://localhost/__cache/status
```

A cluster's `down -v` leaves the cache alone. To empty it:

```bash
docker compose -f tools/factorio-cache/compose.yml down -v
```

Stop the clusters that use it first: Docker keeps a network and a volume that are in use.

## What it does

- A version that is in the cache is sent without asking factorio.com. Requests for a version
  that is still arriving share that one download.
- `stable`, `latest` and `experimental` are looked up in factorio.com's version list, at most
  once in 10 minutes. Files are kept by exact version.
- A file is kept only when it has the announced size. A dropped connection is resumed for
  about a minute.
- Refusals (429, a wrong login, an unknown version) are passed on and not kept.
- While the cache is stopped, containers on its network reach the real factorio.com.

## The game client

The headless server needs no login. The game client needs `FACTORIO_USERNAME` and
`FACTORIO_TOKEN` (from [factorio.com/profile](https://factorio.com/profile)) in the cluster's
`.env`, as without the cache. The host sends them, and the cache passes them on when it does not
have the file. It neither logs nor stores them.

Once a client is in the cache, every container on the network gets it without a login. So the
cache publishes no port, and its volume must not be shared: Wube's EULA forbids
redistributing Factorio.

## Failures on request

To see what a host does when a download fails, tell the cache to fail the next ones:

```bash
docker exec factorio-cache curl -ksX POST 'https://localhost/__cache/fail?status=429&times=3&retry-after=120'
docker exec factorio-cache curl -ksX POST 'https://localhost/__cache/fail?drop=1000000'
```

`status` answers with that error, `drop` closes the connection after that many bytes. `times`
defaults to 1. factorio.com is not asked. This applies to every container that uses the cache.

## Settings

| Variable | Default | Description |
|---|---|---|
| `CLUSTERIO_IMAGE_TAG` | `latest` | Tag of the host image the cache runs in (it needs its Node.js and openssl) |
| `FACTORIO_CACHE_DNS` | `1.1.1.1,8.8.8.8` | DNS servers that resolve the real factorio.com. On the cache's network that name is the cache itself |

Set them in the shell: this compose file does not read the `.env` of the repository's root.

The test is `tests/factorio-cache.test.cjs`.
