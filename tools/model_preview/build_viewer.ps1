param(
  [string]$GlbPath = "C:\LabShitAndPiss\Модели\CarrierStation\carrier_station.glb",
  [string]$OutHtml = "C:\LabShitAndPiss\tools\model_preview\viewer.html"
)
$tplPath = Join-Path $PSScriptRoot "template.html"
$tpl = [System.IO.File]::ReadAllText($tplPath, [System.Text.UTF8Encoding]::new($false))
$bytes = [System.IO.File]::ReadAllBytes($GlbPath)
$b64 = [System.Convert]::ToBase64String($bytes)
$name = [System.IO.Path]::GetFileName($GlbPath)
$html = $tpl.Replace("__MODEL_NAME__", $name).Replace("__MODEL_B64__", $b64)
[System.IO.File]::WriteAllText($OutHtml, $html, [System.Text.UTF8Encoding]::new($false))
Write-Output ("Built {0} ({1} bytes) from {2}" -f $OutHtml, $html.Length, $name)
