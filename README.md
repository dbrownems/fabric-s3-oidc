# Fabric → AWS S3 via Entra OIDC federation

Authenticate from a Microsoft Fabric notebook to AWS S3 **without AWS access
keys and without an Entra service-principal client secret**. Instead, exchange
the user's (or workspace identity's) Entra-issued JWT for short-lived AWS
credentials using `sts:AssumeRoleWithWebIdentity`.

```
+--------------------+   1. getToken("storage")   +-----------------+
|   Fabric notebook  | -------------------------> |   Entra (STS)   |
|  (your user / WI)  | <------------------------- | sts.windows.net |
+--------------------+   JWT (aud=storage.azure)  +-----------------+
        |
        | 2. AssumeRoleWithWebIdentity(JWT, RoleArn)
        v
+--------------------+   3. Validate JWT via JWKS,
|     AWS STS        |      check trust policy (:aud, :sub),
+--------------------+      return temporary credentials.
        |
        | 4. boto3 S3 client w/ temp creds
        v
+--------------------+
|       S3 bucket    |
+--------------------+
```

## Why this design

Several auth options exist for Fabric → S3 (account keys, IAM Roles Anywhere,
Entra federated SP, presigned URLs, OneLake S3 shortcuts/mirroring). When you
can't use access keys and you don't want a long-lived secret on the SP, OIDC
federation is the cleanest path: AWS already trusts Entra to issue tokens for
you, the JWT is signed by Entra's published JWKS, and AWS hands you 1-hour
session credentials.

## What you need

| | Purpose |
|---|---|
| An AWS account | Where the OIDC provider, IAM role, and S3 bucket live. |
| Admin (or equivalent IAM) creds for AWS CLI | To create the OIDC provider and IAM role from `setup.ps1`. |
| A Fabric capacity in the target tenant | The workspace will be assigned to it. |
| Az CLI logged in as the user that will run the notebook | The setup script reads your `sub` claim to pin the IAM role's trust policy. |
| An S3 bucket (you create it out of band) | Demo target. The script attaches a least-privilege policy scoped to this bucket. |

## Quick start

```powershell
# 1. Log into the target Fabric tenant as YOUR user (the one that will run
#    the notebook interactively). The script keys the IAM role to YOUR sub.
az login --tenant <tenant-domain-or-id>

# 2. Configure AWS CLI with admin creds for the target account.
aws configure

# 3. Create the S3 bucket out of band (one-time, not in the script).
aws s3api create-bucket `
    --bucket my-fabric-demo-bucket `
    --region us-west-2 `
    --create-bucket-configuration LocationConstraint=us-west-2

# 4. Run setup.
.\setup.ps1 `
    -CapacityName  dbrowneeast `
    -AwsAccountId  311141522264 `
    -S3BucketName  my-fabric-demo-bucket
```

After setup, open the notebook in Fabric and run the cells. You should see
the file land in the S3 bucket.

## What `setup.ps1` does

1. Reads your Entra claims (`sub`, `oid`, `tid`) from a `storage.azure.com`
   token.
2. **AWS — OIDC provider** for `https://sts.windows.net/<tenantId>/` with
   audiences `https://storage.azure.com` *and* `https://storage.azure.com/`
   (the latter is the canonical resource URI; the actual JWT carries the
   no-slash form — both are added so either matches).
3. **AWS — IAM role** with a trust policy bound to `:aud` and `:sub`, and an
   inline permissions policy granting only `Get/Put/Delete/List` on the
   single demo bucket.
4. **Fabric — workspace**, assigned to the named capacity.
5. **Fabric — workspace identity** (provisioned even though the demo runs as
   a user, so you can extend to WI auth later).
6. **Fabric — lakehouse**.
7. **Fabric — notebook**, with `IDENTITY_TO_ROLE`, `S3_BUCKET`, and the
   default-lakehouse binding rewritten in the `notebook.ipynb` template.

It is idempotent. Re-running it updates the trust policy and re-uploads the
notebook with current values.

## Gotchas (the ones that cost time)

