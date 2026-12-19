# Fetches vendored dependencies for the URnetwork Windows solution:
#   - Wintun (pinned, upstream-signed) from wintun.net
#   - the URnetwork SDK Windows zip built by sdk/cgo, and generates import libs
#   - zxing-cpp (pinned source release), built headless as a static lib: the QR
#     DECODER the extender import sheet reads a chosen image with. The ENCODER
#     is not here - third_party/qrcodegen is two committed files (EXTENDER.md
#     K7, K8)
#
# Run from a Developer PowerShell (needs lib.exe on PATH for the import libs).
#
# SPDX-License-Identifier: MPL-2.0
[CmdletBinding()]
param(
  # path to sdk/cgo/build/URnetworkSdkWindows.zip (built on the macOS build server)
  [string]$SdkZip = "$PSScriptRoot\..\..\..\sdk\cgo\build\URnetworkSdkWindows.zip",
  [string]$WintunVersion = "0.14.1",
  [string]$ZXingVersion = "2.2.1",
  [ValidateSet("x64", "ARM64")][string[]]$Platforms = @("x64", "ARM64"),
  # Which configurations to build zxing-cpp for. The app links the ZXing.lib
  # matching its own configuration (/MD vs /MDd must match LNK2038-wise), so the
  # default builds BOTH: a Debug app build must never pick up a Release ZXing.lib.
  [ValidateSet("Debug", "Release")][string[]]$ZXingConfigurations = @("Debug", "Release"),
  # zxing-cpp is a cmake build of a few hundred files; skipping it is for an
  # inner loop that is not touching the extender import sheet
  [switch]$SkipZXing
)

$ErrorActionPreference = "Stop"
$thirdParty = Join-Path $PSScriptRoot "..\third_party"

# --- Wintun (pinned like Mullvad: verify SHA256 + Authenticode signer) ---------
# Pins (verify against wintun.net before bumping the version):
$WintunSha256 = "07C256185D6EE3652E09FA55C0B673E2624B565E02C4B9091C79CA7D2F24EF51"
$WintunSignerThumbprint = "DF98E075A012ED8C86FBCF14854B8F9555CB3D45"

$wintunDir = Join-Path $thirdParty "wintun"
# Cache the pinned zip in the VM rather than re-fetching every build. This used
# to be an unconditional download with no retry, so a momentary DNS blip inside
# the VM ("The remote name could not be resolved: 'www.wintun.net'") killed a
# build that had already compiled the whole cgo SDK. Caching is safe precisely
# because the artifact is pinned: the SHA256 below is verified on every run, so
# a stale, truncated or tampered cache entry fails exactly as a bad download
# would. The version is in the filename, so bumping $WintunVersion misses the
# cache and re-downloads.
$wintunCache = Join-Path $thirdParty "cache"
New-Item -ItemType Directory -Force -Path $wintunCache | Out-Null
$wintunZip = Join-Path $wintunCache "wintun-$WintunVersion.zip"

function Test-WintunZip {
  if (-not (Test-Path $wintunZip)) { return $false }
  return (Get-FileHash -Algorithm SHA256 $wintunZip).Hash -eq $WintunSha256
}

if (Test-WintunZip) {
  Write-Host "Wintun $WintunVersion already cached (sha256 verified)"
} else {
  Remove-Item -Force $wintunZip -ErrorAction SilentlyContinue
  # Three attempts: the failure mode seen in practice is transient DNS inside
  # the VM, which usually clears within seconds.
  $downloaded = $false
  foreach ($attempt in 1..3) {
    try {
      Write-Host "Downloading Wintun $WintunVersion (attempt $attempt/3) ..."
      Invoke-WebRequest -Uri "https://www.wintun.net/builds/wintun-$WintunVersion.zip" -OutFile $wintunZip
      $downloaded = $true
      break
    } catch {
      Write-Host "  download failed: $($_.Exception.Message)"
      Remove-Item -Force $wintunZip -ErrorAction SilentlyContinue
      if ($attempt -lt 3) { Start-Sleep -Seconds (5 * $attempt) }
    }
  }
  if (-not $downloaded) {
    throw "Wintun $WintunVersion download failed after 3 attempts (last error above). The VM could not reach www.wintun.net."
  }
}

$actual = (Get-FileHash -Algorithm SHA256 $wintunZip).Hash
if ($actual -ne $WintunSha256) {
  throw "Wintun SHA256 mismatch: expected $WintunSha256, got $actual"
}

