# odio-ci

Shared CI plumbing for the [Odio](https://odio.love) packaging repos — the
reusable workflows, composite actions and pinned base images behind
[odio-qbz](https://github.com/b0bbywan/odio-qbz),
[odio-mympd](https://github.com/b0bbywan/odio-mympd) and friends, all of which
feed the [Odio APT repository](https://apt.odio.love).

## Why this exists, and why it is not a monorepo

The obvious alternative was one repo building every package. It was rejected for
a concrete reason: `odio-apt-repo` resolves **one release stream per source
repo** — `gh release list --repo b0bbywan/<repo>` takes the latest stable and the
latest prerelease, then pulls `*.deb` off each. A single repo has a single
release stream, so it would need prefixed tags (`qbzd/v2.0.2`), per-package
"latest" resolution, and per-package asset filtering — reworking a contract that
also serves `go-odio-api`, `mpd2mpris` and `snapclientmpris`. A tag would also
stop meaning "this upstream version", which is what makes the current model
legible.

Two more reasons: an emulated armhf build runs for hours, so a shared repo makes
a broken build for one package sit between you and another package's release;
and `b0bbywan/spotifyd` is a *fork* carrying source and patches, not a build-only
repo, so it could not join without separating the two.

What was genuinely duplicated is the plumbing, so that is what lives here. The
**build itself stays in each repo**, because it really does differ — myMPD is
C/CMake delegating to upstream's `build.sh pkgdebian`, qbzd is a Rust workspace
with our own nfpm config and patches.

## Contents

| | what |
|---|---|
| `.github/workflows/watch-upstream.yml` | reusable — poll an upstream repo, tag this one on a new release |
| `.github/workflows/release.yml` | reusable — artifacts (`.deb`, plus any `.pkg.tar.zst`) → GitHub Release → APT repo dispatch |
| `actions/resolve-version` | composite — tag/branch/dispatch → upstream tag + Debian version |
| `actions/check-binary` | composite — static ELF gates (machine, ARM baseline, glibc floor) |
| `images/pins.env` | pinned base images, with the rationale for each |

## Versioning — pin exactly, no floating alias

Callers pin an **exact** version, never `@main` and never a floating major:

```yaml
uses: b0bbywan/odio-ci/actions/resolve-version@v1.0.0
```

There is deliberately no `v1` alias. The usual action-versioning trick — keep a
`v1` tag and move it forward on every release — is incompatible with GitHub's
**immutable releases**: once a Release is published for a tag, that tag is
frozen, so `v1` could never be re-pointed. Rather than keep a mutable tag that
must never get a Release attached, this repo publishes only immutable
`vX.Y.Z` releases and expects callers to bump deliberately.

Dependabot's `github-actions` ecosystem updates `uses:` refs, reusable workflows
included, so bumping is a PR rather than manual work. Consuming repos want:

```yaml
# .github/dependabot.yml
version: 2
updates:
  - package-ecosystem: github-actions
    directory: /
    schedule: { interval: weekly }
```

Immutable releases are worth enabling on the *package* repos too: it stops a
published `.deb` asset from being swapped after `odio-apt-repo` has indexed it.
One constraint comes with it — assets can only be attached before the release is
published, so the "create the release in one workflow, attach more arches from
another" pattern stops working. `release.yml` attaches every asset to a draft,
then publishes it, once every arch has succeeded.

## `actions/resolve-version`

Encodes the odio tagging convention: **a tag on the packaging repo is the
upstream version it packages.**

```yaml
- id: v
  uses: b0bbywan/odio-ci/actions/resolve-version@v1.2.0
  with:
    upstream_repo: vicrodh/qbz
    upstream_tag: ${{ github.event.inputs.upstream_tag }}   # dispatch only
```

| trigger | upstream tag | package version |
|---|---|---|
| push `v2.0.2` | `v2.0.2` | `2.0.2` |
| push `v2.0.2-rc1` | `v2.0.2` | `2.0.2~rc1`, prerelease |
| push a branch | upstream's latest release | `2.0.2+ci.3eaf6db` |
| dispatch w/ `v2.0.1` | `v2.0.1` | `2.0.1` |

Two details that matter. The prerelease suffix is stripped to get the upstream
tag, because `v2.0.2-rc1` of the *packaging* repo is a repackaging attempt of
upstream `v2.0.2`. And the version uses `~rc1`, not `-rc1`: Debian sorts `~`
below nothing, so `2.0.2~rc1 < 2.0.2`. With a dash the prerelease sorts *above*
the final release and apt never upgrades off it.

## `actions/check-binary`

The static gates — the ones provable from the ELF, so they need neither the
target hardware nor QEMU:

```yaml
- uses: b0bbywan/odio-ci/actions/check-binary@v1.2.0
  with:
    binary: dist/stage-armhf/qbzd
    arch: armhf
    expect_cpu_arch: v6     # omit for arches with no baseline constraint
    glibc_max: '2.36'
```

Runtime checks — does it start, does `--version` answer — deliberately stay in
the per-arch builder container, where execution is native. They cannot be done
here for a foreign arch.

Every gate is here because something shipped, or nearly shipped, wrong:

- **ELF machine** — a build that quietly fell back to the host arch.
- **`Tag_CPU_arch`** — an armhf build assembled as ARMv7 `SIGILL`s on a Pi 1 /
  Zero. The attribute records the highest architecture of *any* input object, so
  a single armv7 object — typically hand-written asm — raises the whole binary.
  This is not hypothetical: see `images/pins.env`.
- **glibc floor** — a builder on a newer base silently raises the floor and the
  package stops installing on Raspberry Pi OS.
- **`NEEDED` listing** — informational, but it is how packaging bugs surface.
  Cross-check it against the package's `Depends`; it is what revealed that a
  `libjack` dependency was declared but never actually linked.

`readelf`/`objdump` output is parsed under `LC_ALL=C`, because binutils
translates its field labels and a French locale silently emptied a gate.

## `images/pins.env`

One place for the base images, so they cannot drift between repos. The short
version: trixie everywhere, because it is the release the APT repo targets —
its `Depends` name trixie packages (`libssl3t64` and the like), and on armhf the
64-bit `time_t` transition changed library ABIs, so one package cannot serve
bookworm and trixie; plain Debian on native runners for amd64 and arm64; and a
Raspberry Pi OS rootfs for armhf only, at the same date as the image
[odios](https://github.com/b0bbywan/odios) ships — Debian has no armv6
hard-float port, and the ARM CPU baseline is set by the assembler's default
`-march`, not by the Rust target. Read the file, the reasoning is in the
comments.

## License

[MIT](LICENSE).
