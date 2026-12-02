# Local patch release (temporary Actions-quota saver).
#
# Builds and publishes a Mnemark release from this machine while
# .github/workflows/release.yml is on workflow_dispatch only:
#   bump -> CHANGELOG -> gates -> commit/tag -> tauri build --no-sign ->
#   sign setup/portable/manifest -> portable exe + signed manifest -> GitHub
#   release via gh.
#
# Usage:
#   npm run release -- -SetupKey         # one-time: store the signing key, DPAPI-encrypted
#   npm run release                      # next patch of the Cargo.toml version
#   npm run release -- -Version 0.9.0    # explicit version
#   npm run release -- -DryRun           # preflight + plan, no mutations
#
# The minisign key is stored DPAPI-encrypted (CurrentUser) under
# %LOCALAPPDATA%\Mnemark-release\ — never in the registry environment, never in
# this repo, and outside %APPDATA%\Mnemark where the app keeps its data.
# -SetupKey also deletes any plaintext User environment copy. The key is
# decrypted into memory once and injected into the environment of the signer
# commands only, so npm/cargo/rustc never see it (see the build section).
# Rotation procedure: docs/release-key-rotation.md.
#
# Resume behavior: a run that stopped after the bump leaves Cargo.toml at the
# target version with no tag yet, so re-running the same command picks that
# version up (bump is skipped — CHANGELOG already has the section). Fill in
# CHANGELOG.md and re-run. Unrelated
# dirty/untracked files are allowed as long as they cannot affect the build
# (anything under src/ or src-tauri/, or root build inputs, must be clean —
# the binaries are built from this tree and must match the tag). Commit and
# tag steps are idempotent too: a run that stopped after tagging resumes
# cleanly. If the script stops after the tag was pushed, finish the upload
# manually: gh release create v<ver> ... <files>.
param(
    [string]$Version = "",
    [switch]$DryRun,
    [switch]$SetupKey
)

$ErrorActionPreference = "Stop"
Set-Location (Split-Path $PSScriptRoot -Parent)

# PS 5.1 Get-Content/Set-Content default to ANSI for BOM-less files, which
# corrupts UTF-8 Chinese text. Use .NET IO with explicit UTF-8 (no BOM).
$utf8 = New-Object System.Text.UTF8Encoding($false)

function Assert-NativeExit([string]$Name) {
    if ($LASTEXITCODE -ne 0) { throw "$Name failed (exit $LASTEXITCODE)" }
}

# ---------- signing key storage (DPAPI, CurrentUser) ----------
$keyDir = Join-Path $env:LOCALAPPDATA "Mnemark-release"
$keyFile = Join-Path $keyDir "release-key.dpapi"
$pwFile = Join-Path $keyDir "release-key-password.dpapi"
$dpapiEntropy = [System.Text.Encoding]::UTF8.GetBytes("Mnemark/release-key/v1")

function Protect-Secret([string]$Text, [string]$Path) {
    Add-Type -AssemblyName System.Security
    $bytes = [System.Security.Cryptography.ProtectedData]::Protect(
        [System.Text.Encoding]::UTF8.GetBytes($Text), $dpapiEntropy, "CurrentUser")
    [System.IO.File]::WriteAllBytes($Path, $bytes)
}

function Unprotect-Secret([string]$Path) {
    Add-Type -AssemblyName System.Security
    $bytes = [System.Security.Cryptography.ProtectedData]::Unprotect(
        [System.IO.File]::ReadAllBytes($Path), $dpapiEntropy, "CurrentUser")
    [System.Text.Encoding]::UTF8.GetString($bytes)
}

function Remove-KeyEnvironment {
    Remove-Item Env:TAURI_SIGNING_PRIVATE_KEY -ErrorAction SilentlyContinue
    Remove-Item Env:TAURI_SIGNING_PRIVATE_KEY_PASSWORD -ErrorAction SilentlyContinue
}

