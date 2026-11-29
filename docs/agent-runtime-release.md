# Agent Runtime Signed Release Contract

`Agent-Runtime-Bump.yml` runs at UTC minute 0 every hour. Multica and the
reviewed vendored extension are source-controlled inputs; Pi, CommandCode and
the default Pi extensions are a **latest-at-build catalog**. A candidate build
resolves those packages, dynamically aligns every discovered
`@earendil-works/*` package to the resolved Pi generation, then imports every
extension through Pi's Jiti loader before it can publish anything.

Every manually dispatched run constructs the latest registry candidate for both musl
architectures, checks native dependencies, and compares its generated
`input_sha256` with the signed stable channel. It advances the immutable runtime
sequence and publishes only when the verified candidate differs or the channel
is incomplete. `force_release=true` remains available for an intentional
republish even when the candidate is byte-for-byte equivalent.

Dispatches on a branch other than `main` build and probe both complete musl
generations but never advance the release sequence, commit inputs, sign or
publish the stable channel. This provides a safe CI gate for runtime repair PRs;
`force_release` cannot override the branch boundary.

The release is an all-or-nothing stack. A router must never run `npm install
latest`, `pnpm update`, or CLI self-update from the Runtime Manager. Registry
resolution belongs only to the CI staging directory; the installed generation
contains its exact generated lockfile and resolution report.

## Artifacts

For each architecture the release contains:

- `agent-runtime-<runtime_release>-<arch>-musl.tar.gz`
- its detached `*.manifest.json` and `*.manifest.json.sig`
- one signed `index.json` and `index.json.sig`

The manifest declares the monotonic `runtime_release`, architecture and musl
contract, Node ABI, the exact uv/CPython 3.13 base contract, every component version, lock SHA256,
critical executable SHA256 values, bundle SHA256, and the minimum free-space
requirement. `index.json` lists both architectures and only relative artifact
names; the device resolves them from its configured release base URL.

The manifest is deliberately detached. Including an archive's own SHA256 in
that archive would be a hash cycle. `agent-runtime` verifies the signed
detached manifest and payload before extraction, then writes that exact
manifest to `<generation>/manifest.json`. Consequently the installed
generation root always contains `manifest.json`, without compromising the
bundle hash.

## Signing key contract

The private Ed25519/usign key exists only in GitHub Actions secret
`AGENT_RUNTIME_USIGN_SECRET_KEY`. It is written to a `0600` runner-temporary
file and removed after signing. Do not generate, commit, or store a private key
in this repository.

The matching public key is a normal firmware input at
`/etc/agent-runtime/usign.pub` (repository overlay path
`files/etc/agent-runtime/usign.pub`). A non-dry-run workflow refuses to start
without that file and rejects a secret that does not derive to the same public
key. The public key must be rotated by a firmware release; a runtime update
cannot rotate it. The release base URL is supplied on device by
`/etc/agent-runtime/release-url`.

## Local release checks

The scripts are deliberately split so CI and a maintainer can inspect each
boundary:

```sh
Scripts/build_agent_runtime_generation.sh --arch arm64 --output /tmp/generation-arm64
Scripts/package_agent_runtime_bundle.sh --source /tmp/generation-arm64 --output /tmp/release --arch arm64 --runtime-release 123
Scripts/verify_agent_runtime_bundle.sh --bundle /tmp/release/agent-runtime-123-arm64-musl.tar.gz --manifest /tmp/release/agent-runtime-123-arm64-musl.manifest.json
```

Signing and publication require the actual public key, private secret, and
GitHub credentials; they are not development fallbacks. `tests/test_agent_runtime_release_pipeline.sh`
covers release shape and the explicit missing-secret failure path.
