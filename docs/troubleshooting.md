# Troubleshooting

Problems hit while running this project, with the cause and the fix.

## CI image push fails with 403 on a manifest HEAD

**Symptom.** In the `push-image` job, every layer is `Pushed`, then the step ends with:

```
unknown: unexpected status from HEAD request to https://<registry>/v2/vectorpipe/manifests/sha256:...: 403 Forbidden
```

The test and chart jobs pass. No tag is created in ECR, and no untagged image is left behind.

**Cause.** Nothing in the repo changed. GitHub moved `ubuntu-latest` from Ubuntu 24.04 to 26.04, which ships Docker 29.
Docker 29 pushes an image index with an attestation manifest (11 items pushed instead of 7), and then reads a manifest back
by its digest. Reading a manifest needs `ecr:BatchGetImage`, and the `vectorpipe-ci` role only had the push actions.

**Fix.** Add `ecr:BatchGetImage` to the CI role, on the `vectorpipe` repository only (`terraform/ci.tf`, statement
`EcrManifestRead`), apply the foundation layer, and rerun the failed job. The permission is read-only and works on any
Docker version; pinning `runs-on: ubuntu-24.04` would only postpone the problem.

When it was fixed, `main` didn't yet have `terraform/alerts.tf` (it arrived later through the commit queue), so an
untargeted foundation plan from `main` also wanted to destroy the SNS topic, subscription and DLQ alarm. The change was
applied with `terraform plan -target=aws_iam_role_policy.ci_push` (1 to change, 0 to add or destroy).

**Follow-up.** The build now runs `docker build --provenance=false`, so each push is one plain image manifest in ECR,
not an index plus two untagged children, and the "newest 10" lifecycle rule again means 10 builds.
