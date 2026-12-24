# Exactly: Start-Fenster vor dem Spielstart (wird im Instanzordner des Exactly-Launchers von Hand aufgerufen).
# Prueft die Pack-Version, laesst den packwiz-Installer mit seinem Fortschrittsbalken laufen und
# erlaubt "Starten" nur, wenn alles auf dem neuesten Stand ist. "Beenden" bricht den Start ab (Exit-Code 1).
param([switch]$Test, [switch]$AufraeumenTest)
$ErrorActionPreference = 'Stop'
$PackUrl = 'https://raw.githubusercontent.com/ex4kt/exactly-pack/main/pack.toml'

# Im eigenen Ordner (Instanzordner) arbeiten, auch wenn das Skript per Rechtsklick von woanders gestartet wird.
# Die Temp-Kopie exactly-start-run.ps1 erbt den Arbeitsordner und darf ihn nicht auf den Temp-Ordner umstellen.
if ($PSScriptRoot -and ((Split-Path $PSCommandPath -Leaf) -ne 'exactly-start-run.ps1')) { Set-Location -LiteralPath $PSScriptRoot }

# Auf eine Kopie im Temp-Ordner umsteigen, damit der Installer diese Datei bei einem Update ersetzen darf.
if (-not $Test -and -not $AufraeumenTest -and $PSCommandPath -and ((Split-Path $PSCommandPath -Leaf) -ne 'exactly-start-run.ps1')) {
    $kopie = Join-Path $env:TEMP 'exactly-start-run.ps1'
    Copy-Item $PSCommandPath $kopie -Force
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $kopie
    exit $LASTEXITCODE
}

# Adresse der pack.toml im neuesten Commit: raw/main ist minutenlang gecacht, die GitHub-API auf 60 Anfragen
# pro Stunde begrenzt. Der Commit-Feed (commits/main.atom) hat kein solches Limit und ist sofort aktuell.
function Aktuelle-PackUrl {
    try {
        $r = (Invoke-WebRequest -Uri ('https://github.com/ex4kt/exactly-pack/commits/main.atom?t=' + [DateTime]::UtcNow.Ticks) -Headers @{ 'User-Agent' = 'exactly-start'; 'Cache-Control' = 'no-cache' } -UseBasicParsing -TimeoutSec 20).Content
        if ($r -is [byte[]]) { $r = [Text.Encoding]::UTF8.GetString($r) }
        $sha = [regex]::Match($r, 'Commit/([0-9a-f]{40})').Groups[1].Value
        if ($sha) { return "https://raw.githubusercontent.com/ex4kt/exactly-pack/$sha/pack.toml" }
    } catch { }
    return $PackUrl
}