if ($SetupKey) {
    $raw = $env:TAURI_SIGNING_PRIVATE_KEY
    if (-not $raw) {
        Write-Host "Private key: paste the file PATH, or the key text itself."
        $first = (Read-Host "  first line").Trim()
        if ($first.StartsWith("untrusted comment:")) {
            # Raw minisign text is exactly two lines; a paste feeds them one
            # Read-Host call at a time.
            $raw = "$first`n$((Read-Host "  second line").Trim())"
        } else {
            $raw = $first
        }
    }
    # A dragged-in file shows up quoted; a pasted path often carries both.
    $raw = $raw.Trim().Trim('"').Trim("'").Trim()
    # Two valid shapes: the base64-wrapped key that `tauri signer generate -w`
    # writes (and that TAURI_SIGNING_PRIVATE_KEY requires), or the raw
    # "untrusted comment:" + base64 text pasted from a password manager.
    if (-not ($raw.StartsWith("dW50cnVzdGVkIGNvbW1lbnQ6") -or $raw.StartsWith("untrusted comment:"))) {
        $path = (Resolve-Path -LiteralPath $raw -ErrorAction SilentlyContinue).Path
        if (-not $path) {
            throw "Not a key and not an existing file: '$raw'"
        }
        $raw = [System.IO.File]::ReadAllText($path, $utf8).Trim()
        if (-not ($raw.StartsWith("dW50cnVzdGVkIGNvbW1lbnQ6") -or $raw.StartsWith("untrusted comment:"))) {
            throw "File is not a minisign private key: $path"
        }
    }
    if ($raw.StartsWith("untrusted comment:")) {
        if (-not $raw.EndsWith("`n")) { $raw += "`n" }
        $raw = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($raw))
    }
    # Cheap sanity check that survives a truncated paste (the signer's own
    # error message is much less clear).
    try { $decoded = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($raw)) }
    catch { throw "Key is not valid base64: $($_.Exception.Message)" }
    if (-not $decoded.StartsWith("untrusted comment:")) {
        throw "Decoded key is not a minisign private key (truncated paste?)"
    }

    $secure = Read-Host "Key password (blank when the key has none)" -AsSecureString
    $bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try { $pw = [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
    finally { [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }

    New-Item -ItemType Directory -Force $keyDir | Out-Null
    Protect-Secret $raw $keyFile
    if ($pw) { Protect-Secret $pw $pwFile } elseif (Test-Path $pwFile) { Remove-Item $pwFile -Force }
    Write-Host "Stored DPAPI-encrypted key: $keyFile"

    # A plaintext registry copy defeats the point of the encrypted store.
    $stale = [Environment]::GetEnvironmentVariable("TAURI_SIGNING_PRIVATE_KEY", "User")
    $stalePw = [Environment]::GetEnvironmentVariable("TAURI_SIGNING_PRIVATE_KEY_PASSWORD", "User")
    if ($stale -or $stalePw) {
        [Environment]::SetEnvironmentVariable("TAURI_SIGNING_PRIVATE_KEY", $null, "User")
        [Environment]::SetEnvironmentVariable("TAURI_SIGNING_PRIVATE_KEY_PASSWORD", $null, "User")
        Write-Host "Removed the plaintext User environment variables."
    }
    Remove-KeyEnvironment
    Write-Host "Done. Delete any other plaintext copy of the key now (that file is the whole secret)."
    exit 0
}

# Read from the shell env if present, then drop it immediately so it cannot
# reach the gates and build below. Env wins over the DPAPI store so a one-off
# run can use a borrowed key without overwriting the stored one.
$releaseKey = $env:TAURI_SIGNING_PRIVATE_KEY
$releasePassword = $env:TAURI_SIGNING_PRIVATE_KEY_PASSWORD
Remove-KeyEnvironment
$keySource = ""
if ($releaseKey) {
    $keySource = "environment (plaintext, exposed to this shell's history)"
} elseif (Test-Path $keyFile) {
    $releaseKey = Unprotect-Secret $keyFile
    if (Test-Path $pwFile) { $releasePassword = Unprotect-Secret $pwFile }
    $keySource = "DPAPI store"
}

# Injects the key only for the duration of one signer invocation.
function Invoke-Signed([string]$Name, [scriptblock]$Command) {
    $env:TAURI_SIGNING_PRIVATE_KEY = $releaseKey
    if ($releasePassword) { $env:TAURI_SIGNING_PRIVATE_KEY_PASSWORD = $releasePassword }
    try {
        & $Command
        if ($LASTEXITCODE -ne 0) { throw "$Name failed (exit $LASTEXITCODE)" }
    } finally {
        Remove-KeyEnvironment
    }
}

# ---------- preflight ----------
$problems = @()
# The push and tag below hardcode the mainline branch; refuse to release
# from anywhere else (also catches detached HEAD, which reports "").
$branch = git branch --show-current
if ($branch -ne "main") {
    $problems += "Release must run from 'main' (current branch: '$branch')"
}
if (-not (Get-Command gh -ErrorAction SilentlyContinue)) {
    $problems += "gh CLI not found"
} else {
    gh auth status 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { $problems += "gh is not authenticated (gh auth login)" }
}
if (-not $releaseKey) {
    $problems += "No signing key: run 'npm run release -- -SetupKey' once to store it DPAPI-encrypted"
} elseif ($keySource -like "environment*") {
    Write-Host "Note: key came from the shell environment. Prefer the DPAPI store (-SetupKey)."
}
# Empty password is a valid configuration (keys without a password); only the
# key itself is mandatory. Encrypted keys fail later with a clear error.
if (-not $releasePassword) {
    Write-Host "Note: no key password - OK for keys without one."
}

# ---------- version resolution ----------
$cargoPath = "src-tauri/Cargo.toml"
$current = (Select-String -Path $cargoPath -Pattern '^version = "([^"]+)"').Matches[0].Groups[1].Value
if (-not $current) { throw "Could not find package version in $cargoPath" }

if ($Version -eq "") {
    # Resume: a version bumped into Cargo.toml but not yet tagged is this run's
    # release. Only a shipped (tagged) version moves on to the next patch.
    $tagged = $false
    git rev-parse -q --verify "refs/tags/v$current" *> $null
    if ($LASTEXITCODE -eq 0) { $tagged = $true }
    if ($tagged) {
        $parts = $current.Split(".")
        $Version = "$($parts[0]).$($parts[1]).$([int]$parts[2] + 1)"
    } else {
        $Version = $current
        Write-Host "Resuming $current (no tag v$current yet)"
    }
}
if ($Version -notmatch '^\d+\.\d+\.\d+$') {
    throw "Version must be semver (e.g. 0.8.22), got: $Version"
}
$tag = "v$Version"
# Resume: an existing tag is acceptable only when it is already part of this
# branch's history (a previous run committed + tagged but stopped later).
if (git rev-parse -q --verify "refs/tags/$tag") {
    git merge-base --is-ancestor "refs/tags/$tag" HEAD
    if ($LASTEXITCODE -ne 0) { throw "Tag $tag already exists and is not on the current branch - refusing to resume" }
    Write-Host "Resuming: tag $tag already exists on this branch"
}

$changelogPath = "CHANGELOG.md"
$changelog = [System.IO.File]::ReadAllText($changelogPath, $utf8)
$hasSection = $changelog -match [regex]::Escape("## [$Version]")

# Bump output (resume mode: bump already ran in a previous attempt).
$bumpFiles = @("src-tauri/Cargo.toml", "src-tauri/Cargo.lock", "package.json", "package-lock.json", "CHANGELOG.md")

if ($DryRun) {
    Write-Host "Dry run - no changes were made."
    Write-Host "  current version : $current"
    Write-Host "  release version : $Version ($tag)"
    Write-Host "  changelog section: $(if ($hasSection) { 'present' } else { 'would be created by npm run bump' })"
    if ($problems) {
        Write-Host ""
        Write-Host "Preflight problems (real run would throw):"
        $problems | ForEach-Object { Write-Host "  - $_" }
    } else {
        Write-Host "Preflight: gh auth OK, signing key env OK."
    }
    Write-Host ""
    Write-Host "Signing key     : $(if ($keySource) { $keySource } else { 'MISSING' })"
    Write-Host "Plan: npm run bump -> gates (vitest/fmt/clippy/cargo test) -> cargo check"
    Write-Host "      -> commit 'chore(release): $Version' + tag $tag -> npx tauri build --no-sign"
    Write-Host "      -> sign setup.exe + portable exe + manifest (key injected per command only)"
    Write-Host "      -> portable exe + signed manifest + zip -> git push origin main $tag"
    Write-Host "      -> gh release create $tag with NSIS setup+sig, latest.json, portable exe+sig, manifest+sig, zip"
    exit 0
}

if ($problems) { $problems | ForEach-Object { Write-Host "PROBLEM: $_" }; throw "Preflight failed — fix the problems above and re-run." }

# ---------- bump (skip when resuming) ----------
if (-not $hasSection) {
    # The build happens from this working tree, so build-relevant paths must
    # be clean or the artifacts would not match the tag. Everything else
    # (docs, website/, agent-tooling dirs) is allowed and never committed.
    $buildRoots = @("src/", "src-tauri/", "index.html", "settings.html", "about.html", "tutorial.html", "vite.config.ts", "tsconfig.json")
    $dirty = @(git status --porcelain | ForEach-Object { $_.Substring(3) })
    $ambiguous = @($dirty | Where-Object { $bumpFiles -ccontains $_ })
    if ($ambiguous) { throw "These release files have uncommitted changes:`n$($ambiguous -join "`n")`nCommit or restore them before releasing." }
    $danger = @($dirty | Where-Object {
        $p = $_
        (@($buildRoots | Where-Object { $p.StartsWith($_) })).Count -gt 0
    })
    if ($danger) { throw "These changes affect the build and must be committed or stashed first (artifacts must match the tag):`n$($danger -join "`n")" }

    Write-Host "Bumping $current -> $Version"
    npm run bump -- $Version
    Assert-NativeExit "npm run bump"
} else {
    Write-Host "Resuming: $cargoPath and CHANGELOG already at $Version (bump skipped)"
}

# ---------- release notes ----------
$changelog = [System.IO.File]::ReadAllText($changelogPath, $utf8)
$m = [regex]::Match($changelog, "(?ms)^## \[$([regex]::Escape($Version))\].*?(?=^## \[|^\[\d|\z)")
if (-not $m.Success) { throw "CHANGELOG.md has no section for $Version" }
$notes = (($m.Value.Trim() -split "`r?`n") | Select-Object -Skip 1) -join "`n"
if ($notes -notmatch '(?m)^- ') {
    throw "CHANGELOG.md section [$Version] is an unfilled skeleton. Fill it in, save, and re-run this command (bump is skipped on re-run)."
}

# ---------- quality gates (same set as the A+B release job) ----------
Write-Host "Frontend tests"
npm test -- --run
Assert-NativeExit "npm test"

Write-Host "Check formatting"
cargo fmt --manifest-path src-tauri/Cargo.toml -- --check
Assert-NativeExit "cargo fmt"

Write-Host "Clippy (deny warnings)"
cargo clippy --manifest-path src-tauri/Cargo.toml --all-targets -- -D warnings
Assert-NativeExit "cargo clippy"

Write-Host "Rust tests"
cargo test --manifest-path src-tauri/Cargo.toml
Assert-NativeExit "cargo test"

# Cargo.lock must carry the bumped version (AGENTS.md release procedure).
cargo check --manifest-path src-tauri/Cargo.toml
Assert-NativeExit "cargo check"

# ---------- commit + tag ----------
git add -- $bumpFiles
git diff --cached --quiet -- $bumpFiles
if ($LASTEXITCODE -ne 0) {
    git commit -m "chore(release): $Version"
    Assert-NativeExit "git commit"
} else {
    Write-Host "Resuming: release commit for $Version already in history"
}
if (-not (git rev-parse -q --verify "refs/tags/$tag")) {
    git tag $tag
    Assert-NativeExit "git tag"
}

# ---------- unsigned build, then sign ----------
# --no-sign keeps the key out of npm/cargo/rustc child environments for the
# whole compile: a hijacked dependency, install script, or build.rs has
# nothing to steal. Only the signer calls below see it, one at a time.
Write-Host "Building release bundle (this compiles the release profile; takes a while)"
npx tauri build --no-sign
Assert-NativeExit "npx tauri build"

$bundle = "src-tauri/target/release/bundle"
$setup = Join-Path $bundle "nsis/Mnemark_${Version}_x64-setup.exe"
if (-not (Test-Path $setup)) { throw "NSIS setup not found: $setup" }
# --no-sign writes no .sig, so a leftover one belongs to an earlier build of
# this same version and would not match these bytes.
Remove-Item "$setup.sig" -Force -ErrorAction SilentlyContinue
Invoke-Signed "npx tauri signer sign (setup)" { npx tauri signer sign $setup }
if (-not (Test-Path "$setup.sig")) { throw "Updater signature not found: $setup.sig" }
# UNSIGNED-BUILD NOTE: --no-sign writes no .sig, and this script signs every
# artifact itself, so latest.json is always built from a fresh signature.
# tauri-action created latest.json in CI; a local tauri build does not, so
# generate it here. Shape mirrors the CI-generated file (checked against
# v0.8.21): the installed updater downloads this from the release assets.
# tauri's .sig file is already the base64-wrapped minisign text the updater
# expects — re-encoding it a second time yields an unparseable signature
# (this broke the v0.8.23 updater).
$sigB64 = [System.IO.File]::ReadAllText("$setup.sig", $utf8).Trim()
if (-not $sigB64.StartsWith("dW50cnVzdGVkIGNvbW1lbnQ6")) { throw "Unexpected .sig format: $setup.sig" }
$dlUrl = "https://github.com/LiuTouo/Mnemark/releases/download/$tag/Mnemark_${Version}_x64-setup.exe"
$platEntry = [ordered]@{ signature = $sigB64; url = $dlUrl }
$latestJson = [ordered]@{
    version   = $Version
    notes     = ""
    pub_date  = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
    platforms = [ordered]@{ "windows-x86_64" = $platEntry; "windows-x86_64-nsis" = $platEntry }
}
$latestPath = Join-Path $bundle "nsis/latest.json"
[System.IO.File]::WriteAllText($latestPath, ($latestJson | ConvertTo-Json -Depth 5), $utf8)

# ---------- portable exe + signed manifest (mirrors release.yml) ----------
$stage = Join-Path $env:TEMP "mnemark-release-$tag"
New-Item -ItemType Directory -Force $stage | Out-Null
Get-ChildItem $stage -Force | Remove-Item -Recurse -Force

$exeName = "Mnemark_${tag}_x64-portable.exe"
$exePath = Join-Path $stage $exeName
Copy-Item "src-tauri/target/release/mnemark.exe" $exePath

Invoke-Signed "npx tauri signer sign (portable exe)" { npx tauri signer sign $exePath }

$manifest = [ordered]@{
    repository   = "LiuTouo/Mnemark"
    version      = $Version
    channel      = "portable"
    architecture = "x86_64"
    file         = $exeName
    length       = (Get-Item $exePath).Length
    # .NET crypto, not Get-FileHash: that cmdlet fails to auto-load in some
    # local PS 5.1 environments (CI's pwsh 7 is unaffected).
    sha256       = [System.BitConverter]::ToString([System.Security.Cryptography.SHA256]::Create().ComputeHash([System.IO.File]::ReadAllBytes($exePath))).Replace("-", "").ToLowerInvariant()
}
$manifestPath = "$exePath.manifest.json"
# UTF-8 without BOM — the backend verifies the raw bytes it parsed.
[System.IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Compress), $utf8)
Invoke-Signed "npx tauri signer sign (manifest)" { npx tauri signer sign $manifestPath }

$zipPath = Join-Path $stage "$exeName.zip"
Compress-Archive -Path $exePath -DestinationPath $zipPath -Force

# ---------- publish ----------
git push origin main $tag
Assert-NativeExit "git push"

$assets = @(
    $setup, "$setup.sig", $latestPath,
    $exePath, "$exePath.sig", $manifestPath, "$manifestPath.sig", $zipPath
)
gh release create $tag --title "Mnemark v$Version" --notes=$notes @assets
Assert-NativeExit "gh release create"

Write-Host ""
Write-Host "Released $tag. Assets: $($assets.Count) files uploaded."
Write-Host "Verify: https://github.com/LiuTouo/Mnemark/releases/tag/$tag"
