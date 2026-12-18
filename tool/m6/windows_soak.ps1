# 在 example 目录内构建专用入口后运行。另存一份二进制，避免与后续构建争用文件。
param([string]$ResultDirectory = '..\build\validation\m6\windows-soak')
$ErrorActionPreference = 'Stop'
if (Test-Path $ResultDirectory) { throw "Use a fresh output directory: $ResultDirectory" }
$dir = (New-Item -Force -ItemType Directory -Path $ResultDirectory).FullName
Copy-Item -Path 'build\windows\x64\runner\Release' -Destination "$dir\bin" -Recurse
$log = "$dir\resources.jsonl"
$watch = [Diagnostics.Stopwatch]::StartNew()
$proc = Start-Process "$dir\bin\stream_audio_example.exe" -WorkingDirectory $dir -PassThru
while (!$proc.HasExited) {
    $proc.Refresh()
    if ($proc.HasExited) { break }
    $row = [ordered]@{
        elapsedMs = $watch.ElapsedMilliseconds
        pid = $proc.Id
        workingSetBytes = $proc.WorkingSet64
        privateBytes = $proc.PrivateMemorySize64
        threads = $proc.Threads.Count
        handles = $proc.HandleCount
        cpuMs = $proc.TotalProcessorTime.TotalMilliseconds
    }
    $row | ConvertTo-Json -Compress | Add-Content -Encoding Ascii -Path $log
    if ($proc.WaitForExit(30000)) { break }
}
Get-Content "$dir\playback.jsonl" -Tail 3
if ($proc.ExitCode -ne 0) { throw "Playback exited with code $($proc.ExitCode)" }