function Hole-Remote {
    try {
        $url = Aktuelle-PackUrl
        if ($url -ne $PackUrl) {
            $r = Invoke-WebRequest -Uri $url -Headers @{ 'User-Agent' = 'exactly-start' } -UseBasicParsing -TimeoutSec 20
            if ($r.Content -is [byte[]]) { $r | Add-Member -Force NoteProperty Content ([Text.Encoding]::UTF8.GetString($r.Content)) }
            $bytes = [Text.Encoding]::UTF8.GetBytes($r.Content)
            $sha = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($bytes)).Replace('-', '').ToLower()
            $v = ([regex]::Match($r.Content, '(?m)^version\s*=\s*"([^"]+)"')).Groups[1].Value
            return @{ Version = $v; Hash = $sha }
        }
    } catch { }
    try {
        # raw.githubusercontent.com liefert Minuten lang eine alte pack.toml aus (CDN-Cache, Query hilft nicht);
        # die API liefert immer den aktuellen Stand, raw bleibt nur als Notnagel.
        $h = @{ 'Cache-Control' = 'no-cache'; 'User-Agent' = 'exactly-start' }
        try {
            $r = Invoke-WebRequest -Uri 'https://api.github.com/repos/ex4kt/exactly-pack/contents/pack.toml?ref=main' -Headers ($h + @{ 'Accept' = 'application/vnd.github.raw' }) -UseBasicParsing -TimeoutSec 20
        } catch {
            $r = Invoke-WebRequest -Uri ($PackUrl + '?t=' + [DateTime]::UtcNow.Ticks) -Headers $h -UseBasicParsing -TimeoutSec 20
        }
        if ($r.Content -is [byte[]]) { $r | Add-Member -Force NoteProperty Content ([Text.Encoding]::UTF8.GetString($r.Content)) }
        $bytes = [Text.Encoding]::UTF8.GetBytes($r.Content)
        $sha = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($bytes)).Replace('-', '').ToLower()
        $v = ([regex]::Match($r.Content, '(?m)^version\s*=\s*"([^"]+)"')).Groups[1].Value
        return @{ Version = $v; Hash = $sha }
    } catch { return $null }
}
function Lokale-Version {
    try { return (Get-Content (Join-Path (Get-Location) 'config\exactly_neuigkeiten.txt') -TotalCount 1 -Encoding UTF8).Trim() } catch { return '' }
}
function Lokaler-Hash {
    try { return ((Get-Content (Join-Path (Get-Location) 'packwiz.json') -Raw | ConvertFrom-Json).packFileHash.value).ToLower() } catch { return '' }
}
function Pruefen {
    $remote = Hole-Remote
    $lokal = Lokale-Version
    if (-not $remote) { return @{ Status = 'offline'; Lokal = $lokal; Neu = '' } }
    if ($remote.Hash -eq (Lokaler-Hash)) { return @{ Status = 'aktuell'; Lokal = $remote.Version; Neu = $remote.Version } }
    return @{ Status = 'alt'; Lokal = $lokal; Neu = $remote.Version }
}

