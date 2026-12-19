$tpl = [System.IO.File]::ReadAllText("$PSScriptRoot\compare_template.html", [System.Text.UTF8Encoding]::new($false))
$stB64 = [System.Convert]::ToBase64String([System.IO.File]::ReadAllBytes("C:\LabShitAndPiss\Модели\CarrierStation\carrier_station.glb"))
$drB64 = [System.Convert]::ToBase64String([System.IO.File]::ReadAllBytes("C:\LabShitAndPiss\Модели\CarrierStation\carrier_drone.glb"))
$fpvB64 = [System.Convert]::ToBase64String([System.IO.File]::ReadAllBytes("C:\LabShitAndPiss\Модели\CarrierStation\drone_station_ref.glb"))
$colbaB64 = [System.Convert]::ToBase64String([System.IO.File]::ReadAllBytes("C:\LabShitAndPiss\Модели\Turrets\colba_l0.glb"))
$html = $tpl.Replace("__STATION_B64__", $stB64).Replace("__DRONE_B64__", $drB64).Replace("__FPV_B64__", $fpvB64).Replace("__COLBA_B64__", $colbaB64)
$out = "$PSScriptRoot\viewer_compare.html"
[System.IO.File]::WriteAllText($out, $html, [System.Text.UTF8Encoding]::new($false))
Write-Output ("Built {0} ({1} bytes)" -f $out, $html.Length)