### 1. `aud` claim has no trailing slash
`getToken("storage")` returns a JWT with `aud=https://storage.azure.com`
(no `/`) even though the canonical resource URI is `https://storage.azure.com/`.
The OIDC provider is happy to validate either, but the trust policy's `:aud`
condition must match the JWT exactly. The script uses the no-slash form.

### 2. AWS only honors STANDARD OIDC claims as IAM condition keys
Available: `aud`, `azp`, `iss`, `sub`. Microsoft-specific claims like
`oid`, `appid`, `tid` **silently fail** in trust policies — you get
`AccessDenied` from `AssumeRoleWithWebIdentity` with no useful detail. Pin
identity on `:sub`. (`sub` is opaque, stable per-(principal, app), and
unguessable.)

### 3. Notebook runtime identity follows the pipeline-activity **connection**, not the activity-level `authentication` field
Setting `authentication.WorkspaceIdentity` directly on a `TridentNotebook`
activity is **not** sufficient — the activity will succeed but the Spark
session inside still runs as the triggering user (`idtyp=user`,
`upn=<your upn>`). To actually run the notebook as the WI you must wire the
activity through a **notebook connection** configured for WI auth (created
via the Fabric UI: Notebook activity → Settings → Connection → Workspace
identity). Once that is in place, `getToken("storage")` returns a true
app-context token (`idtyp=app`, `sub == oid == servicePrincipalId`, no
`upn`). Your IAM trust policy must include both subs (user + WI) if both
identity paths can run the notebook — `setup.ps1` does this automatically.

#### Prereqs for the WI Spark path to actually start a session
- WI must be in a security group listed on the
  *"Service principals can call Fabric public APIs"* tenant setting.
- WI needs a workspace role (Admin/Member/Contributor).
- Tenant-setting propagation can take ~15 min.
- First WI-driven Spark session may queue ~5 min while the WI is bootstrapped
  on the capacity; subsequent runs are fast.

### 4. OIDC thumbprint is required at provider creation but isn't the trust pivot
AWS validates the JWT against the JWKS endpoint live, but
`create-open-id-connect-provider` still requires you to supply at least one
thumbprint. The script hardcodes the DigiCert Global Root G2 thumbprint
that all `sts.windows.net` URLs chain to. If Entra ever rotates that root
(rare), the value in `setup.ps1` must be updated.

### 5. Workspace role propagation
When you assign a Fabric workspace role to an SP/WI, expect ~4 minutes
before pipeline activities can reference the artifact under that identity.

## Identity → role mapping

Multiple users share one notebook by extending `IDENTITY_TO_ROLE`:

```python
IDENTITY_TO_ROLE = {
    ('Li8IP97fDKg1N7C-JAisjswICAF1e6IggzvHX0CtH7c', 'user'):
        'arn:aws:iam::311141522264:role/FabricUser-OIDC',
    ('<other-user-sub>', 'user'):
        'arn:aws:iam::311141522264:role/SomeOtherRole',
}
```

Each entry needs a matching IAM role in the target AWS account. To find
your `sub` claim, run cell 1 of the notebook — the unmapped-identity error
prints it.

## Files

- `setup.ps1` — idempotent provisioning of Fabric + AWS resources.
- `teardown.ps1` — deletes the Fabric workspace and IAM role.
- `notebook.ipynb` — four cells:
  1. `cell-identity` — resolves the caller's sub → role ARN.
  2. `cell-federate` — exchanges the JWT for STS credentials and builds an
     `s3` boto3 client.
  3. `cell-upload` — single-file smoke test (writes one file, lists bucket).
  4. `cell-bulkcopy` — incremental OneLake → S3 bulk copy with watermark
     (see next section). Edit `SRC_WORKSPACE` / `SRC_PATH` / `DST_PREFIX`
     for your scenario, or skip.

## Bulk-copy at scale

The `cell-bulkcopy` cell handles the typical scenario behind this whole
setup: a Log-Analytics-style export tree on ADLS Gen2 (or shortcut'd into
OneLake) that needs to be replicated to S3. Pattern:

