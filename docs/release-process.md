# Release process

This document is the authoritative procedure for releasing the two
independently versioned packages in this repository.

| Package | Version source | Changelog | Tag | Published artifacts |
| --- | --- | --- | --- | --- |
| `redis-client` | `redis-client.cabal` | `CHANGELOG.md` | `redis-client-vX.Y.Z.W` | GitHub Release with source distribution; `ghcr.io/sspeaks/redis-client` image |
| `hask-redis-mux` | `hask-redis-mux/hask-redis-mux.cabal` | `hask-redis-mux/CHANGELOG.md` | `hask-redis-mux-vX.Y.Z.W` | GitHub Release with source distribution; Hackage (manual) |

## Rules

1. Release only a package whose user-visible behavior changed. Release both
   from one commit only when the change intentionally ships both.
2. `hask-redis-mux` follows the Haskell PVP.
3. During development, the top changelog entry must read
   `## X.Y.Z.W -- Unreleased`, where `X.Y.Z.W` equals the package's Cabal
   version. A bare `## Unreleased` heading is invalid.
4. At release, the tag version, Cabal version, and top changelog entry
   (`## X.Y.Z.W -- YYYY-MM-DD`) must agree exactly. CI rejects the tag
   otherwise.
5. A pushed tag triggers `.github/workflows/docker-publish.yml`, which:
   - creates a GitHub Release named after the tag, using the package's top
     changelog entry as notes and attaching its Cabal source distribution;
   - for `redis-client` only, builds `.#dockerImage` from the committed
     `flake.lock` and pushes `X.Y.Z.W`, `sha-<12-hex-commit>`, and `latest` to
     `ghcr.io/sspeaks/redis-client`.
6. Hackage publication of `hask-redis-mux` is a manual step.
7. A tag is never moved or reused once any artifact has been published.

## Procedure

Run commands from the repository root inside the Nix development shell. Replace
`<package>` with `redis-client` or `hask-redis-mux`, `<tag>` with
`<package>-vX.Y.Z.W`, and `<dir>` with `.` or `hask-redis-mux`.

1. **Prepare.** Start from an up-to-date, clean `main`. If both packages are
   being released, complete this procedure for `hask-redis-mux` first.

   ```sh
   git switch main && git pull --ff-only && git status --short
   git switch -c release/<tag>
   ```

2. **Review the changelog.** Confirm the Cabal version and the top changelog
   entry describe every user-visible change since the previous tag of the same
   package.

   ```sh
   git log --oneline "$(git describe --tags --abbrev=0 --match '<package>-v*')"..HEAD -- <dir>
   ```

   For the first release of a package, review the full history instead.

3. **Date the entry.** In the package changelog, replace `Unreleased` with the
   release date in `YYYY-MM-DD` form.

4. **Validate.**

   ```sh
   nix-build
   make test
   (cd <dir> && cabal check)
   cabal sdist pkg:<package>
   make test-release-metadata
   ```

   Then run the tag-specific check for the package being released.

   `redis-client`:

   ```sh
   python3 scripts/check-release-metadata.py \
     --release-tag redis-client-vX.Y.Z.W \
     --commit-sha "$(git rev-parse HEAD)" \
     --docker-tag X.Y.Z.W \
     --docker-tag "sha-$(git rev-parse --short=12 HEAD)" \
     --docker-tag latest \
     --allow-latest
   ```

   `hask-redis-mux`:

   ```sh
   python3 scripts/check-release-metadata.py --release-tag hask-redis-mux-vX.Y.Z.W
   ```

5. **Merge.** Commit, push, and open a pull request titled `Release <tag>`.
   Changelogs are protected paths, so the maintainer merges it after the
   `build` check passes.

6. **Tag.** Lift the repository's tag ruleset, then tag the merge commit on
   `main` and push the tag. Restore the ruleset immediately afterwards.

   ```sh
   git switch main && git pull --ff-only
   git tag -a <tag> -m <tag>
   git push origin <tag>
   ```

7. **Monitor.** Confirm the *Publish Release Artifacts* workflow run for
   `<tag>` succeeds.

   ```sh
   gh run watch "$(gh run list --workflow docker-publish.yml --limit 1 --json databaseId --jq '.[0].databaseId')"
   ```

8. **Verify artifacts.**
   - Confirm the GitHub Release `<tag>` exists with the expected notes and
     source distribution: `gh release view <tag>`.
   - `redis-client`: confirm all three image tags resolve.

     ```sh
     for t in X.Y.Z.W "sha-$(git rev-parse --short=12 <tag>^{commit})" latest; do
       docker pull "ghcr.io/sspeaks/redis-client:$t"
     done
     ```

   - `hask-redis-mux`: upload the exact source distribution attached to the
     GitHub Release to Hackage, then publish its documentation.

     ```sh
     gh release download <tag> --pattern '*.tar.gz' --dir release-artifacts
     cabal upload --publish release-artifacts/hask-redis-mux-X.Y.Z.W.tar.gz
     cabal haddock --haddock-for-hackage pkg:hask-redis-mux
     cabal upload --documentation --publish dist-newstyle/hask-redis-mux-X.Y.Z.W-docs.tar.gz
     ```

     If the upload is deferred, record the reason on the GitHub Release.

9. **Open the next version.** In a follow-up pull request, bump the Cabal
   version to the next planned version and add a new top changelog entry
   `## X.Y.Z.W -- Unreleased` with that version.

## Failure recovery

- **Validation fails before any artifact is published:** delete the tag
  locally and remotely, delete any partial GitHub Release, fix the cause through
  a pull request, and restart from step 6.

  ```sh
  git tag -d <tag> && git push origin :refs/tags/<tag>
  gh release delete <tag> --yes
  ```

- **Any artifact has been published:** do not move or reuse the tag. Fix the
  problem through a pull request and release a new version.
