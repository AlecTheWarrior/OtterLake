# OtterLake

OtterLake is the home/client-side agent for the OtterDock project. It watches a Docker network, builds desired port mappings, brings up a WireGuard tunnel, applies local DNAT/SNAT/forwarding rules, and publishes the desired state to the public VPS edge.

## Status

Version: `0.1.0`

This is the first extracted release from the original working prototype. It is usable for advanced home-lab deployments, but it should still be treated as early release software.

## Quick start

```bash
cp .env.example .env
nano .env
```

Generate a recovery secret that matches the VPS side:

```bash
openssl rand -hex 32
```

Deploy with Docker Compose:

```bash
docker compose --env-file .env -f deploy/docker-compose.yml up -d
```

## Image

```text
ghcr.io/YOUR_GITHUB_USERNAME/otterlake:0.1.0
```

## Required host permissions

OtterLake needs host networking, NET_ADMIN, NET_RAW, and `/dev/net/tun` because it creates WireGuard interfaces and iptables rules on the home server.

## Docker network

Default watched network:

```text
games-net
```

Default bridge:

```text
gamesbr0
```

## Important security note

The first version still contains compatibility paths from the original prototype. Before calling it production-grade, remove all `curl -k` paths, enforce pinned TLS certificates, and continue reducing host-level privileges.