# Aufraeumen (0.0.423): entfernt Ueberfluessiges, ohne dass Spieler etwas tun muessen. Laeuft nach jedem erfolgreichen Update.
#  1) Alle Jars in mods\, die packwiz nicht kennt (nicht in packwiz.json); nur Raphael fuegt Mods hinzu (13.11.2026).
#  2) Alle Pfade aus config\exactly_entfernt.txt (eine Zeile pro Pfad, relativ zum Minecraft-Ordner, # = Kommentar).
# Sicherungen: nur bei gueltiger packwiz.json mit vielen Eintraegen, hoechstens 40 Jars pro Lauf, keine absoluten Pfade, kein "..".
function Aufraeumen([switch]$Trocken) {
    $wurzel = (Get-Location).Path
    $geloescht = @()
    try {
        $j = Get-Content (Join-Path $wurzel 'packwiz.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        $bekannt = @{}
        foreach ($e in $j.cachedFiles.PSObject.Properties) {
            $d = $e.Value.cachedLocation
            if ($d) { $bekannt[($d -replace '/', '\').ToLower()] = 1 }
        }
        $modsDir = Join-Path $wurzel 'mods'
        if ($bekannt.Count -gt 100 -and (Test-Path $modsDir)) {
            $fremd = @(Get-ChildItem $modsDir -Filter *.jar -File | Where-Object { -not $bekannt.ContainsKey(('mods\' + $_.Name).ToLower()) })
            if ($fremd.Count -le 40) {
                foreach ($f in $fremd) { if (-not $Trocken) { Remove-Item $f.FullName -Force -ErrorAction SilentlyContinue }; $geloescht += ('mods\' + $f.Name) }
            }
        }
    } catch { }
    try {
        $liste = Join-Path $wurzel 'config\exactly_entfernt.txt'
        if (Test-Path $liste) {
            foreach ($z in (Get-Content $liste -Encoding UTF8)) {
                $z = $z.Trim()
                if (-not $z -or $z.StartsWith('#') -or $z -match '\.\.' -or [IO.Path]::IsPathRooted($z)) { continue }
                $ziel = Join-Path $wurzel ($z -replace '/', '\')
                if (Test-Path $ziel) { if (-not $Trocken) { Remove-Item $ziel -Recurse -Force -ErrorAction SilentlyContinue }; $geloescht += $z }
            }
        }
    } catch { }
    return $geloescht
}

# Java fuer den packwiz-Installer: Der Exactly-Launcher setzt kein INST_JAVA.
# Reihenfolge: INST_JAVA, JAVA_HOME, Java des Exactly-Launchers (data\minecraft\runtimes), sonst "java" aus dem PATH.
function Finde-Java {
    if ($env:INST_JAVA -and (Test-Path $env:INST_JAVA)) { return $env:INST_JAVA }
    if ($env:JAVA_HOME) { $j = Join-Path $env:JAVA_HOME 'bin\java.exe'; if (Test-Path $j) { return $j } }
    $wurzel = Join-Path $env:LOCALAPPDATA 'ModLauncher\data\minecraft\runtimes'
    if (Test-Path $wurzel) {
        $j = Get-ChildItem $wurzel -Recurse -Filter 'java.exe' -ErrorAction SilentlyContinue |
             Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($j) { return $j.FullName }
    }
    return 'java'
}
if ($AufraeumenTest) { @(Aufraeumen -Trocken) | ConvertTo-Json; exit 0 }
if ($Test) { Pruefen | ConvertTo-Json; exit 0 }

# Ohne Fenster (fuer Tests ohne Klick): EXACTLY_AUTOSTART=1 in der Umgebung setzen
if ($env:EXACTLY_AUTOSTART -eq '1') {
    $e = Pruefen
    if ($e.Status -eq 'alt') {
        $java = Finde-Java
        $argumente = @('-jar', 'packwiz-installer-bootstrap.jar'); if (Test-Path 'packwiz-installer.jar') { $argumente += '--bootstrap-no-update' }
        $p = Start-Process -FilePath $java -ArgumentList ($argumente + (Aktuelle-PackUrl)) -PassThru -Wait
        if ($p.ExitCode -ne 0) { exit 1 }
        $e = Pruefen
    }
    if ($e.Status -eq 'aktuell') { [void](Aufraeumen); exit 0 } else { exit 1 }
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[Windows.Forms.Application]::EnableVisualStyles()

$form = New-Object Windows.Forms.Form
$form.Text = 'Exactly'
$form.StartPosition = 'CenterScreen'
$form.ClientSize = New-Object Drawing.Size(500, 210)
$form.FormBorderStyle = 'FixedDialog'
$form.MaximizeBox = $false; $form.MinimizeBox = $false
$form.TopMost = $true

$titel = New-Object Windows.Forms.Label
$titel.Text = 'EXACTLY'
$titel.Font = New-Object Drawing.Font('Segoe UI', 20, [Drawing.FontStyle]::Bold)
$titel.ForeColor = [Drawing.Color]::FromArgb(200, 140, 0)
$titel.Location = New-Object Drawing.Point(20, 12); $titel.AutoSize = $true
$form.Controls.Add($titel)

$info = New-Object Windows.Forms.Label
$info.Font = New-Object Drawing.Font('Segoe UI', 10)
$info.Location = New-Object Drawing.Point(22, 60); $info.Size = New-Object Drawing.Size(456, 60)
$form.Controls.Add($info)

$balken = New-Object Windows.Forms.ProgressBar
$balken.Location = New-Object Drawing.Point(22, 124); $balken.Size = New-Object Drawing.Size(456, 18)
$balken.Style = 'Marquee'
$form.Controls.Add($balken)

function Knopf($text, $x) {
    $b = New-Object Windows.Forms.Button
    $b.Text = $text; $b.Size = New-Object Drawing.Size(112, 34); $b.Location = New-Object Drawing.Point($x, 160)
    $b.Font = New-Object Drawing.Font('Segoe UI', 10)
    $form.Controls.Add($b); return $b
}
$bStart = Knopf 'Starten' 22
$bPruef = Knopf 'Erneut prüfen' 142
$bUpd = Knopf 'Aktualisieren' 262
$bEnde = Knopf 'Beenden' 382
$script:ok = $false

function Zeige($status, $text, $laeuft) {
    $info.Text = $text
    $balken.Style = if ($laeuft) { 'Marquee' } else { 'Continuous' }
    $balken.Value = if ($status -eq 'aktuell') { 100 } else { 0 }
    $bStart.Enabled = ($status -eq 'aktuell') -and -not $laeuft
    $bPruef.Enabled = -not $laeuft
    $bUpd.Enabled = -not $laeuft
    $bEnde.Enabled = -not $laeuft
}
function Neu-Pruefen {
    Zeige 'pruefe' 'Suche nach Updates ...' $true
    [Windows.Forms.Application]::DoEvents()
    $e = Pruefen
    switch ($e.Status) {
        'aktuell' { [void](Aufraeumen); Zeige 'aktuell' ("Alles aktuell.`nVersion " + $e.Neu + ' - du kannst starten.') $false }
        'alt'     { Zeige 'alt' ("Neue Version " + $e.Neu + " verfuegbar (du hast " + $(if ($e.Lokal) { $e.Lokal } else { 'eine aeltere' }) + ").`nBitte aktualisieren, mit alter Version geht der Start nicht.") $false }
        default   { Zeige 'offline' "Keine Verbindung zu GitHub.`nOhne Internet kann ich die Version nicht pruefen. Verbinde dich und druecke Aktualisieren." $false }
    }
}

$bUpd.Add_Click({
    $java = Finde-Java
    Zeige 'alt' 'Aktualisiere ... (das Fenster des Installers zeigt den Fortschritt)' $true
    try {
        # Ist packwiz-installer.jar schon da, nicht bei der GitHub-API nach einer neueren Installer-Version fragen:
        # die API erlaubt nur 60 Anfragen pro Stunde und IP, danach brach die Aktualisierung mit HTTP 403 ab (0.0.375)
        $argumente = @('-jar', 'packwiz-installer-bootstrap.jar')
        if (Test-Path 'packwiz-installer.jar') { $argumente += '--bootstrap-no-update' }
        # Das Start-Fenster ist TopMost und wuerde den Installer verdecken: solange er laeuft aus, sein Fenster einmal nach vorne holen
        $form.TopMost = $false
        # Der Installer laedt pack.toml selbst; ueber raw/main bekam er minutenlang die alte Fassung aus dem
        # CDN-Cache und "aktualisierte" nichts (0.0.408). Darum die Adresse des aktuellen Commits nehmen.
        $url = Aktuelle-PackUrl
        $p =Start-Process -FilePath $java -ArgumentList ($argumente + $url) -PassThru
        $vorne = $false
        while (-not $p.HasExited) {
            [Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 100
            if (-not $vorne) {
                $p.Refresh()
                if ($p.MainWindowHandle -ne [IntPtr]::Zero) { $vorne = $true; [void](New-Object -ComObject WScript.Shell).AppActivate($p.Id) }
            }
        }
        if ($p.ExitCode -ne 0) { Zeige 'alt' ("Die Aktualisierung wurde nicht abgeschlossen (Code " + $p.ExitCode + ").`nDruecke Aktualisieren, um es nochmal zu versuchen.") $false; return }
    } catch {
        Zeige 'alt' ("Der Installer konnte nicht gestartet werden:`n" + $_.Exception.Message) $false; return
    } finally {
        $form.TopMost = $true; $form.Activate()
    }
    Neu-Pruefen
})
$bPruef.Add_Click({ Neu-Pruefen })
$bStart.Add_Click({ $script:ok = $true; $form.Close() })
$bEnde.Add_Click({ $form.Close() })
$form.Add_Shown({ $form.Activate(); Neu-Pruefen })
[void]$form.ShowDialog()
if ($script:ok) { exit 0 } else { exit 1 }
