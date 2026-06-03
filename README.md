# Fabric → AWS S3 via Entra OIDC federation

Authenticate from a Microsoft Fabric notebook to AWS S3 **without AWS access
keys and without an Entra service-principal client secret**. Instead, exchange
the user's (or workspace identity's) Entra-issued JWT for short-lived AWS
credentials using `sts:AssumeRoleWithWebIdentity`.

```
+--------------------+   1. getToken("storage")   +-----------------+
|                    | -------------------------> |   Entra (STS)   |
|                    | <------------------------- | sts.windows.net |
|   Fabric notebook  |  JWT (aud=storage.azure)   +-----------------+
|  (your user / WI)  |
|                    |   2. AssumeRoleWithWebIdentity         +---------+
|                    |        (JWT, RoleArn, DurationSeconds) | AWS STS |
|                    | -------------------------------------> |         |
|                    | <------------------------------------- |         |
|                    |    AccessKey / Secret / SessionToken   +---------+
+--------------------+         (15 min – up to 12 h)
        |
        | 3. boto3 S3 client w/ temp creds
        v
+--------------------+
|       S3 bucket    |
+--------------------+
```

### Credential lifetimes

- **Entra JWT** is fixed at ~60 minutes; this is non-negotiable for
  `aud=https://storage.azure.com` tokens.
- **AWS STS credentials** issued by `AssumeRoleWithWebIdentity` are
  **independent of the Entra JWT lifetime once the exchange happens**. They
  live for the `DurationSeconds` you pass on the call (default 3600 s, range
  900 s – 43200 s = 15 min – 12 h), capped by the IAM role's
  `MaxSessionDuration` setting. So AWS creds *can* outlive the Entra token
  that produced them.
- AWS does **not** refresh the temp creds against the source JWT — the
  exchange is one-shot. To get a new set of AWS creds, the notebook must
  call `getToken("storage")` again to mint a fresh JWT and re-call
  `AssumeRoleWithWebIdentity`.
- For runs under 12 h, ask for the longest duration you need on the first
  exchange and you're done. For >12 h batch jobs, periodically re-federate
  inside the notebook (the Entra token cache inside Fabric handles refresh
  silently when you call `getToken` again).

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
    -CapacityName  <your-fabric-capacity> `
    -AwsAccountId  <your-aws-account-id> `
    -S3BucketName  my-fabric-demo-bucket
```

After setup, open the notebook in Fabric and run the cells. You should see
the file land in the S3 bucket.

## Manual setup: how to configure this by hand

If you'd rather understand each piece (or you can't run the PowerShell
script — e.g. you only have the AWS console, not CLI admin), here is the
full picture. `setup.ps1` automates exactly this.

### Mental model

When the notebook runs, it asks Entra for a JWT (a signed token). It then
hands that JWT to AWS STS and says *"trade this for AWS credentials"*. AWS
needs to know two things:

1. **Whose tokens should I trust?** — answered by an "OIDC identity provider"
   resource in IAM that points at Entra's token issuer URL.
2. **What can the holder of the token do?** — answered by an IAM role whose
   *trust policy* says "this OIDC provider may assume me, but only if the
   token has these claims" and whose *permissions policy* says what the role
   can do once assumed (e.g. read/write a specific S3 bucket).

### Step 1 — Find your Entra tenant ID and your `sub` claim

The trust policy will reference your tenant ID and your specific user (the
`sub` claim, an opaque identifier).

```powershell
# Tenant ID
az login --tenant <your-tenant-domain-or-id>
$tenantId = az account show --query tenantId -o tsv
"tenant: $tenantId"

# Your user's 'sub' claim (different from your UPN/email — it's an opaque
# per-(user, app) identifier that Entra issues in the JWT). The audience
# 'storage' = https://storage.azure.com is what the Fabric notebook uses.
$jwt = az account get-access-token --resource https://storage.azure.com --query accessToken -o tsv
$payload = $jwt.Split('.')[1].PadRight(($jwt.Split('.')[1].Length + 3) -band -bnot 3, '=').Replace('-','+').Replace('_','/')
$claims = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($payload)) | ConvertFrom-Json
"sub:    $($claims.sub)"
"idtyp:  $($claims.idtyp)"   # 'user'
"upn:    $($claims.upn)"
```

Note `sub`, `idtyp` (will be `user`), and the tenant ID.

### Step 2 — Create the AWS OIDC identity provider

This tells AWS "tokens issued by Entra in this tenant are signed by this
issuer". Console path:

1. AWS Console → **IAM** → **Identity providers** → **Add provider**.
2. **Provider type:** OpenID Connect.
3. **Provider URL:** `https://sts.windows.net/<tenantId>/` (trailing slash
   matters — this is the Entra v1 issuer URL that appears in the JWT's
   `iss` claim).
