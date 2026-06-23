# Security Policy

OtterLake changes host networking and firewall state. Review all configuration before deployment.

Never commit:

- `control_secret.txt`
- `recovery_secret.txt`
- WireGuard private keys
- TLS private keys
- real `.env` files
- state directories
- logs containing sensitive IPs

Use `.env.example` as a template only.
