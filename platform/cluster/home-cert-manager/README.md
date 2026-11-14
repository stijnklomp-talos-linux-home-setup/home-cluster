# cert-manager + issuers

Issues and renews TLS certificates.

- `home-issuer` — internal CA for LAN-only services (root `home-root-ca`).
- `cloudflare-issuer` — public Let's Encrypt certificates via Cloudflare
  DNS-01 for the `settleman.uk` edge (Gateway, Pinniped supervisor and
  impersonation proxy). Cloudflare terminates public TLS at its edge; these
  certificates secure the cloudflared-to-origin hop and the LAN
  split-horizon path.

## Deploy

```sh
helmfile apply
```

The `cloudflare-issuer` requires a Cloudflare API token Secret **before** the
issuer becomes ready:

```sh
kubectl -n cert-manager create secret generic cloudflare-api-token-secret \
  --from-literal=api-token='<cloudflare-api-token>'
```

Token permissions (scoped to the `settleman.uk` zone):

- Zone → DNS → Edit
- Zone → Zone → Read

If the Secret is missing, `home-issuer` and the existing certificates keep
working; only new public certificate requests stall. Never commit the token.

## Trusting the internal CA

The root CA is stored in the Secret `home-root-ca` (namespace `cert-manager`):

```sh
kubectl -n cert-manager get secret home-root-ca -o jsonpath='{.data.tls\.crt}' | base64 -d > home-ca.crt
```

Install `home-ca.crt` in the OS trust store of every device that browses an
internal-only cluster site. **The public `*.settleman.uk` edge uses publicly
trusted certificates; you do not need the home CA for those hosts.**
Plain-language, per-OS instructions (incl. removing an old CA after a
rotation): `developer/docs/cicd/access/ca-trust.md`.

> Rotating the root CA (deleting the `home-root-ca` Secret) invalidates every
> internal certificate and requires re-importing the CA on all devices — never
> rotate casually. It does **not** affect the public `cloudflare-issuer`
> certificates.

## Cleanup

```sh
helmfile destroy
```

Deleting the `cloudflare-issuer` does not revoke issued certificates, but
they stop renewing. Remove the DNS records and the API token separately.
