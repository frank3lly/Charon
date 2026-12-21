# Installing Charon

> **Read this first (MITM trust warning).** Charon is an intercepting proxy.
> To inspect HTTPS traffic it generates a local Root Certificate Authority and
> forges leaf certificates on the fly. Installing that Root CA in a browser or
> operating-system trust store means that anyone who obtains the CA private key
> can impersonate **any** HTTPS site to that machine. Only install the CA on a
> device you control, protect the private key, and remove the CA when you are
> done testing. Never install a CA from an untrusted source.

## 1. Download and verify

Release artifacts are published on the GitHub Releases page for each tagged
version. Five targets are produced:

- `charon-<version>-x86_64-linux.tar.gz`
- `charon-<version>-aarch64-linux.tar.gz`
- `charon-<version>-x86_64-macos.tar.gz`
- `charon-<version>-aarch64-macos.tar.gz`
- `charon-<version>-x86_64-windows-gnu.tar.gz` and a Windows zip convenience
  artifact `charon-x86_64-windows.zip`

Each archive contains the executable, `README.md`, `LICENSE`, `CHANGELOG.md`,
`charon.1`, `INSTALL.md`, and `minisign.pub`.

Verify checksums and the minisign signature **before** running a binary:

```sh
# Linux / macOS
sha256sum -c checksums.txt        # Linux
shasum -a 256 -c checksums.txt    # macOS

minisign -Vm charon-1.0.0-x86_64-linux.tar.gz \
  -p docs/minisign.pub
# Expected output: Signature and comment signature verified
# Trusted comment: timestamp:... file:charon-1.0.0-x86_64-linux.tar.gz

# Windows (PowerShell)
Get-FileHash .\charon-x86_64-windows.zip -Algorithm SHA256
minisign -Vm .\charon-1.0.0-x86_64-windows-gnu.tar.gz -p .\minisign.pub
```

The committed public key is [`docs/minisign.pub`](../docs/minisign.pub). Release
notes print its key id and require `MINISIGN_SECRET_KEY` in the protected
release environment; a signature that does not verify with this key must not
be installed. Records are attested in the release notes with the exact Zig
version (`0.14.0`) and commit SHA.

## 2. Install the binary

### Linux / macOS

```sh
tar -xzf charon-1.0.0-x86_64-linux.tar.gz
sudo install -m 0755 charon-1.0.0-x86_64-linux/charon /usr/local/bin/charon
charon --version   # charon 1.0.0
```

Linux builds link the system OpenSSL (`libssl3`/`libcrypto3` on Debian/Ubuntu:
`sudo apt-get install -y libssl3`). ARM64 Linux and macOS artifacts use the
built-in fallback TLS when OpenSSL is unavailable at build time; check release
notes for the per-artifact build profile.

### Windows

Extract `charon-x86_64-windows.zip` (or the `.tar.gz`) and place `charon.exe`
on `PATH`. Run it from **Windows Terminal** or another console with Windows 10+
virtual terminal processing enabled. Legacy consoles without VT support are
refused with a readable message instead of emitting garbled escape sequences.
Raw input uses `ReadConsoleInputW`; `Ctrl+Enter` maps natively to the send
gesture (`VK_RETURN` + `LEFT_CTRL_PRESSED`). See the `windows` help topic and
`docs/charon.1` for details.

### Package managers

Prepared manifests live under `packaging/`:

- Homebrew tap: `packaging/homebrew/charon.rb`
- Arch AUR (`charon-bin`): `packaging/aur/PKGBUILD`
- Scoop (Windows): `packaging/scoop/charon.json`

They contain the release URLs and checksum placeholders that are updated from
`checksums.txt` when the corresponding package-manager PR is opened (PRs are
submitted for review, not merged directly by the release workflow). Until a
package is accepted, use the verified archives above.

### Build from source

Requirements: Zig **0.14.0** and, on Linux, OpenSSL development files
(`sudo apt-get install -y libssl-dev`). Windows native builds and cross builds
do not require an OpenSSL installation.

```sh
git clone https://github.com/frank3lly/Charon.git
cd Charon
zig build -Doptimize=ReleaseSafe
./zig-out/bin/charon --version
zig build test --summary all
zig build test-integration
zig build check-docs
```

