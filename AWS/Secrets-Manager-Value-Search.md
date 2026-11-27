# Finding Which Secrets in AWS Secrets Manager Contain Given Value

## Purpose

Identify which secrets in AWS Secrets Manager contain a specific value (for example, an internal service endpoint such as `fe-chart-internal.apis.svc.cluster.local:8080`).

## Background

AWS Secrets Manager has **no search-by-value feature**. `list-secrets` can only filter by name, description, tags, and similar metadata. The only way to find a value is to:

1. List every secret.
2. Fetch each secret's value.
3. Compare it against the target string locally.

The scripts below print only the **secret names**, never the values, so nothing sensitive is written to the terminal.

## Prerequisites

| Requirement | Detail |
|---|---|
| IAM permissions | `secretsmanager:ListSecrets`, `secretsmanager:GetSecretValue` |
| KMS permissions | `kms:Decrypt` for secrets encrypted with a customer-managed key |
| Tools | AWS CLI v2, `grep`. Optional: Python 3 with `boto3` |

## Method: Bash (CLI)

```bash
VALUE="fe-chart-internal.apis.svc.cluster.local:8080"
REGION="ap-southeast-1"

for name in $(aws secretsmanager list-secrets --region "$REGION" \
    --query 'SecretList[].Name' --output text | tr '\t' '\n'); do
  if aws secretsmanager get-secret-value --region "$REGION" --secret-id "$name" \
      --query 'SecretString' --output text 2>/dev/null | grep -qF "$VALUE"; then
    echo "FOUND: $name"
  fi
done
```

How it works:

- `list-secrets` returns all secret names (the CLI paginates automatically).
- `get-secret-value` fetches each current value.
- `grep -qF` does a **fixed-string, substring** match (no regex), and prints nothing itself.
- `2>/dev/null` hides errors, so secrets you cannot read are silently skipped.

## Limitations

- **Silent failures:** with `2>/dev/null`, an `AccessDenied` or KMS error looks the same as "no match". 
- **Case sensitivity:** `grep -F` is case-sensitive. Add `-i` for case-insensitive matching.
- **Binary secrets:** the CLI example reads only `SecretString`. Binary secrets are skipped.
- **Old versions:** the CLI example checks only `AWSCURRENT`.
