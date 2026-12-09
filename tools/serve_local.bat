@echo off
rem MHGC DRS local test: serves mhgc_drs.lua from this folder at http://127.0.0.1:8790/mhgc_drs.lua
rem Only this PC can reach it. Close this window to stop.
powershell -NoProfile -ExecutionPolicy Bypass -Command ^
  "$d = Split-Path -Parent '%~f0'; $l = New-Object Net.HttpListener; $l.Prefixes.Add('http://127.0.0.1:8790/'); $l.Start();" ^
  "Write-Host 'Serving' (Join-Path $d 'mhgc_drs.lua') 'at http://127.0.0.1:8790/mhgc_drs.lua - close window to stop';" ^
  "while ($l.IsListening) { $c = $l.GetContext(); $f = Join-Path $d 'mhgc_drs.lua';" ^
  "  if ($c.Request.Url.AbsolutePath -eq '/mhgc_drs.lua' -and (Test-Path $f)) { $b = [IO.File]::ReadAllBytes($f); $c.Response.ContentType = 'text/plain'; $c.Response.OutputStream.Write($b, 0, $b.Length); Write-Host (Get-Date -Format HH:mm:ss) 'served' $b.Length 'bytes' }" ^
  "  else { $c.Response.StatusCode = 404 }; $c.Response.Close() }"