Cross-compile from Linux:

```sh
zig build -Dtarget=x86_64-windows-gnu
zig build -Dtarget=aarch64-linux-gnu
```

Build deterministic release archives and checksums:

```sh
zig build package -- --out-dir dist
# or a subset while iterating:
zig build package -- --out-dir dist --target x86_64-linux
```

## 3. First run and CA trust setup

On first start Charon creates a local Root CA and prints its SHA-256
fingerprint plus platform trust instructions:

- Linux/macOS: `~/.config/charon/ca/cert.pem` and `charon.key`
  (or `$XDG_CONFIG_HOME/charon/ca/`).
- Windows: `%APPDATA%\charon\ca\cert.pem` and `charon.key`.

The private key is written with owner-only permissions on POSIX and is never
exported over the network by Charon. Back it up only if you understand the
risk; deleting the CA directory and restarting generates a fresh CA.

### Linux

Debian/Ubuntu (system trust store):

```sh
sudo cp ~/.config/charon/ca/cert.pem /usr/local/share/ca-certificates/charon.crt
sudo update-ca-certificates
# Verify through the proxy
curl -x http://127.0.0.1:8080 https://example.com
```

Fedora/RHEL:

```sh
sudo cp ~/.config/charon/ca/cert.pem /etc/pki/ca-trust/source/anchors/charon.crt
sudo update-ca-trust
```

Arch Linux:

```sh
sudo trust anchor --store ~/.config/charon/ca/cert.pem
```

Firefox uses its own trust store: open **Settings → Privacy & Security →
Certificates → View Certificates → Authorities → Import**, select `cert.pem`,
and enable "Trust this CA to identify websites". Chrome/Chromium on Linux may
use NSS (`certutil -d sql:$HOME/.pki/nssdb -A -t "C,," -n "Charon Root CA" -i cert.pem`);
on many systems it uses the system trust store updated above.

### macOS

System keychain:

```sh
sudo security add-trusted-cert -d -r trustRoot \
  -k /Library/Keychains/System.keychain ~/.config/charon/ca/cert.pem
```

Firefox: import `cert.pem` manually via **Settings → Privacy & Security →
Certificates → View Certificates → Authorities → Import**.

To remove trust later:

```sh
sudo security delete-certificate -c "Charon Root CA" /Library/Keychains/System.keychain
```

### Windows

Current-user Root store (no administrator prompt; use `LocalMachine` for all
users):

```powershell
certutil -user -addstore Root "$env:APPDATA\charon\ca\cert.pem"
# or PowerShell:
Import-Certificate -FilePath "$env:APPDATA\charon\ca\cert.pem" `
  -CertStoreLocation Cert:\CurrentUser\Root
```

Firefox has its own store: **Settings → Privacy & Security → Certificates →
View Certificates → Authorities → Import**, select `cert.pem`, and enable
"Trust this CA to identify websites".

Remove it with:

```powershell
certutil -user -delstore Root "<thumbprint shown by certutil -user -store Root>"
```

Or open `certmgr.msc` → Trusted Root Certification Authorities →
Certificates and delete the Charon certificate.

## 4. Quick smoke test

```sh
# Terminal 1: an upstream fixture
python3 -m http.server 18081 --bind 127.0.0.1

# Terminal 2: Charon
charon --port 8080

# Terminal 3: request through the proxy (ignore localhost bypass vars)
NO_PROXY= no_proxy= curl -x http://127.0.0.1:8080 http://127.0.0.1:18081/
NO_PROXY= no_proxy= curl -x http://127.0.0.1:8080 https://example.com
```

If HTTPS fails with a certificate warning, the CA is not trusted by the client
yet; re-check the per-OS steps above. To inspect upstream TLS issues use
`--insecure-upstream` only against test systems you control.

## 5. Uninstall and clean up

1. Remove the trusted CA using the platform steps above (always do this on
   shared or non-test machines).
2. Delete `~/.config/charon/` (Linux/macOS) or `%APPDATA%\charon\` (Windows),
   which removes the Root CA, config, and plugin directory.
3. Remove the `charon` executable / `charon.exe` and any extracted release
   directory.
