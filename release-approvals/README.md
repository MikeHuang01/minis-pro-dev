# Release approvals

No approval record is committed for R17. R17 is a private candidate delivered
through Actions artifacts and the local handoff only; it must not be published
to a public release before the owner tests it.

`../.github/workflows/release.yml` exists so later promotion is deliberately
separate from builds. It is manual-only, runs in the protected `release`
environment and accepts only an owner-committed `release-approvals/<name>.json`
whose exact `run_id`, `source_sha`, TIPA/IPA SHA-256 and notes are approved.

Do not create such a record until the owner has reviewed the tested bytes and
explicitly authorized that exact publication. Configure the environment's
required reviewer separately; without that protection the workflow fails
closed only if the owner does not dispatch it, so do not dispatch it.