$wintunExtract = Join-Path $env:TEMP "wintun-extract"
Remove-Item -Recurse -Force $wintunExtract -ErrorAction SilentlyContinue
Expand-Archive -Path $wintunZip -DestinationPath $wintunExtract

# verify the upstream Authenticode signer on each dll we ship
Get-ChildItem "$wintunExtract\wintun\bin" -Recurse -Filter wintun.dll | ForEach-Object {
  $sig = Get-AuthenticodeSignature $_.FullName
  if ($sig.Status -ne "Valid") { throw "Wintun dll $($_.FullName) not validly signed: $($sig.Status)" }
  $tp = $sig.SignerCertificate.Thumbprint
  if ($tp -ne $WintunSignerThumbprint) { throw "Wintun signer thumbprint mismatch: $tp" }
}

New-Item -ItemType Directory -Force -Path $wintunDir | Out-Null
Copy-Item "$wintunExtract\wintun\include\wintun.h" "$wintunDir\wintun.h" -Force
$architectures = foreach ($platform in $Platforms) {
  if ($platform -eq "ARM64") { "arm64" } else { "amd64" }
}
foreach ($architecture in $architectures) {
  $wintunArchitectureDir = Join-Path $wintunDir "bin\$architecture"
  New-Item -ItemType Directory -Force -Path $wintunArchitectureDir | Out-Null
  Copy-Item "$wintunExtract\wintun\bin\$architecture\wintun.dll" `
    (Join-Path $wintunArchitectureDir "wintun.dll") -Force
}

# Preserve Wintun's license next to the vendored DLL for third-party attribution
# (the prebuilt binaries are permissively licensed for redistribution; see
# THIRD-PARTY-NOTICES.txt, which the MSI ships). Prefer the copy inside the zip;
# if this version's zip doesn't carry one, fetch the pinned upstream text.
$wintunLicense = Get-ChildItem "$wintunExtract\wintun" -Recurse -File -ErrorAction SilentlyContinue |
  Where-Object { $_.Name -match '(?i)licen[cs]e' } | Select-Object -First 1
if ($wintunLicense) {
  Copy-Item $wintunLicense.FullName "$wintunDir\wintun-license.txt" -Force
} else {
  Invoke-WebRequest -Uri "https://raw.githubusercontent.com/WireGuard/wintun/$WintunVersion/prebuilt-binaries-license.txt" -OutFile "$wintunDir\wintun-license.txt"
}
Write-Host "Wintun OK (signer + hash verified)."

# --- zxing-cpp (QR decode for the extender import sheet) -----------------------
# Source release, pinned by sha256 and built HERE rather than pulled as a
# binary: upstream publishes no windows binaries, and vcpkg's MSBuild
# integration collides with the Windows App SDK (see the nlohmann note below).
# BUILD_WRITERS is OFF - the app never encodes with this; encoding is
# third_party/qrcodegen, two committed files (EXTENDER.md K7, K8). Examples are
# off too, which is what keeps the FetchContent of stb out of this build, so the
# configure step needs no network beyond the zip above.
#
# One ZXing.lib PER (platform, configuration): a Debug app links /MDd objects,
# a Release app links /MD ones, and mixing them fails the link with LNK2038.
# The Debug cmake build defaults to /MDd, matching the app's Debug RuntimeLibrary.
#
# The pin is the sha256 of github's tag archive. If a future re-roll of that
# archive changes the bytes, update the pin in a reviewed change - never relax
# the check.
$ZXingSha256 = "71D9288F0637D321EE6823D8C27E684E9A00D4FFB92F18AFF95FB5342CB6521D"
$zxingDir = Join-Path $thirdParty "zxing-cpp"
$zxingMissing = $false
foreach ($platform in $Platforms) {
  foreach ($config in $ZXingConfigurations) {
    if (-not (Test-Path (Join-Path $zxingDir "lib\$platform\$config\ZXing.lib"))) { $zxingMissing = $true }
  }
}
$zxingBuilt = (Test-Path (Join-Path $zxingDir "include\ZXing\ReadBarcode.h")) -and -not $zxingMissing
if ($SkipZXing) {
  Write-Host "zxing-cpp skipped (-SkipZXing)."
} elseif ($zxingBuilt) {
  Write-Host "zxing-cpp $ZXingVersion already built."
} else {
  if (-not (Get-Command cmake -ErrorAction SilentlyContinue)) {
    throw "cmake not found on PATH; zxing-cpp needs it (or re-run with -SkipZXing)"
  }
  $zxingZip = Join-Path $wintunCache "zxing-cpp-$ZXingVersion.zip"
