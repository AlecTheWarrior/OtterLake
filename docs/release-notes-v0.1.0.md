# OtterLake v0.1.0 Release Notes

Initial extracted release of the home/client-side agent.

Includes:

- Docker image Dockerfile
- Docker Compose deployment
- Legacy Portainer compose compatibility artifact
- Extracted `start.sh`
- Docker socket proxy deployment pattern
- `.env.example`
- GitHub Actions build workflow
- Code review notes

Known gaps:

- TLS pinning still needs to fully replace `curl -k` compatibility paths.
- Script decomposition is still pending.
- Full integration test harness is still pending.