4. **Audience:** `https://storage.azure.com` (no trailing slash — that's
   what Entra puts in the JWT's `aud` claim for the `storage` resource).
5. Click **Add another audience** and add `https://storage.azure.com/`
   (with trailing slash) for forward-compat — only one will match any given
   JWT but having both is harmless.
6. Click **Get thumbprint** and accept (AWS auto-fetches DigiCert Global
   Root G2's thumbprint from the JWKS endpoint).
7. **Add provider.** Note the resulting ARN, which looks like:
   `arn:aws:iam::<acct>:oidc-provider/sts.windows.net/<tenantId>/`.

### Step 3 — Create the IAM role with a trust policy

The trust policy says *"the OIDC provider above may call AssumeRoleWithWebIdentity
against me, but only if the JWT carries my expected `aud` and `sub`"*. This
is the security pivot — without the `sub` condition, **any** Entra user in
the tenant could assume the role.

1. AWS Console → **IAM** → **Roles** → **Create role**.
2. **Trusted entity type:** Web identity.
3. **Identity provider:** pick the `sts.windows.net/<tenantId>/` you just
   created.
4. **Audience:** `https://storage.azure.com`.
5. AWS will draft a trust policy. Click **Next** through permissions for
   now (we'll customize after creation).
6. **Role name:** e.g. `FabricUser-OIDC`. Create.
7. Open the new role → **Trust relationships** → **Edit trust policy** and
   replace it with:

   ```json
   {
     "Version": "2012-10-17",
     "Statement": [{
       "Effect": "Allow",
       "Principal": {
         "Federated": "arn:aws:iam::<acct>:oidc-provider/sts.windows.net/<tenantId>/"
       },
       "Action": "sts:AssumeRoleWithWebIdentity",
       "Condition": {
         "StringEquals": {
           "sts.windows.net/<tenantId>/:aud": "https://storage.azure.com",
           "sts.windows.net/<tenantId>/:sub": "<your-sub-from-step-1>"
         }
       }
     }]
   }
   ```

   Substitute `<acct>`, `<tenantId>`, and `<your-sub>`. The condition keys
   are scoped by the OIDC provider URL so two providers in the same account
   don't collide.

   > Why pin on `:sub` instead of `:upn` or your email? AWS only honors
   > **standard** OIDC claims (`aud`, `azp`, `iss`, `sub`) as condition
   > keys. Microsoft-specific claims (`oid`, `appid`, `tid`, `upn`) are
   > present in the JWT but **silently fail** if you reference them — you
   > get `AccessDenied` from STS with no useful detail.

### Step 4 — Attach a permissions policy

What can the role *do* once assumed? Console: open the role → **Permissions**
→ **Add permissions** → **Create inline policy**. JSON:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": ["s3:ListBucket"],
      "Resource": "arn:aws:s3:::<bucket>"
    },
    {
      "Effect": "Allow",
      "Action": ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"],
      "Resource": "arn:aws:s3:::<bucket>/*"
    }
  ]
}
```

Name it e.g. `FabricUser-OIDC-S3`. Save.

### Step 5 — (Optional) Allow longer sessions

By default `AssumeRoleWithWebIdentity` returns 1-hour credentials. To allow
up to 12 h: open the role → **Edit** → **Maximum session duration** → set
to e.g. `12 hours`. The notebook also has to ask for it via
`DurationSeconds` in `cell-federate`.

### Step 6 — Wire the role ARN into the notebook

In `notebook.ipynb`, `cell-identity`:

```python
IDENTITY_TO_ROLE = {
    ('<your-sub>', 'user'): 'arn:aws:iam::<acct>:role/FabricUser-OIDC',
}
AWS_REGION = 'us-west-2'
S3_BUCKET  = '<bucket>'
```

Run the cells. `cell-federate` will call `sts:AssumeRoleWithWebIdentity`
with the JWT and get back temporary AWS credentials; `cell-upload` will use
them to PUT a file. If the trust policy is wrong you'll see
`AccessDenied: Not authorized to perform sts:AssumeRoleWithWebIdentity` —
double-check `<acct>`, the provider URL trailing slash, the `aud`, and the
`sub`.

### Step 7 — (Optional) Adding more users

Each user has a different `sub` claim. Either:

- **One role for many users** — add each user's sub to a single trust-policy
  `:sub` condition (use `StringEquals` with an array of values), and add
  one entry per user to `IDENTITY_TO_ROLE` pointing at the same role ARN.
- **Per-user roles** — create a separate IAM role per user with its own
  trust policy and its own (possibly different) permissions, and map each
  `sub` to its own role ARN.

`setup.ps1` uses the single-role variant by default and adds both your
interactive user's sub *and* the workspace identity's sub on creation.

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

### 3. OIDC thumbprint is required at provider creation but isn't the trust pivot
AWS validates the JWT against the JWKS endpoint live, but
`create-open-id-connect-provider` still requires you to supply at least one
thumbprint. The script hardcodes the DigiCert Global Root G2 thumbprint
that all `sts.windows.net` URLs chain to. If Entra ever rotates that root
(rare), the value in `setup.ps1` must be updated.

## Identity → role mapping

Multiple users share one notebook by extending `IDENTITY_TO_ROLE`:

```python
IDENTITY_TO_ROLE = {
    ('<your-user-sub>', 'user'):
        'arn:aws:iam::<your-aws-account-id>:role/FabricUser-OIDC',
    ('<other-user-sub>', 'user'):
        'arn:aws:iam::<your-aws-account-id>:role/SomeOtherRole',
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
.\teardown.ps1 -AwsAccountId <your-aws-account-id>
# add -DeleteOidcProvider if you also want to remove the OIDC provider
```

## License

MIT (see source).
