$tpl = [System.IO.File]::ReadAllText("$PSScriptRoot\drone_template.html", [System.Text.UTF8Encoding]::new($false))
$drB64 = [System.Convert]::ToBase64String([System.IO.File]::ReadAllBytes("C:\LabShitAndPiss\Модели\CarrierStation\carrier_drone.glb"))
$html = $tpl.Replace("__DRONE_B64__", $drB64)
$out = "$PSScriptRoot\viewer_drone.html"
[System.IO.File]::WriteAllText($out, $html, [System.Text.UTF8Encoding]::new($false))
Write-Output ("Built {0} ({1} bytes)" -f $out, $html.Length)
