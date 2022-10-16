# Start

To start the controller, API, and UI:

```bash
make start UI=true PROFILE=mysql AUTH_MODE=hybrid
```

Open the UI on <http://localhost:80>.

## Advanced

To test the workflow archive, use `PROFILE=mysql` or `PROFILE=postgres`:

```bash
make start PROFILE=mysql
```

You'll have, either:

* Postgres on <http://localhost:5432>, run `make postgres-cli` to access.
* MySQL on <http://localhost:3306>, run `make mysql-cli` to access.

To test SSO integration, use `PROFILE=sso`:

```bash
make start UI=true PROFILE=sso
```

If you want to run Azure tests against a local Azurite:

```bash
kubectl -n $(KUBE_NAMESPACE) apply -f test/e2e/azure/deploy-azurite.yaml
make start
```
