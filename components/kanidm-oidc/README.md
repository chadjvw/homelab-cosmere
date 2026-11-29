# kanidm-oidc

Kustomize Component that puts a Kanidm login in front of an HTTPRoute using an
Envoy Gateway `SecurityPolicy` (built-in OIDC filter). Modeled on
szinn/k8s-homelab's `kanidm-oidc`, but parameterized with kustomize
`replacements` (this repo has no Flux `postBuild` for these apps).

It creates:

- `ExternalSecret/<name>`: reads Doppler key `<secretKey>` into
  `Secret/<name>` under `client-secret`.
- `SecurityPolicy/<name>`: OIDC on `HTTPRoute/<route>` with Kanidm client
  `<clientID>`, redirecting back to `https://<host>/oauth2/callback`.

## Usage

In the app's `kustomization.yaml`:

```yaml
components:
  - ../../components/kanidm-oidc
configMapGenerator:
  - name: oidc-params
    options:
      disableNameSuffixHash: true
      annotations:
        config.kubernetes.io/local-config: "true" # keeps the ConfigMap out of the output
    literals:
      - name=myapp-oidc # ExternalSecret, Secret and SecurityPolicy name
      - namespace=default
      - route=myapp # HTTPRoute to protect
      - clientID=myapp-gateway # Kanidm OAuth2 client (also the issuer path)
      - host=myapp.int.vanwyhe.xyz # host used for the redirect URL
      - secretKey=MYAPP_OIDC_CLIENT_SECRET # Doppler key
```

All six literals are required.

## Manual steps per app (nothing here is created by Flux)

Kanidm clients are not declarative in this repo. For each app:

1. Create the Kanidm OAuth2 client `<clientID>` with redirect URL
   `https://<host>/oauth2/callback`, a scope map giving the allowed group
   `openid profile email groups`, then read its basic secret
   (`kanidm system oauth2 show-basic-secret <clientID>`).
2. Add that secret to Doppler as `<secretKey>`.

Currently using the component: ytdl-sub (`ytdl-sub-gateway`), prometheus
(`prometheus-gateway`), uptimekuma (`uptimekuma-gateway`); their clients
and secrets already exist.

## Notes

- Do not use on routes served to native or mobile clients; they get redirected
  to Kanidm.
- Replacements select the placeholder name `kanidm-oidc`, so the `name`
  replacement must stay last in `kustomization.yaml`.