- Source listing comes from the OneLake DFS API via the Python ADLS SDK
  (`azure.storage.filedatalake`). `DefaultAzureCredential` does **not** work
  in Fabric Spark notebooks (no IMDS, no logged-in `az` on the driver). Wrap
  `notebookutils.credentials.getToken('storage')` in a tiny azure-core
  `TokenCredential` instead — that picks up the notebook's running identity
  (user OBO interactively, or the WI from a pipeline run that's wired to a
  notebook connection of type *Workspace identity*).
- Files newer than the persisted watermark are streamed verbatim
  (no gunzip / no parsing) using `boto3.upload_fileobj`, which auto-promotes
  to multipart uploads above ~8 MB.
- The watermark is the source `lastModified` timestamp of the newest file
  in the prior successful run, persisted in a Delta table
  (`la_to_s3_watermark`) in the default lakehouse.
- Concurrency is a `ThreadPoolExecutor` on the Spark **driver**. Each
  thread keeps its own `boto3` client (clients are not thread-safe).

This driver-side pattern saturates one node's NIC at ~64 threads and
comfortably handles tens of thousands of small files per run. For higher
volume, distribute the file list over executors:

```python
paths_rdd = sc.parallelize(todo, numSlices=200)
# notebookutils is driver-only; mint storage + STS creds on driver and
# broadcast both. Tasks use plain SAS-style credentials, no notebookutils.
storage_tok = credentials.getToken('storage')
creds = sc.broadcast({
    'ak': _c['AccessKeyId'], 'sk': _c['SecretAccessKey'], 'st': _c['SessionToken'],
    'storage_tok': storage_tok,
})

def copy_partition(it):
    import boto3
    from azure.core.credentials         import AccessToken, TokenCredential
    from azure.storage.filedatalake     import DataLakeServiceClient
    class StaticToken(TokenCredential):
        def __init__(self, t): self._t = t
        def get_token(self, *s, **k): return AccessToken(self._t, 1<<31)
    s3 = boto3.client('s3', region_name='us-west-2',
        aws_access_key_id=creds.value['ak'],
        aws_secret_access_key=creds.value['sk'],
        aws_session_token=creds.value['st'])
    fsc = DataLakeServiceClient(
        'https://onelake.dfs.fabric.microsoft.com',
        credential=StaticToken(creds.value['storage_tok'])
    ).get_file_system_client(SRC_WORKSPACE)
    for src_path, _, _ in it:
        key = DST_PREFIX + src_path[len(SRC_PATH)+1:]
        with fsc.get_file_client(src_path).download_file() as r:
            s3.upload_fileobj(r, S3_BUCKET, key)
        yield key

paths_rdd.mapPartitions(copy_partition).count()
```

A few sharp edges:

- **STS web-identity credentials default to 1 h.** For long copies, request
  `DurationSeconds=43200` in `cell-federate` — both the role's
  `MaxSessionDuration` *and* the trust-policy IdP must allow it. Otherwise
  break the work into < 1 h chunks and re-federate each chunk.
- **Don't gunzip during copy.** Bytes-on-source = bytes-on-target makes
  diffing trivial and preserves Athena/Glue-style hive partitioning.
- **S3 PUT is idempotent overwrite-by-key**, so a partial-failure run can
  safely retry: the watermark only advances when *all* files in the run
  succeed.
- **Use a OneLake shortcut on the source.** Mount the ADLS Gen2 export
  container as a shortcut in your lakehouse, authenticated as the WI. Then
  `cell-bulkcopy` works against `Files/<shortcut-name>/...` with the same
  WI credential it already has — no separate ADLS auth.
- **`SRC_PATH` must use IDs if friendly names are disabled** on the
  tenant: `<lakehouseId>/Files/...`. Friendly-name form
  (`<lakehouseName>.Lakehouse/Files/...`) yields `FriendlyNameSupportDisabled`
  in tenants that have opted out.
- **Smoke-tested**: 100 × 100 MiB files (~9.77 GiB) Generated 663 MB/s
  driver-side (32 threads), copied OneLake → S3 at 60 MB/s on a 2-node F2
  Starter Pool driver. Network-bound on outbound TLS.

## Teardown

```powershell
.\teardown.ps1 -AwsAccountId 311141522264
# add -DeleteOidcProvider if you also want to remove the OIDC provider
```

## License

MIT (see source).
