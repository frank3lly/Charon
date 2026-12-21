# Packaging manifests (Spec 411)

These manifests are prepared for PR submission to external package managers.
They are **not merged** by the Charon release workflow; the release workflow
attaches the verified archives and `checksums.txt`, and maintainers submit the
PRs with the digests substituted:

| Channel | Manifest | Submission target |
|---|---|---|
| Homebrew tap | `packaging/homebrew/charon.rb` | `frank3lly/homebrew-charon` tap PR |
| Arch AUR (`charon-bin`) | `packaging/aur/PKGBUILD` | `https://aur.archlinux.org/packages/charon-bin` |
| Scoop | `packaging/scoop/charon.json` | ScoopInstaller/Main manifest PR |

Before submitting, replace each `UPDATE_FROM_...` digest with the matching
entry from the release `checksums.txt` (or the Windows zip SHA-256), and update
the version when preparing a new release. Record the opened PR links in the
release notes under "Packaging PRs".
