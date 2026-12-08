# Starts the agent (pc/agent.cpp) now and at every sign-in. Run it from the
# folder holding macscreen.exe and its DLLs (pc/build.sh's out/), with the
# Mac's Tailscale address and pairing key; the Mac's panel shows this exact
# command, ready to copy:
#   powershell -ExecutionPolicy Bypass -File install-agent.ps1 -Mac 100.x.y.z -Key XXXXX-XXXXX-XXXXX-XXXXX-XXXXX
# -Remove takes the agent out of sign-in, stops it and deletes the key.
param([string]$Mac, [string]$Key, [switch]$Remove)
$dir = $PSScriptRoot
$lnk = [Environment]::GetFolderPath('Startup') + '\Screen Stream agent.lnk'
if ($Remove) {
  Stop-Process -Name macscreen -ErrorAction SilentlyContinue
  Remove-Item $lnk, "$dir\pairing.key" -ErrorAction SilentlyContinue
  "removed $lnk"
  exit
}
# Tailscale's addresses are 100.64.0.0 to 100.127.255.255; anything else would
# send the agent somewhere outside Tailscale
if ($Mac -notmatch '^100\.(6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.(\d{1,3})\.(\d{1,3})$' -or
    [int]$Matches[2] -gt 255 -or [int]$Matches[3] -gt 255) {
  Write-Error "give the Mac's Tailscale address (100.64.x.x to 100.127.x.x): -Mac 100.x.y.z"
  exit 1
}
$k = ($Key -replace '[-\s]', '').ToUpper()
if ($k -notmatch '^[0-9A-HJKMNP-TV-Z]{25}$') {
  Write-Error "give the pairing key the Mac's panel shows: -Key XXXXX-XXXXX-XXXXX-XXXXX-XXXXX"
  exit 1
}
Stop-Process -Name macscreen -ErrorAction SilentlyContinue
[IO.File]::WriteAllText("$dir\pairing.key", $k)
$args = "--agent $Mac --log agent.log"
$s = (New-Object -ComObject WScript.Shell).CreateShortcut($lnk)
$s.TargetPath = "$dir\macscreen.exe"
$s.Arguments = $args
$s.WorkingDirectory = $dir
$s.Save()
Start-Sleep -Milliseconds 500
Start-Process -FilePath "$dir\macscreen.exe" -WorkingDirectory $dir -ArgumentList $args
"installed $lnk"
