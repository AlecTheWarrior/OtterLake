# OtterLake Code Review

## Summary

OtterLake has a strong functional foundation. It performs startup cleanup, WireGuard client setup, Docker network detection, dynamic port mapping generation, local firewall synchronization, event reconciliation, recovery checks, secret rotation, and tracker logging.

## Strengths

- Uses deterministic Docker network settings for `games-net` and `gamesbr0`.
- Performs preflight cleanup before re-creating `wg0` and custom iptables chains.
- Uses HMAC request signing with timestamp and nonce headers.
- Supports recovery-secret based re-pairing.
- Watches Docker events instead of relying only on interval polling.
- Tracks public and LAN traffic separately.
- Masks LAN client IPs when configured.
- Maintains state files for desired mappings, published mappings, home status, and secret rotation.

## Main risks

1. The current script still has `curl -k` calls. This should be replaced with pinned VPS certificate validation.
2. The local container still requires strong host privileges because it manages WireGuard and iptables.
3. The startup script remains very large and should be decomposed into smaller modules.
4. Error handling is pragmatic, but not yet unit-tested.
5. Docker socket access should go through the included read-only socket proxy instead of direct raw socket access.
6. iptables-only handling may need nftables compatibility validation on newer distributions.
7. Secret rotation state is file-based and should have stricter corruption recovery tests.
8. No automated integration test simulates Docker events, tunnel failure, or VPS recovery.

## Recommended next refactor

Split `src/start.sh` into:

- `lib/logging.sh`
- `lib/crypto.sh`
- `lib/wireguard.sh`
- `lib/docker-discovery.sh`
- `lib/firewall.sh`
- `lib/recovery.sh`
- `tracker.py`

## Production blockers

- Remove `curl -k`.
- Add CI tests.
- Add release version tags.
- Add upgrade/migration logic for persistent state files.
- Validate recovery after abrupt power loss.
