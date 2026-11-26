#Requires -Version 5.1
$ScriptDir = $PSScriptRoot; if (-not $ScriptDir) { $ScriptDir = Get-Location }
$ConfigFile = Join-Path $ScriptDir "global_config.json"
$PresetsFile = Join-Path $ScriptDir "presets.json"

# --- Глобальная конфигурация ---
# Логи ошибок сохраняются ВСЕГДА; обычные логи — только при включённом пункте настроек (EnableLogs)
# Все логи сохраняются в папку logs в корневой папке
$global:Cfg = if (Test-Path $ConfigFile) { Get-Content $ConfigFile -Raw | ConvertFrom-Json } else { @{EnableLogs=$false; LogsFolder=(Join-Path $ScriptDir "logs")} }
if (-not ($global:Cfg.PSObject.Properties['LogsFolder'] -or ($global:Cfg -is [System.Collections.IDictionary] -and $global:Cfg.Contains('LogsFolder')))) {
    $global:Cfg = $global:Cfg + @{ LogsFolder = (Join-Path $ScriptDir "logs") }
}
if (-not ($global:Cfg.PSObject.Properties['EnableLogs'] -or ($global:Cfg -is [System.Collections.IDictionary] -and $global:Cfg.Contains('EnableLogs')))) {
    $global:Cfg = $global:Cfg + @{ EnableLogs = $false }
}
# Папка logs всегда находится в корневой папке скрипта
$global:Cfg.LogsFolder = (Join-Path $ScriptDir "logs")

function Show-Banner {
    param([string]$Title)
    Clear-Host
    Write-Host "`n========================================================" -ForegroundColor Cyan
    Write-Host "  $Title" -ForegroundColor Yellow
    Write-Host "========================================================`n" -ForegroundColor Cyan
}

# --- Переменные состояния ---
# Файлы для сжатия добавляются перетаскиванием (drag & drop) в окно скрипта (как в опции Trim)
$script:selectedFiles = New-Object System.Collections.Generic.List[string]
$script:crfValue = 23; $script:hwDevice = "CPU"; $script:codec = "h264"
$script:enableVMAF = $false; $script:enableAutoCRF = $false
$script:vmafThreshold = 90; $script:maxIterations = 3; $script:minCRF = 18
# Пресет скорости кодирования (-preset), выбирается в пункте [3] Quality & Speed.
# Значение 'auto' = подбор по кодировщику (см. Get-AutoPresetForEncoder).
$script:speedPreset = "auto"
# Ограничение целевого размера файла (МБ). 0 = выключено. Варианты: 10, 20 или своё значение.
$script:targetSizeMB = 0
$script:LastProgressInfo = @{ CurrentTime = 0.0; Percent = 0.0 }  # обновляется циклом прогресса
$script:presets = @{}
$extensions = @(".mp4",".mkv",".avi",".mov",".m4v",".webm",".ts",".mts",".flv",".wmv")
$excludedFolders = @("compressed", "trimmed", "converted", "downloaded", "logs")

# --- Управление пресетами ---
function Load-Presets {
    if (Test-Path $PresetsFile) {
        try {
            $jsonData = Get-Content $PresetsFile -Raw | ConvertFrom-Json
            $script:presets = @{}
            foreach ($prop in $jsonData.PSObject.Properties) { $script:presets[$prop.Name] = $prop.Value }
        } catch { $script:presets = @{} }
    }
}
function Save-Presets { $script:presets | ConvertTo-Json -Depth 5 | Out-File -FilePath $PresetsFile -Encoding UTF8 -Force }

# --- Безопасное чтение значений из пресета ---
# Пресеты могут быть сохранены в разных версиях скрипта или отредактированы вручную,
# поэтому свойства в JSON могут отсутствовать либо иметь другой тип (string/number/bool).
# Эти функции возвращают значение по умолчанию вместо тихого сброса настроек в $null.
function Test-PresetKey {
    param($Preset, [string]$Key)
    if ($null -eq $Preset) { return $false }
    if ($Preset -is [System.Collections.IDictionary]) { return $Preset.Contains($Key) -and ($null -ne $Preset[$Key]) }
    return ($null -ne $Preset.PSObject.Properties[$Key]) -and ($null -ne $Preset.$Key)
}

function Get-PresetValue {
    param($Preset, [string]$Key, [string]$Default)
    if (-not (Test-PresetKey -Preset $Preset -Key $Key)) { return $Default }
    $v = if ($Preset -is [System.Collections.IDictionary]) { $Preset[$Key] } else { $Preset.$Key }
    $s = "$v"
    if ([string]::IsNullOrWhiteSpace($s)) { return $Default }
    return $s
}

function Get-PresetInt {
    param($Preset, [string]$Key, [int]$Default, [int]$Min, [int]$Max)
    if (-not (Test-PresetKey -Preset $Preset -Key $Key)) { return $Default }
    $v = if ($Preset -is [System.Collections.IDictionary]) { $Preset[$Key] } else { $Preset.$Key }
    $n = 0
    if ([int]::TryParse("$v", [ref]$n)) {
        if ($n -lt $Min -or $n -gt $Max) { return $Default }
        return $n
    }
    return $Default
}

function Get-PresetDouble {
    param($Preset, [string]$Key, [double]$Default, [double]$Min)
    if (-not (Test-PresetKey -Preset $Preset -Key $Key)) { return $Default }
    $v = if ($Preset -is [System.Collections.IDictionary]) { $Preset[$Key] } else { $Preset.$Key }
    $d = 0.0
    if ([double]::TryParse(("$v" -replace ',', '.'), [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$d)) {
        if ($d -lt $Min) { return $Default }
        return $d
    }
    return $Default
}

function Get-PresetBool {
    param($Preset, [string]$Key, [bool]$Default)
    if (-not (Test-PresetKey -Preset $Preset -Key $Key)) { return $Default }
    $v = if ($Preset -is [System.Collections.IDictionary]) { $Preset[$Key] } else { $Preset.$Key }
    if ($v -is [bool]) { return $v }
    $b = $false
    if ([bool]::TryParse("$v", [ref]$b)) { return $b }
    # Числовые значения в JSON: 0 = false, иначе true
    $n = 0
    if ([int]::TryParse("$v", [ref]$n)) { return ($n -ne 0) }
    return $Default
}

function Show-PresetsMenu {
    do {
        Show-Banner "PRESETS MANAGEMENT"
        Write-Host "  [1] $('Save current settings')" -ForegroundColor White
        Write-Host "  [2] $('Load preset')" -ForegroundColor White
        Write-Host "  [3] $('Delete preset')" -ForegroundColor White
        Write-Host "`n  [0] $('Back')" -ForegroundColor Red

        $c = Read-Host "  Choice"
        switch ($c) {
            '1' {
                $name = Read-Host "  Enter preset name"
                if ([string]::IsNullOrWhiteSpace($name)) { continue }
                $script:presets[$name] = @{
                    HwDevice=$script:hwDevice; Codec=$script:codec; CRF=$script:crfValue
                    SpeedPreset=$script:speedPreset
                    EnableVMAF=$script:enableVMAF; EnableAutoCRF=$script:enableAutoCRF
                    VMAFThreshold=$script:vmafThreshold; MaxIterations=$script:maxIterations; MinCRF=$script:minCRF
                    TargetSizeMB=$script:targetSizeMB
                }
                Save-Presets
                Write-Host "`n  [OK] $('Preset saved')" -ForegroundColor Green
                Start-Sleep 1
            }
            '2' {
                if ($script:presets.Count -eq 0) { Write-Host "`n  [X] $('No presets saved')" -ForegroundColor Red; Start-Sleep 1; continue }
                $keys = @($script:presets.Keys | Sort-Object); $i = 1
                foreach ($k in $keys) { Write-Host "  [$i] $k ($($script:presets[$k].HwDevice) | $($script:presets[$k].Codec) | CRF:$($script:presets[$k].CRF) | $($script:presets[$k].SpeedPreset) | $(if ($script:presets[$k].TargetSizeMB -gt 0) { "<=$($script:presets[$k].TargetSizeMB) MB" } else { 'MaxSize:OFF' }))" -ForegroundColor White; $i++ }
                $idx = Read-Host "  Select number"
                if ($idx -match '^\d+$' -and [int]$idx -ge 1 -and [int]$idx -le $keys.Count) {
                    $p = $script:presets[$keys[[int]$idx - 1]]
                    # Значения читаются через безопасные функции: после ConvertFrom-Json свойства могут
                    # отсутствовать или иметь другой тип — прямое присваивание молча сбрасывало настройки.
                    $script:hwDevice = Get-PresetValue -Preset $p -Key 'HwDevice' -Default 'CPU'
                    $script:codec    = Get-PresetValue -Preset $p -Key 'Codec' -Default 'h264'
                    $script:crfValue = Get-PresetInt -Preset $p -Key 'CRF' -Default 23 -Min 0 -Max 51
                    $script:speedPreset = Get-PresetValue -Preset $p -Key 'SpeedPreset' -Default 'auto'
                    if ([string]::IsNullOrWhiteSpace($script:speedPreset)) { $script:speedPreset = 'auto' }
                    $script:enableVMAF    = Get-PresetBool -Preset $p -Key 'EnableVMAF' -Default $false
                    $script:enableAutoCRF = Get-PresetBool -Preset $p -Key 'EnableAutoCRF' -Default $false
                    # VMAF без включённой проверки качества не используется (как в Show-VMAFMenu)
                    if (-not $script:enableVMAF) { $script:enableAutoCRF = $false }
                    $script:vmafThreshold = Get-PresetInt -Preset $p -Key 'VMAFThreshold' -Default 90 -Min 0 -Max 100
                    $script:maxIterations = Get-PresetInt -Preset $p -Key 'MaxIterations' -Default 3 -Min 1 -Max 10
                    $script:minCRF        = Get-PresetInt -Preset $p -Key 'MinCRF' -Default 18 -Min 0 -Max 51
                    $script:targetSizeMB  = Get-PresetDouble -Preset $p -Key 'TargetSizeMB' -Default 0 -Min 0
                    Write-Host "`n  [OK] $('Preset loaded')" -ForegroundColor Green
                    Write-Host "  $('Settings'): HW=$($script:hwDevice) | $('Codec')=$($script:codec) | CRF=$($script:crfValue) | $('Speed preset')=$($script:speedPreset)" -ForegroundColor Gray
                    Write-Host "  $('VMAF')=$(if($script:enableVMAF){'ON'}else{'OFF'}) | $('AutoCRF')=$(if($script:enableAutoCRF){'ON'}else{'OFF'}) | $('Max file size')=$(if ($script:targetSizeMB -gt 0) { "<=$($script:targetSizeMB) MB" } else { 'OFF' })" -ForegroundColor Gray
                    Start-Sleep 1
                }
            }
            '3' {
                if ($script:presets.Count -eq 0) { Write-Host "`n  [X] $('No presets saved')" -ForegroundColor Red; Start-Sleep 1; continue }
                $keys = $script:presets.Keys | Sort-Object; $i = 1
                foreach ($k in $keys) { Write-Host "  [$i] $k" -ForegroundColor White; $i++ }
                $idx = Read-Host "  Select number to delete"
                if ($idx -match '^\d+$' -and [int]$idx -ge 1 -and [int]$idx -le $keys.Count) {
                    $script:presets.Remove($keys[[int]$idx - 1]); Save-Presets
                    Write-Host "`n  [OK] $('Preset deleted')" -ForegroundColor Green
                    Start-Sleep 1
                }
            }
            '0' { return }
        }
    } while ($true)
}

# --- Логирование ошибок и зависаний ---
# Логи ошибок сохраняются ВСЕГДА; обычные логи — только при EnableLogs. Все логи — в папку logs в корне.
$script:LogsFolder = [string]$global:Cfg.LogsFolder
$script:ErrorLogFile = Join-Path $script:LogsFolder "compression_errors.log"
$script:NoProgressTimeoutSec = 300     # секунд без прогресса => процесс считается зависшим
$script:MaxRuntimeSec = 7200           # максимальное время обработки одного файла (сек)
$script:SlowFrameWarnRatio = 5         # предупреждение, если на обработку 1 секунды видео уходит более N секунд реального времени
$script:TwoPassDuration = 0.0          # длительность текущего видео для расчёта процента прогресса

# Значения можно переопределить в global_config.json: NoProgressTimeoutSec / MaxRuntimeSec / SlowFrameWarnRatio
if ($null -ne $global:Cfg.NoProgressTimeoutSec) { $script:NoProgressTimeoutSec = [int]$global:Cfg.NoProgressTimeoutSec }
if ($null -ne $global:Cfg.MaxRuntimeSec)        { $script:MaxRuntimeSec = [int]$global:Cfg.MaxRuntimeSec }
if ($null -ne $global:Cfg.SlowFrameWarnRatio)   { $script:SlowFrameWarnRatio = [double]$global:Cfg.SlowFrameWarnRatio }

# --- Предупреждение о медленной обработке кадров ---
# Сравнивает реальное прошедшее время с временем, обработанным ffmpeg (time= из лога).
# Если на обработку 1 секунды видео уходит больше $script:SlowFrameWarnRatio секунд — выводит предупреждение (один раз за цикл).
# Вызов: Warn-IfSlowProcessing -ElapsedSec <сек_истекло> -ProcessedVideoSec <сек_видео_обработано> -Ref $state [-Stage "..."]
# $state — хэш-таблица { LastWarnAt = [TimeSpan]::Zero }, передаётся по ссылке и запоминает момент последнего предупреждения.
function Warn-IfSlowProcessing {
    param(
        [double]$ElapsedSec,
        [double]$ProcessedVideoSec,
        [hashtable]$Ref,
        [string]$Stage = "Compress"
    )
    if ($null -eq $Ref) { return }
    $ratio = $script:SlowFrameWarnRatio
    if ($ratio -le 0) { return }                      # предупреждения отключены
    if ($ElapsedSec -le 60) { return }                # слишком малая выборка — не предупреждаем
    if ($ProcessedVideoSec -le 0) { return }          # ещё нет данных о прогрессе
    $actualRatio = $ElapsedSec / $ProcessedVideoSec   # секунд реального времени на 1 секунду видео
    if ($actualRatio -gt $ratio) {
        $now = [DateTime]::Now
        if (($now - $Ref.LastWarnAt).TotalSeconds -ge 60) {   # не чаще одного раза в минуту
            $Ref.LastWarnAt = $now
            Write-Host "`n  [!] $('Warning: slow frame processing')! $('Real time per video second'): $([math]::Round($actualRatio, 1))$(' s'). $('Threshold'): $([double]$ratio)$(' s'). $('Consider a faster preset/hardware encoding') ($Stage)" -ForegroundColor Yellow
            Write-ErrorLog -Type "INFO" -FileName "" -Details ("Stage: $Stage | Slow frame processing | Elapsed: $([math]::Round($ElapsedSec,1)) s | Processed video: $([math]::Round($ProcessedVideoSec,1)) s | Ratio: $([math]::Round($actualRatio, 2)) x") | Out-Null
        }
    }
}

# --- Пресеты скорости (-preset) по кодировщику ---
# Список допустимых значений зависит от кодировщика:
#   libx264/libx265 — словесные (ultrafast..veryslow); libsvtav1 — число 0..10 (0 = самый быстрый);
#   nvenc/amf/qsv   — p1..p7.
# Значение 'auto' = подбор по кодировщику (Get-AutoPresetForEncoder).

function Get-SpeedPresetList {
    param([string]$HwDevice, [string]$Codec)
    if ($HwDevice -ne "CPU") {
        return @("auto","p1","p2","p3","p4","p5","p6","p7")
    }
    switch ($Codec) {
        "av1"  { return @("auto","0","1","2","3","4","5","6","7","8","9","10") }
        "h265" { return @("auto","ultrafast","superfast","veryfast","faster","fast","medium","slow","slower","veryslow") }
        default{ return @("auto","ultrafast","superfast","veryfast","faster","fast","medium","slow","slower","veryslow") }
    }
}

function Get-AutoPresetForEncoder {
    param([string]$Encoder)
    switch ($Encoder) {
        "libsvtav1" { return "4" }
        "libx265"   { return "medium" }
        default     { return "medium" }
    }
}

function Resolve-SpeedPreset {
    param([string]$Encoder)
    $sel = "$script:speedPreset"
    if ([string]::IsNullOrWhiteSpace($sel) -or $sel -eq "auto") { return Get-AutoPresetForEncoder -Encoder $Encoder }
    # Защита от несовместимых значений (например, словесный пресет для libsvtav1)
    if ($Encoder -eq "libsvtav1") {
        if ($sel -notmatch '^\d+$') { return Get-AutoPresetForEncoder -Encoder $Encoder }
        $n = [int]$sel; if ($n -lt 0 -or $n -gt 10) { return Get-AutoPresetForEncoder -Encoder $Encoder }
    } else {
        if (@(Get-SpeedPresetList -HwDevice "CPU" -Codec "h264") -notcontains $sel) { return Get-AutoPresetForEncoder -Encoder $Encoder }
    }
    return $sel
}

function Show-SpeedPresetMenu {
    $list = @(Get-SpeedPresetList -HwDevice $script:hwDevice -Codec $script:codec)
    Write-Host "`n  $('Speed preset') (-preset) | $('HW'): $script:hwDevice | $('Codec'): $script:codec" -ForegroundColor White
    Write-Host "  [0] $('Back')" -ForegroundColor DarkGray
    $i = 1
    foreach ($p in $list) {
        $mark = if ($p -eq $script:speedPreset) { "*" } else { " " }
        Write-Host "  [$i]$mark $p" -ForegroundColor White
        $i++
    }
    $sel = Read-Host "  $('Select preset number') [$script:speedPreset]"
    if ([string]::IsNullOrWhiteSpace($sel)) { return }
    if ($sel -eq '0') { return }
    if ($sel -match '^\d+$' -and [int]$sel -ge 1 -and [int]$sel -le $list.Count) {
        $script:speedPreset = $list[[int]$sel - 1]
        Write-Host "  [OK] $('Speed preset'): $script:speedPreset" -ForegroundColor Green
        Start-Sleep 1
    }
}

function Show-VMAFMenu {
    do {
        Show-Banner "VMAF QUALITY CHECK"
        Write-Host "  $('VMAF'): $(if($script:enableVMAF){'ON'}else{'OFF'}) | $('AutoCRF'): $(if($script:enableAutoCRF){'ON'}else{'OFF'})" -ForegroundColor White
        Write-Host "  $('VMAF Threshold'): $script:vmafThreshold | $('Max iterations'): $script:maxIterations | $('Min CRF'): $script:minCRF" -ForegroundColor White
        Write-Host "  --------------------------------------------------------" -ForegroundColor DarkGray
        Write-Host "  [1] $('Enable/Disable VMAF check') ($(if($script:enableVMAF){'ON'}else{'OFF'}))" -ForegroundColor White
        Write-Host "  [2] $('Enable/Disable AutoCRF') ($(if($script:enableAutoCRF){'ON'}else{'OFF'}))" -ForegroundColor White
        Write-Host "  [3] $('Set VMAF threshold') ($script:vmafThreshold)" -ForegroundColor White
        Write-Host "  [4] $('Set max iterations') ($script:maxIterations)" -ForegroundColor White
        Write-Host "  [5] $('Set min CRF') ($script:minCRF)" -ForegroundColor White
        Write-Host "`n  [0] $('Back')" -ForegroundColor Red
        $c = Read-Host "  Choice"
        switch ($c) {
            '1' { $script:enableVMAF = -not $script:enableVMAF
                  if (-not $script:enableVMAF) { $script:enableAutoCRF = $false }
                  Write-Host "  $('VMAF'): $(if($script:enableVMAF){'ON'}else{'OFF'})" -ForegroundColor Green; Start-Sleep 1 }
            '2' { if (-not $script:enableVMAF) { Write-Host "  [!] $('Enable VMAF first')" -ForegroundColor Yellow; Start-Sleep 1 } else {
                    $script:enableAutoCRF = -not $script:enableAutoCRF
                    Write-Host "  $('AutoCRF'): $(if($script:enableAutoCRF){'ON'}else{'OFF'})" -ForegroundColor Green; Start-Sleep 1 } }
            '3' { $t = Read-Host "  $('VMAF Threshold') (0-100) [$script:vmafThreshold]"
                  if ($t -match '^\d+$' -and [int]$t -le 100) { $script:vmafThreshold = [int]$t } }
            '4' { $t = Read-Host "  $('Max iterations') (1-10) [$script:maxIterations]"
                  if ($t -match '^\d+$' -and [int]$t -ge 1 -and [int]$t -le 10) { $script:maxIterations = [int]$t } }
            '5' { $t = Read-Host "  $('Min CRF') (0-51) [$script:minCRF]"
                  if ($t -match '^\d+$' -and [int]$t -le 51) { $script:minCRF = [int]$t } }
        }
    } while ($c -ne '0')
}

# --- Сжатие до целевого размера файла (двухпроходное кодирование по битрейту) ---
# Двухпроходный режим поддерживают только x264/x265. У libsvtav1 (AV1) второй проход
# не работает: статистика первого прохода не пишется (создаётся пустой stats-файл),
# и pass 2 падает с ошибкой "Invalid stats file size" / "Error configuring encoder parameters".
# Поэтому для AV1 двухпроходное сжатие эмулируется: один проход ABR + замеры фактического
# размера + при необходимости повтор с пересчитанным битрейтом (Adjust-AV1ToTargetSize).
function Test-TwoPassEncoder {
    param([string]$Encoder)
    return ($Encoder -ne "libsvtav1")
}

# Подбор битрейта для AV1 под целевой размер в один проход (эмуляция двухпроходного режима).
# Цель — не «втиснуть файл ровно в лимит», а занять 65–90% лимита: так качество максимально,
# но остаётся запас, чтобы файл гарантированно не превысил ограничение.
# Логика:
#   1) Первая попытка кодируется с битрейтом под ~78% лимита (середина целевого диапазона).
#      AV1 при чистом VBR (-b:v без -maxrate) обычно недобирает запрошенный битрейт на сценах
#      со средней/низкой сложностью — поэтому реальный файл получается меньше расчётного
#      (например, 130 МБ исходник → ~3 МБ вместо 15,6 МБ запроса).
#   2) По фактическому размеру считается эффективность кодировщика (факт/запрос) и пересчитывается
#      битрейт под ~82% лимита; повтор до 3 попыток.
#   3) Если после всех попыток файл всё же больше лимита — финальная попытка строго под лимитом
#      (как раньше), чтобы результат никогда не превышал «Max file size».
# $MaxAttempts — общее число обычных попыток.
function Adjust-AV1ToTargetSize {
    param([string]$SrcPath, [string]$OutPath, [int]$StartBitrateK, [int]$MinBitrateK,
          [double]$TargetBytes, [double]$AudioBits, [double]$Duration, [int]$MaxAttempts = 3)
    $audioEstBits = if ($AudioBits -gt 0) { [math]::Min($AudioBits, 128.0 * 1000.0) } else { 0.0 }  # оценка AAC-аудио (бит/сек)
    $targetFrac   = 0.78   # доля лимита, которую занимаем при первой попытке (диапазон цели 65–90%)
    # Бюджет видео (бит/сек) при заданной доле лимита минус аудио
    $videoBudgetK = { param($frac) [math]::Max(1.0, (($TargetBytes * $frac * 8.0 / $Duration) - $audioEstBits) / 1000.0) }
    $bk = [int][math]::Max($MinBitrateK, [math]::Floor((& $videoBudgetK $targetFrac)))
    $curBytes = 0.0
    for ($try = 1; $try -le $MaxAttempts; $try++) {
        Remove-Item $OutPath -Force -ErrorAction SilentlyContinue
        Write-Host "  -> $('Single-pass compression'): pass $try/$MaxAttempts | $('Video bitrate'): ${bk} kbps" -ForegroundColor Cyan
        $ok = Invoke-SinglePassEncode -SrcPath $SrcPath -OutPath $OutPath -VideoBitrateK $bk -AudioBits $AudioBits -Stage "AV1 target-size pass $try/$MaxAttempts"
        if (-not $ok) { return $false }
        $curBytes = (Get-Item $OutPath).Length
        $usedPct  = [math]::Round($curBytes / $TargetBytes * 100, 1)
        Write-Host "     $('Max file size') <= $($TargetBytes / 1MB) MB | $('Result size'): $([math]::Round($curBytes / 1MB, 2)) MB ($usedPct%)" -ForegroundColor DarkGray
        # Целевой диапазон 65–90% лимита: попали — останавливаемся (качество уже максимальное в рамках запаса)
        if ($curBytes -ge $TargetBytes * 0.65 -and $curBytes -le $TargetBytes * 0.90) { return $true }
        if ($try -eq $MaxAttempts) { break }
        # Пересчёт битрейта под ~82% лимита с учётом фактической эффективности кодировщика:
        # eff = фактический размер / предсказанный по запрошенному битрейту (<1 при недоборе VBR)
        $predictedBytes = ($bk * 1000.0 + $audioEstBits) * $Duration / 8.0
        $eff = if ($predictedBytes -gt 0) { [math]::Max(0.2, [math]::Min(3.0, $curBytes / $predictedBytes)) } else { 1.0 }
        $wantK = & $videoBudgetK 0.82
        $newBk = [int][math]::Max($MinBitrateK, [math]::Floor($wantK / $eff))
        # Ограничиваем рост/падение одного шага ×4, чтобы не перескочить лимит за одну итерацию
        if ($newBk -gt $bk * 4) { $newBk = $bk * 4 }
        if ($newBk -lt $bk * 0.25) { $newBk = [int][math]::Max($MinBitrateK, [math]::Floor($bk * 0.25)) }
        if ($newBk -eq $bk) { $newBk = [int][math]::Max($MinBitrateK, [math]::Floor($bk * 1.05)) }  # защита от зацикливания
        $bk = $newBk
    }
    # Файл вышел за лимит — финальная страховочная попытка строго под лимитом (битрейт под ~95%)
    if ($curBytes -gt $TargetBytes) {
        $allowK = [math]::Max(1, (($TargetBytes * 0.95 * 8.0 / $Duration) - $audioEstBits) / 1000.0)
        $videoCurK = [math]::Max(1, (($curBytes * 8.0) / $Duration) - $audioEstBits / 1000.0)
        $bk = [int][math]::Max($MinBitrateK, [math]::Floor($allowK * ($bk / $videoCurK)))
        Write-Host "  -> $('Over limit, final safety pass'): $('Video bitrate'): ${bk} kbps" -ForegroundColor Yellow
        Remove-Item $OutPath -Force -ErrorAction SilentlyContinue
        $ok = Invoke-SinglePassEncode -SrcPath $SrcPath -OutPath $OutPath -VideoBitrateK $bk -AudioBits $AudioBits -Stage "AV1 target-size safety pass"
        if (-not $ok) { return $false }
    }
    return $true
}

# Запуск одного кодирования ffmpeg (без -pass). Возвращает $true, если создан непустой файл.
function Invoke-SinglePassEncode {
    param([string]$SrcPath, [string]$OutPath, [int]$VideoBitrateK, [double]$AudioBits, [string]$Stage)
    $vCodec = switch ($script:codec) { "h265" {"libx265"} "av1" {"libsvtav1"} default {"libx264"} }
    $presetArg = "-preset $(Resolve-SpeedPreset -Encoder $vCodec)"
    # Аудио: битрейт не должен превышать возможности AAC (макс ~320 кбит/с на канал,
    # для стерео разумный потолок 320k) — иначе ffmpeg шлёт предупреждение
    # "Too many bits ... per frame requested, clamping to max".
    $abk = [math]::Min(320, [int]($AudioBits / 1000))
    $aArgs = if ($AudioBits -gt 0) { "-c:a aac -b:a ${abk}k" } else { "-an" }
    $bk = [int]$VideoBitrateK
    # libsvtav1 НЕ принимает -maxrate/-bufsize: при равных -b:v они интерпретируются как CBR
    # и кодировщик падает ("Max Bitrate only supported with CRF mode" /
    # "CBR Rate control is currently not supported ... use VBR mode" /
    # "Max Bitrate must be greater than Target Bitrate"). Для AV1 используем чистый VBR (-b:v).
    $vbvArgs = if ($vCodec -eq "libsvtav1") { "" } else { " -maxrate ${bk}k -bufsize $([int]($bk * 2))k" }
    $args = "-hide_banner -loglevel info -i `"$SrcPath`" -c:v $vCodec $presetArg -b:v ${bk}k$vbvArgs $aArgs -y `"$OutPath`""
    $logFile = Join-Path $env:TEMP "ffmpeg_comp_single.txt"
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $proc = Start-Process -FilePath "ffmpeg" -ArgumentList $args -RedirectStandardError $logFile -PassThru -NoNewWindow
    $lastLogSize = 0; $lastOutSize = 0; $lastProgressAt = $sw.Elapsed
    $slowWarnState = @{ LastWarnAt = [DateTime]::MinValue }   # состояние предупреждения о медленных кадрах
    while (-not $proc.HasExited) {
        $currentTime = 0
        if (Test-Path $logFile) {
            try {
                foreach ($line in @(Get-Content $logFile -Tail 5 -ErrorAction SilentlyContinue)) {
                    if ($line -match 'time=(\d+):(\d+):(\d+(?:\.\d+)?)') {
                        $currentTime = [int]$matches[1]*3600 + [int]$matches[2]*60 + [double]$matches[3]
                    }
                }
            } catch {}
        }
        $percent = 0
        if ($script:TwoPassDuration -gt 0) { $percent = [math]::Min(100, ($currentTime / $script:TwoPassDuration) * 100) }
        $status = "$Stage | $('Time'): $($sw.Elapsed.ToString('hh\:mm\:ss'))"
        if ($script:TwoPassDuration -gt 0) { $status += " | $('Progress'): $([math]::Round($percent, 1))%" }
        Write-Progress -Activity "('Compression'): $(Split-Path $OutPath -Leaf)" -Status $status -PercentComplete $percent -Id 1
        Warn-IfSlowProcessing -ElapsedSec $sw.Elapsed.TotalSeconds -ProcessedVideoSec $currentTime -Ref $slowWarnState -Stage $Stage
        $logSize = 0; $outSize = 0
        try { if (Test-Path $logFile) { $logSize = (Get-Item $logFile).Length } } catch {}
        try { if (Test-Path $OutPath) { $outSize = (Get-Item $OutPath).Length } } catch {}
        if ($currentTime -gt 0 -or $logSize -ne $lastLogSize -or $outSize -ne $lastOutSize) {
            $lastLogSize = $logSize; $lastOutSize = $outSize
            $lastProgressAt = $sw.Elapsed
        } elseif ($sw.Elapsed.TotalSeconds -gt $script:MaxRuntimeSec) {
            Write-Host "`n  [!] $('Process hung detected: max runtime exceeded'). $('Stopping FFmpeg...')" -ForegroundColor Red
            try { & taskkill /F /T /PID $proc.Id 2>$null | Out-Null; $proc.Kill() } catch {}
            break
        } elseif (($sw.Elapsed - $lastProgressAt).TotalSeconds -gt $script:NoProgressTimeoutSec) {
            Write-Host "`n  [!] $('Process hung detected: no progress for') $([int]$script:NoProgressTimeoutSec)$(' s'). $('Stopping FFmpeg...')" -ForegroundColor Red
            try { & taskkill /F /T /PID $proc.Id 2>$null | Out-Null; $proc.Kill() } catch {}
            break
        }
        Start-Sleep -Milliseconds 500
    }
    Write-Progress -Activity "('Compression'): $(Split-Path $OutPath -Leaf)" -Completed -Id 1
    $ok = (Test-Path $OutPath) -and ((Get-Item $OutPath).Length -gt 0)
    if (-not $ok) {
        $savedLog = Save-FFmpegLogToRoot -SourceLog $logFile -Stage "single-pass_error" -SrcName (Split-Path $OutPath -Leaf)
        Write-ErrorLog -Type "ERROR" -FileName $SrcPath -Details (
            "Stage: $Stage failed | Video bitrate: ${bk} kbps`n" +
            "Command: ffmpeg $args`n" +
            $(if ($savedLog) { "Full FFmpeg log saved to: $savedLog`n" } else { "" }) +
            "Last FFmpeg output:`n" + (Get-FFmpegTail -Path $logFile)
        ) | Out-Null
    }
    return $ok
}

# Возвращает строку аргументов ffmpeg для одного прохода; $PassNum = 1 или 2.
function Build-TwoPassArgs {
    param([int]$VideoBitrateK, [double]$AudioBitrateK, [int]$PassNum, [string]$PassLogFile)
    $vCodec = switch ($script:codec) { "h265" {"libx265"} "av1" {"libsvtav1"} default {"libx264"} }
    # Пресет скорости берём из настройки [3]; для libsvtav1 допустимы только числа 0..10 (см. Resolve-SpeedPreset)
    $presetArg = "-preset $(Resolve-SpeedPreset -Encoder $vCodec)"
    # AAC имеет практический потолок битрейта (~320k для стерео) — выше ffmpeg клампит с предупреждением
    $abk = [math]::Min(320, [int]$AudioBitrateK)
    $aArgs = if ($AudioBitrateK -gt 0) { "-c:a aac -b:a ${abk}k" } else { "-an" }
    $passLogArg = if ($PassLogFile) { " -passlogfile `"$PassLogFile`"" } else { "" }
    # Для AV1 не передаём -maxrate/-bufsize (равный -b:v трактуется SVT-AV1 как CBR и отклоняется);
    # двухпроходный режим для libsvtav1 здесь не используется — вызывающий код перенаправляет AV1
    # в Adjust-AV1ToTargetSize (см. Invoke-TwoPassToTargetSize / Test-TwoPassEncoder).
    $vbvArgs = if ($vCodec -eq "libsvtav1") { "" } else { " -maxrate ${VideoBitrateK}k -bufsize $([int]($VideoBitrateK * 2))k" }
    return "-c:v $vCodec $presetArg -b:v ${VideoBitrateK}k$vbvArgs -pass $PassNum$passLogArg $aArgs"
}

# Двухпроходное сжатие до целевого размера. Возвращает $true при успехе.
function Invoke-TwoPassToTargetSize {
    param([string]$SrcPath, [string]$OutPath, [pscustomobject]$Meta, [double]$TargetMB)
    $duration = [double]$Meta.duration
    if ($duration -le 0) { return $false }

    $targetBytes  = [math]::Floor($TargetMB * 1MB * 0.98)  # 2% запас на контейнер
    $targetBits   = $targetBytes * 8.0
    $audioBits    = [double]$Meta.audioBitrate             # бит/сек (0 = аудио нет)
    $videoTotalK  = [int][math]::Floor(($targetBits / $duration - $audioBits) / 1000.0)
    $minVideoKbps = if ($Meta.width -ge 1920) { 300 } elseif ($Meta.width -ge 1280) { 200 } else { 120 }
    if ($videoTotalK -lt $minVideoKbps) { $videoTotalK = $minVideoKbps }

    $vCodec = switch ($script:codec) { "h265" {"libx265"} "av1" {"libsvtav1"} default {"libx264"} }
    $script:TwoPassDuration = $duration   # длительность для расчёта процента прогресса

    # libsvtav1 не поддерживает настоящий двухпроходный режим (-pass): pass 2 падает с
    # "Invalid stats file size". Для AV1 используем эмуляцию — однократное ABR-кодирование
    # с замером результата и повторным пересчётом битрейта, если файл вышел за лимит.
    if (-not (Test-TwoPassEncoder -Encoder $vCodec)) {
        Write-Host "  -> $('AV1 two-pass is not supported by libsvtav1; using single-pass target-size mode')" -ForegroundColor Yellow
        return Adjust-AV1ToTargetSize -SrcPath $SrcPath -OutPath $OutPath -StartBitrateK $videoTotalK `
            -MinBitrateK $minVideoKbps -TargetBytes ([math]::Floor($TargetMB * 1MB)) `
            -AudioBits $audioBits -Duration $duration
    }

    # Разделение видео-битрейта между проходами: первый проход — анализ (stats), второй — финальный файл
    $pass1K = [int][math]::Max(120, $videoTotalK * 0.4); $pass2K = $videoTotalK
    $passLog = Join-Path $env:TEMP ("ffmpeg2pass_" + [System.IO.Path]::GetFileNameWithoutExtension($OutPath))
    Remove-Item "$passLog*.log*" -Force -ErrorAction SilentlyContinue
    $swAll = [System.Diagnostics.Stopwatch]::StartNew()

    for ($pass = 1; $pass -le 2; $pass++) {
        $bk = if ($pass -eq 1) { $pass1K } else { $pass2K }
        $vArgs = Build-TwoPassArgs -VideoBitrateK $bk -AudioBitrateK ([int]($audioBits/1000)) -PassNum $pass -PassLogFile $passLog
        $args = "-hide_banner -loglevel info -i `"$SrcPath`" $vArgs -y `"$OutPath`""
        $logFile = Join-Path $env:TEMP "ffmpeg_comp_pass$pass.txt"
        if ($pass -eq 2 -and (Test-Path $OutPath)) { Remove-Item $OutPath -Force -ErrorAction SilentlyContinue }

        Write-Host "  -> $('Two-pass compression'): pass $pass/2 | $('Video bitrate'): ${bk} kbps" -ForegroundColor Cyan
        $proc = Start-Process -FilePath "ffmpeg" -ArgumentList $args -RedirectStandardError $logFile -PassThru -NoNewWindow

        $lastTime = -1.0; $lastLogSize = 0; $lastOutSize = 0; $lastProgressAt = $swAll.Elapsed
        $hung = $false
        $slowWarnState = @{ LastWarnAt = [DateTime]::MinValue }   # состояние предупреждения о медленных кадрах (two-pass)
        while (-not $proc.HasExited) {
            $currentTime = 0
            if (Test-Path $logFile) {
                try {
                    foreach ($line in @(Get-Content $logFile -Tail 5 -ErrorAction SilentlyContinue)) {
                        if ($line -match 'time=(\d+):(\d+):(\d+(?:\.\d+)?)') {
                            $currentTime = [int]$matches[1]*3600 + [int]$matches[2]*60 + [double]$matches[3]
                        }
                    }
                } catch {}
            }
            $percent = 0
            if ($duration -gt 0) { $percent = [math]::Min(100, ($currentTime / $duration) * 100) }
            $status = "Pass $pass/2 | $('Time'): $($swAll.Elapsed.ToString('hh\:mm\:ss')) | $('Press L to write log')"
            if ($duration -gt 0) { $status += " | $('Progress'): $([math]::Round($percent, 1))%" }
            Write-Progress -Activity "('Two-pass compression'): $(Split-Path $OutPath -Leaf)" -Status $status -PercentComplete $percent -Id 1

            $script:LastProgressInfo.CurrentTime = $currentTime
            $script:LastProgressInfo.Percent = $percent
            Warn-IfSlowProcessing -ElapsedSec $swAll.Elapsed.TotalSeconds -ProcessedVideoSec $currentTime -Ref $slowWarnState -Stage "Two-pass compression, pass $pass"
            if (Test-LoggingHotkey) {
                $res = Write-ProgressLog -FileName $SrcPath -Stage "CompressPass$pass" -Iteration $pass `
                    -CurrentCRF $videoTotalK -ElapsedSec $swAll.Elapsed.TotalSeconds -LogFile $logFile `
                    -FileCount 1 -Index 1
                if ($res.Success) { Write-Host "`n  [LOG] $('State written to log'): $($res.LogFile)" -ForegroundColor Magenta }
            }

            $logSize = 0; $outSize = 0
            try { if (Test-Path $logFile) { $logSize = (Get-Item $logFile).Length } } catch {}
            try { if (Test-Path $OutPath) { $outSize = (Get-Item $OutPath).Length } } catch {}
            if ($currentTime -gt $lastTime -or $logSize -ne $lastLogSize -or $outSize -ne $lastOutSize) {
                $lastTime = $currentTime; $lastLogSize = $logSize; $lastOutSize = $outSize
                $lastProgressAt = $swAll.Elapsed
            } elseif ($swAll.Elapsed.TotalSeconds -gt $script:MaxRuntimeSec) {
                $hung = $true
                Write-Host "`n  [!] $('Process hung detected: max runtime exceeded'). $('Stopping FFmpeg...')" -ForegroundColor Red
                try { & taskkill /F /T /PID $proc.Id 2>$null | Out-Null; $proc.Kill() } catch {}
                break
            } elseif (($swAll.Elapsed - $lastProgressAt).TotalSeconds -gt $script:NoProgressTimeoutSec) {
                $hung = $true
                Write-Host "`n  [!] $('Process hung detected: no progress for') $([int]$script:NoProgressTimeoutSec)$(' s'). $('Stopping FFmpeg...')" -ForegroundColor Red
                try { & taskkill /F /T /PID $proc.Id 2>$null | Out-Null; $proc.Kill() } catch {}
                break
            }
            Start-Sleep -Milliseconds 500
        }
        Write-Progress -Activity "('Two-pass compression'): $(Split-Path $OutPath -Leaf)" -Completed -Id 1

        if ($hung) {
            $savedLog = Save-FFmpegLogToRoot -SourceLog $logFile -Stage "two-pass_hang" -SrcName (Split-Path $OutPath -Leaf)
            Write-ErrorLog -Type "HANG" -FileName $SrcPath -Details (
                "Stage: Two-pass compression, pass $pass | Target: $TargetMB MB | Video bitrate: ${bk} kbps`n" +
                "Command: ffmpeg $args`n" +
                $(if ($savedLog) { "Full FFmpeg log saved to: $savedLog`n" } else { "" }) +
                "Last FFmpeg output:`n" + (Get-FFmpegTail -Path $logFile)
            ) | Out-Null
            Remove-Item $OutPath -Force -ErrorAction SilentlyContinue
            Remove-Item "$passLog*.log*" -Force -ErrorAction SilentlyContinue
            return $false
        }
        if ($pass -eq 2 -and -not ((Test-Path $OutPath) -and ((Get-Item $OutPath).Length -gt 0))) {
            $savedLog = Save-FFmpegLogToRoot -SourceLog $logFile -Stage "two-pass_error" -SrcName (Split-Path $OutPath -Leaf)
            Write-ErrorLog -Type "ERROR" -FileName $SrcPath -Details (
                "Stage: Two-pass compression, pass 2 failed | Target: $TargetMB MB | Video bitrate: ${bk} kbps`n" +
                "Command: ffmpeg $args`n" +
                $(if ($savedLog) { "Full FFmpeg log saved to: $savedLog`n" } else { "" }) +
                "Last FFmpeg output:`n" + (Get-FFmpegTail -Path $logFile)
            ) | Out-Null
            Remove-Item "$passLog*.log*" -Force -ErrorAction SilentlyContinue
            return $false
        }
    }
    Remove-Item "$passLog*.log*" -Force -ErrorAction SilentlyContinue

    # Финальная проверка: если файл всё ещё больше лимита — ужесточаем битрейт и пережимаем (до 2 попыток)
    $attempt = 0
    while ($attempt -lt 2) {
        $curBytes = if (Test-Path $OutPath) { (Get-Item $OutPath).Length } else { 0 }
        if ($curBytes -eq 0) { return $false }
        if ($curBytes -le [math]::Floor($TargetMB * 1MB)) { break }
        $attempt++
        $overRatio = $TargetMB * 1MB / [double]$curBytes
        $videoTotalK = [int][math]::Max($minVideoKbps, [math]::Floor($videoTotalK * $overRatio * 0.95))
        Write-Host "  -> $('Over target size, retrying'): pass $($attempt + 2)/... | $('Video bitrate'): ${videoTotalK} kbps" -ForegroundColor Cyan
        $bk = $videoTotalK
        $vArgs = Build-TwoPassArgs -VideoBitrateK ([int][math]::Max(120, $bk * 0.4)) -AudioBitrateK ([int]($audioBits/1000)) -PassNum 1 -PassLogFile $passLog
        $argsP1 = "-hide_banner -loglevel info -i `"$SrcPath`" $vArgs -y `"$OutPath`""
        $logP1 = Join-Path $env:TEMP "ffmpeg_comp_pass1.txt"
        $procP1 = Start-Process -FilePath "ffmpeg" -ArgumentList $argsP1 -RedirectStandardError $logP1 -Wait -PassThru -NoNewWindow
        $vArgs2 = Build-TwoPassArgs -VideoBitrateK $bk -AudioBitrateK ([int]($audioBits/1000)) -PassNum 2 -PassLogFile $passLog
        if (Test-Path $OutPath) { Remove-Item $OutPath -Force -ErrorAction SilentlyContinue }
        $argsP2 = "-hide_banner -loglevel info -i `"$SrcPath`" $vArgs2 -y `"$OutPath`""
        $logP2 = Join-Path $env:TEMP "ffmpeg_comp_pass2.txt"
        $procP2 = Start-Process -FilePath "ffmpeg" -ArgumentList $argsP2 -RedirectStandardError $logP2 -Wait -PassThru -NoNewWindow
        if (-not ((Test-Path $OutPath) -and ((Get-Item $OutPath).Length -gt 0))) {
            $savedLog = Save-FFmpegLogToRoot -SourceLog $logP2 -Stage "two-pass_retry_error" -SrcName (Split-Path $OutPath -Leaf)
            Write-ErrorLog -Type "ERROR" -FileName $SrcPath -Details ("Stage: Two-pass retry failed | Target: $TargetMB MB | Video bitrate: ${bk} kbps`n" + $(if ($savedLog) { "Full FFmpeg log saved to: $savedLog`n" } else { "" }) + "Last FFmpeg output:`n" + (Get-FFmpegTail -Path $logP2)) | Out-Null
            Remove-Item "$passLog*.log*" -Force -ErrorAction SilentlyContinue
            return $false
        }
    }
    Remove-Item "$passLog*.log*" -Force -ErrorAction SilentlyContinue
    return $true
}

# Получение метаданных файла: длительность, аудио-битрейт (бит/сек), разрешение
function Get-VideoMeta {
    param([string]$Path)
    $meta = [pscustomobject]@{ duration = 0.0; audioBitrate = 0.0; width = 0 }
    try {
        $json = & ffprobe -v error -print_format json -show_format -show_streams "$Path" 2>$null | Out-String
        if ($json) {
            $obj = $json | ConvertFrom-Json
            if ($obj.format.duration) { $meta.duration = [double]$obj.format.duration }
            foreach ($st in @($obj.streams)) {
                if ($st.codec_type -eq 'video' -and $st.width -and $meta.width -eq 0) { $meta.width = [int]$st.width }
                if ($st.codec_type -eq 'audio' -and $st.bit_rate) {
                    $br = [double]$st.bit_rate
                    if ($br -gt $meta.audioBitrate) { $meta.audioBitrate = $br }
                }
            }
        }
    } catch {
        Write-ErrorLog -Type "ERROR" -FileName $Path -Details "Stage: ffprobe metadata check failed`n$($_.Exception.Message)" | Out-Null
    }
    return $meta
}

function Write-ErrorLog {
    param(
        [string]$Type,        # ERROR | HANG | INFO | MANUAL
        [string]$FileName,
        [string]$Details
    )
    # Логи ошибок (ERROR/HANG) сохраняются ВСЕГДА; обычные логи (INFO/MANUAL) — только при EnableLogs
    if ((-not $global:Cfg.EnableLogs) -and ($Type -notin @('ERROR','HANG'))) { return $false }
    try {
        if (-not (Test-Path $script:LogsFolder)) { New-Item -ItemType Directory -Path $script:LogsFolder -Force | Out-Null }
        # Если лог-файл был удалён вручную — пересоздаём его с заголовком
        if (-not (Test-Path $script:ErrorLogFile)) {
            Set-Content -Path $script:ErrorLogFile -Value @(
                "=== Compression error log | Root folder: $ScriptDir | Started: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') ===", ""
            ) -Encoding UTF8
        }
        $entry = @(
            "======================================================================"
            "[$Type] $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
            "File: $FileName"
            "Settings: HW=$script:hwDevice | Codec=$script:codec | CRF=$script:crfValue | Preset=$script:speedPreset | VMAF=$(if($script:enableVMAF){'ON'}else{'OFF'})"
            "Details:"
            $Details
            ""
        ) -join [Environment]::NewLine
        Add-Content -Path $script:ErrorLogFile -Value $entry -Encoding UTF8
        return $true
    } catch { return $false }
}

function Get-FFmpegTail {
    param([string]$Path, [int]$Lines = 40)
    if (Test-Path $Path) {
        try { return ((Get-Content $Path -Tail $Lines -ErrorAction SilentlyContinue) -join "`n") } catch {}
    }
    return "(no output captured)"
}

# Сохраняет полный вывод ffmpeg в папку logs (для разбора проблемы)
# Снимки логов ошибок (этапы hang/error) сохраняются ВСЕГДА; обычные (manual и прочие) — только при EnableLogs
function Save-FFmpegLogToRoot {
    param([string]$SourceLog, [string]$Stage, [string]$SrcName)
    $isErrorStage = ($Stage -match 'hang|error')
    if ((-not $global:Cfg.EnableLogs) -and (-not $isErrorStage)) { return $null }
    try {
        if (-not (Test-Path $SourceLog)) { return $null }
        if (-not (Test-Path $script:LogsFolder)) { New-Item -ItemType Directory -Path $script:LogsFolder -Force | Out-Null }
        $safeName = ($SrcName -replace '[^\w\.\-]', '_')
        $dest = Join-Path $script:LogsFolder ("ffmpeg_{0}_{1}.log" -f $Stage, $safeName)
        Copy-Item -Path $SourceLog -Destination $dest -Force
        return $dest
    } catch { return $null }
}

# --- Лог по нажатию клавиши во время процесса сжатия ---
$script:LastProgressInfo = @{ CurrentTime = 0.0; Percent = 0.0 }  # обновляется циклом прогресса

# Проверяет, была ли нажата клавиша "L" (без блокировки цикла). Возвращает $true, если нажата.
function Test-LoggingHotkey {
    try {
        while ([Console]::KeyAvailable) {
            $k = [Console]::ReadKey($true)
            if ($k.Key -eq 'L' -or $k.KeyChar -eq 'l' -or $k.KeyChar -eq 'L') { return $true }
        }
    } catch {}
    return $false
}

# Создаёт запись в корневом логе ошибок с текущим состоянием процесса (по нажатию клавиши L)
function Write-ProgressLog {
    param(
        [string]$FileName,       # обрабатываемый файл
        [string]$Stage,          # Compress / VMAF
        [int]$Iteration,         # номер итерации сжатия
        [int]$CurrentCRF,        # текущий CRF
        [double]$ElapsedSec,     # сколько секунд идёт процесс
        [string]$LogFile,        # временный лог ffmpeg (для хвоста и сохранения копии)
        [int]$FileCount,         # всего файлов в очереди
        [int]$Index              # номер текущего файла
    )
    $info = $script:LastProgressInfo
    $elapsedStr = [TimeSpan]::FromSeconds($ElapsedSec).ToString('hh\:mm\:ss')
    $details = @(
        "Manual log request (key 'L' pressed)"
        "Stage: $Stage | File $Index/$FileCount | Iteration: $Iteration"
        "Progress: $([math]::Round($info.Percent, 1))% | FFmpeg time: $([math]::Round($info.CurrentTime, 1)) s | Elapsed: $elapsedStr"
    ) -join [Environment]::NewLine
    $savedLog = Save-FFmpegLogToRoot -SourceLog $LogFile -Stage "manual" -SrcName $FileName
    if ($savedLog) {
        $details += [Environment]::NewLine + "Full FFmpeg log snapshot saved to: $savedLog"
    }
    $details += [Environment]::NewLine + "Last FFmpeg output:" + [Environment]::NewLine + (Get-FFmpegTail -Path $LogFile)
    $ok = Write-ErrorLog -Type "MANUAL" -FileName $FileName -Details $details
    return [pscustomobject]@{ Success = $ok; LogFile = $script:ErrorLogFile; Snapshot = $savedLog }
}

# --- Вспомогательные функции основных настроек ---
# Drag & drop: при перетаскивании файлов в окно консоли Windows их пути добавляются в очередь сжатия.
function Add-FilesToQueue {
    param([string[]]$Paths)
    $added = 0; $skipped = 0
    foreach ($p in $Paths) {
        if ([string]::IsNullOrWhiteSpace($p)) { continue }
        $clean = $p.Trim().Trim('"').Trim("'")
        if (-not (Test-Path -LiteralPath $clean)) { $skipped++; continue }
        $item = Get-Item -LiteralPath $clean
        if ($item.PSIsContainer) {
            # если перетащили папку — берём из неё видеофайлы
            Get-ChildItem -LiteralPath $clean -File -ErrorAction SilentlyContinue | Where-Object { $extensions -contains $_.Extension.ToLower() } | ForEach-Object {
                if (-not $script:selectedFiles.Contains($_.FullName)) { $script:selectedFiles.Add($_.FullName); $added++ }
            }
        } elseif ($extensions -contains $item.Extension.ToLower()) {
            if (-not $script:selectedFiles.Contains($item.FullName)) { $script:selectedFiles.Add($item.FullName); $added++ }
        } else { $skipped++ }
    }
    return [pscustomobject]@{ Added = $added; Skipped = $skipped }
}

function Build-FileList {
    $items = @()
    foreach ($fp in $script:selectedFiles) {
        if (Test-Path -LiteralPath $fp) {
            $fi = New-Object System.IO.FileInfo($fp)
            $items += [pscustomobject]@{ Name = $fi.Name; FullName = $fi.FullName; BaseName = $fi.BaseName }
        }
    }
    return ,@($items)
}

# Пресеты ffmpeg-кодировщиков различаются: у libx264/libx265 они словесные (ultrafast..veryslow),
# а у libsvtav1 это число 0..10 (по умолчанию 4). Слово "medium" для SVT-AV1 невалидно и приводит к ошибке
# "Undefined constant or missing '(' in 'medium'". Поэтому пресет подбирается по кодировщику
# и учитывает выбор пользователя в пункте меню [3] (Resolve-SpeedPreset / Get-AutoPresetForEncoder выше).

function Build-FFmpegArgs {
    param([int]$Quality)
    $vArgs = ""
    if ($script:hwDevice -eq "CPU") {
        $enc = switch ($script:codec) { "h264" {"libx264"} "h265" {"libx265"} "av1" {"libsvtav1"} default {"libx264"} }
        $vArgs = "-c:v $enc -crf $Quality -preset $(Resolve-SpeedPreset -Encoder $enc)"
    } else {
        $enc = switch ($script:hwDevice) {
            "NVIDIA" { switch ($script:codec) { "h264" {"h264_nvenc"} "h265" {"hevc_nvenc"} "av1" {"av1_nvenc"} } }
            "AMD"    { switch ($script:codec) { "h264" {"h264_amf"} "h265" {"hevc_amf"} "av1" {"av1_amf"} } }
            "Intel"  { switch ($script:codec) { "h264" {"h264_qsv"} "h265" {"hevc_qsv"} "av1" {"av1_qsv"} } }
        }
        # Для аппаратных кодировщиков пресеты вида p1..p7; 'auto' = p4 (баланс качества/скорости)
        $hwPreset = if ([string]::IsNullOrWhiteSpace($script:speedPreset) -or $script:speedPreset -eq "auto") { "p4" } else { $script:speedPreset }
        $vArgs = "-c:v $enc -cq $Quality -preset $hwPreset"
    }
    return $vArgs
}

# --- Главный цикл меню ---
Load-Presets
# Если файлы были перетащены в окно при запуске — сразу добавляем их в очередь
$initialDrop = @($args)
if ($initialDrop.Count -gt 0) { Add-FilesToQueue -Paths $initialDrop | Out-Null }

:MainLoop do {
    Show-Banner "VIDEO COMPRESSION"
    $files = Build-FileList
    Write-Host "  $('Files for compression'): $($files.Count)" -ForegroundColor White
    foreach ($fd in $files) { Write-Host "    - $($fd.Name)" -ForegroundColor Gray }
    Write-Host "  $('HW'): $script:hwDevice | $('Codec'): $script:codec | $('CRF'): $script:crfValue | $('Speed preset'): $script:speedPreset" -ForegroundColor White
    Write-Host "  $('VMAF'): $(if($script:enableVMAF){'ON'}else{'OFF'}) | $('AutoCRF'): $(if($script:enableAutoCRF){'ON'}else{'OFF'}) | $('Presets'): $($script:presets.Count)" -ForegroundColor White
    $sizeTxt = if ($script:targetSizeMB -gt 0) { "<= $script:targetSizeMB MB" } else { "OFF" }
    Write-Host "  $('Max file size'): $sizeTxt" -ForegroundColor White
    Write-Host "  --------------------------------------------------------" -ForegroundColor DarkGray
    Write-Host "  [1] $('Add Files')" -ForegroundColor White
    Write-Host "  [2] $('Hardware & Codec')" -ForegroundColor White
    Write-Host "  [3] $('Quality & Speed')" -ForegroundColor White
    Write-Host "  [4] $('Max File Size') ($sizeTxt)" -ForegroundColor White
    Write-Host "  [5] $('VMAF Quality Check') ($(if($script:enableVMAF){'ON'}else{'OFF'}))" -ForegroundColor White
    Write-Host "  [6] $('Presets Management')" -ForegroundColor White
    Write-Host "  [7] $('Clear File List')" -ForegroundColor White
    Write-Host "  --------------------------------------------------------" -ForegroundColor DarkGray
    Write-Host "  [0] $('START COMPRESSION')" -ForegroundColor Green
    Write-Host "  [9] $('Back to Hub')" -ForegroundColor Red
    Write-Host "  $('Tip'): Press L during compression to write a log entry" -ForegroundColor DarkGray

    $c = Read-Host "  Choice"
    switch ($c) {
        '1' {
            Write-Host "`n  $('Drag file or folder with files into window, then press Enter:')  $('(empty line to cancel)')" -ForegroundColor Yellow
            $dropped = @()
            while ($true) {
                $line = Read-Host "  > "
                if ([string]::IsNullOrWhiteSpace($line)) { break }
                # строка может содержать несколько путей в кавычках или через пробел/запятую (как при drag&drop)
                $trimmedLine = $line.Trim().Trim('"')
                $parts = @([regex]::Matches($trimmedLine, '"([^"]*)"|[^",]+') | ForEach-Object { $_.Value.Trim().Trim('"') } | Where-Object { $_ })
                foreach ($pt in $parts) { $dropped += $pt.Trim().Trim('"', "'") }
            }
            if ($dropped.Count -gt 0) {
                $res = Add-FilesToQueue -Paths $dropped
                Write-Host "  [OK] $('Added'): $($res.Added)" -ForegroundColor Green
                if ($res.Skipped -gt 0) { Write-Host "  [!] $('Skipped (not found or not a video file)'): $($res.Skipped)" -ForegroundColor Yellow }
                Start-Sleep 1
            }
        }
        '2' {
            Show-Banner "HARDWARE & CODEC"
            Write-Host "  [1] CPU  [2] NVIDIA  [3] AMD  [4] Intel" -ForegroundColor White
            $hwC = Read-Host "  Select HW"
            $script:hwDevice = switch($hwC) { '1'{'CPU'} '2'{'NVIDIA'} '3'{'AMD'} '4'{'Intel'} default{'CPU'} }
            Write-Host "  [1] H.264  [2] H.265  [3] AV1" -ForegroundColor White
            $cC = Read-Host "  Select Codec"
            $script:codec = switch($cC) { '1'{'h264'} '2'{'h265'} '3'{'av1'} default{'h264'} }
        }
        '3' {
            # Качество и скорость: CRF + пресет скорости (-preset)
            Show-Banner "QUALITY & SPEED"
            $v = Read-Host "  CRF (0-51) [$script:crfValue]"
            if ($v -match '^\d+$') { $script:crfValue = [int]$v }
            Show-SpeedPresetMenu
        }
        '4' {
            # Отдельное меню ограничения максимального размера файла
            # (двухпроходное сжатие по битрейту до целевого веса)
            Show-Banner "MAX FILE SIZE"
            $curTxt = if ($script:targetSizeMB -gt 0) { "<= $script:targetSizeMB MB" } else { "OFF" }
            Write-Host "  $('Current'): $curTxt" -ForegroundColor White
            Write-Host "  [1] $('Off')  [2] 10 MB  [3] 20 MB  $('or enter custom size in MB')" -ForegroundColor White
            $sz = Read-Host "  Choice [$($script:targetSizeMB)]"
            if ($sz -eq '1') { $script:targetSizeMB = 0 }
            elseif ($sz -eq '2') { $script:targetSizeMB = 10 }
            elseif ($sz -eq '3') { $script:targetSizeMB = 20 }
            elseif ($sz -match '^\d+(\.\d+)?$' -and [double]$sz -gt 0) { $script:targetSizeMB = [double]$sz }
            $newTxt = if ($script:targetSizeMB -gt 0) { "<= $script:targetSizeMB MB" } else { "OFF" }
            Write-Host "  $('Max file size'): $newTxt" -ForegroundColor Green
            Start-Sleep 1
        }
        '5' { Show-VMAFMenu }
        '6' { Show-PresetsMenu }
        '7' { $script:selectedFiles.Clear() }
        '0' {
            if ($files.Count -eq 0) { Write-Host "`n  [X] $('No files found')" -ForegroundColor Red; Start-Sleep 2; continue }
            # Папка результата создаётся в главной директории скрипта (например: $ScriptDir\compressed)
            function Get-CompressedOutFile {
                param($SrcFile)
                $outDir = Join-Path $ScriptDir "compressed"
                if (-not (Test-Path $outDir)) { New-Item -ItemType Directory -Path $outDir -Force | Out-Null }
                return Join-Path $outDir "$($SrcFile.BaseName)_compressed.mp4"
            }

            # Пишем в корневой лог начало каждого прогона сжатия (INFO) — ошибки ищутся по метке [ERROR]/[HANG]
            $sizeTxt = if ($script:targetSizeMB -gt 0) { "<= $script:targetSizeMB MB" } else { "OFF" }
            Write-ErrorLog -Type "INFO" -FileName "$($files.Count) file(s)" -Details "Run started | Output: $ScriptDir\compressed\*_compressed.mp4 | MaxFileSize: $sizeTxt" | Out-Null

            try {
            $i = 1; foreach ($f in $files) {
                $outFile = Get-CompressedOutFile -SrcFile $f
                Write-Host "`n  [$i/$($files.Count)] $($f.Name)" -ForegroundColor Yellow

                # Получаем длительность для индикатора выполнения
                $duration = 0
                try {
                    $durStr = & ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$($f.FullName)" 2>$null
                    if ($durStr) { $duration = [double]$durStr }
                } catch {
                    Write-ErrorLog -Type "ERROR" -FileName $f.FullName -Details "Stage: ffprobe duration check failed`n$($_.Exception.Message)" | Out-Null
                }

                # --- Режим ограничения максимального размера файла (например, 10 или 20 МБ) ---
                if ($script:targetSizeMB -gt 0) {
                    $meta = Get-VideoMeta -Path $f.FullName
                    if ($meta.duration -le 0) {
                        Write-Host "  [X] $('Could not read video duration, skipping')" -ForegroundColor Red
                        $i++
                        continue
                    }
                    $srcMB = [math]::Round((Get-Item $f.FullName).Length / 1MB, 2)
                    $curOutMB = 0
                    if (Test-Path $outFile) { $curOutMB = [math]::Round((Get-Item $outFile).Length / 1MB, 2) }
                    if (($srcMB -le $script:targetSizeMB) -and ($curOutMB -eq 0 -or $curOutMB -le $script:targetSizeMB)) {
                        Write-Host "  [=] $('Already within size limit') ($srcMB $('MB'))" -ForegroundColor Gray
                        $i++
                        continue
                    }
                    $tpOk = Invoke-TwoPassToTargetSize -SrcPath $f.FullName -OutPath $outFile -Meta $meta -TargetMB $script:targetSizeMB
                    if (-not $tpOk) {
                        Write-Host "  [X] $('Two-pass compression failed, logged')" -ForegroundColor Red
                        break
                    }
                    $finalBytes = (Get-Item $outFile).Length
                    $finalMB = [math]::Round($finalBytes / 1MB, 2)
                    if ($finalBytes -gt [math]::Floor($script:targetSizeMB * 1MB)) {
                        Write-Host "  [!] $('Result exceeds target size'): $finalMB $('MB') > $script:targetSizeMB $('MB'). $('Lower bitrate floor reached')" -ForegroundColor Yellow
                        Write-ErrorLog -Type "ERROR" -FileName $f.FullName -Details "Stage: Two-pass result over target | Final: $finalMB MB | Target: $script:targetSizeMB MB" | Out-Null
                    } else {
                        Write-Host "  [OK] $('Final size'): $finalMB / $script:targetSizeMB $('MB')" -ForegroundColor Green
                    }
                    $i++
                    continue
                }

                                $currentCRF = $script:crfValue; $iteration = 0; $needsRecompress = $true
                while ($needsRecompress) {
                    $iteration++
                    $vArgs = Build-FFmpegArgs -Quality $currentCRF
                    $args = "-hide_banner -loglevel info -i `"$($f.FullName)`" $vArgs -c:a aac -b:a 128k -y `"$outFile`""
                    $logFile = Join-Path $env:TEMP "ffmpeg_comp.txt"

                    # Удаляем старый файл перед запуском, чтобы проверка была корректной
                    if (Test-Path $outFile) { Remove-Item $outFile -Force -ErrorAction SilentlyContinue }

                    $proc = Start-Process -FilePath "ffmpeg" -ArgumentList $args -RedirectStandardError $logFile -PassThru -NoNewWindow
                    $sw = [System.Diagnostics.Stopwatch]::StartNew()

                    # --- Анти-зависание: отслеживаем прогресс и время работы ---
                    $lastTime = -1.0; $lastLogSize = 0; $lastOutSize = 0; $lastProgressAt = $sw.Elapsed
                    $hung = $false
                    $slowWarnState = @{ LastWarnAt = [DateTime]::MinValue }   # состояние предупреждения о медленных кадрах
                    while (-not $proc.HasExited) {
                        $currentTime = 0
                        if (Test-Path $logFile) {
                            try {
                                $lastLines = Get-Content $logFile -Tail 5 -ErrorAction SilentlyContinue
                                foreach ($line in $lastLines) {
                                    if ($line -match 'time=(\d+):(\d+):(\d+(?:\.\d+)?)') {
                                        $currentTime = [int]$matches[1]*3600 + [int]$matches[2]*60 + [double]$matches[3]
                                    }
                                }
                            } catch {}
                        }

                        $percent = 0
                        if ($duration -gt 0) { $percent = [math]::Min(100, ($currentTime / $duration) * 100) }

                        $elapsed = $sw.Elapsed.ToString('hh\:mm\:ss')
                        $status = "$('Time'): $elapsed | $('Press L to write log')"
                        if ($duration -gt 0) { $status += " | $('Progress'): $([math]::Round($percent, 1))%" }

                        Write-Progress -Activity "$('Compressing'): $($f.Name)" -Status $status -PercentComplete $percent -Id 1

                        # Запоминаем текущий прогресс для записи лога по нажатию клавиши "L"
                        $script:LastProgressInfo.CurrentTime = $currentTime
                        $script:LastProgressInfo.Percent = $percent

                        # Предупреждение, если на кадры тратится слишком много времени
                        Warn-IfSlowProcessing -ElapsedSec $sw.Elapsed.TotalSeconds -ProcessedVideoSec $currentTime -Ref $slowWarnState -Stage "Compress (CRF $currentCRF)"

                        # Лог по нажатию клавиши: [L] — записать текущее состояние процесса в корневой лог
                        if (Test-LoggingHotkey) {
                            $res = Write-ProgressLog -FileName $f.FullName -Stage "Compress" -Iteration $iteration `
                                -CurrentCRF $currentCRF -ElapsedSec $sw.Elapsed.TotalSeconds -LogFile $logFile `
                                -FileCount $files.Count -Index $i
                            if ($res.Success) {
                                Write-Host "`n  [LOG] $('State written to log'): $($res.LogFile)" -ForegroundColor Magenta
                            } else {
                                Write-Host "`n  [X] $('Failed to write log')" -ForegroundColor Red
                            }
                        }

                        # Признак жизни: рост time= в выводе ffmpeg или размера файла лога/результата
                        $logSize = 0
                        try { if (Test-Path $logFile) { $logSize = (Get-Item $logFile).Length } } catch {}
                        $outSize = 0
                        try { if (Test-Path $outFile) { $outSize = (Get-Item $outFile).Length } } catch {}

                        if ($currentTime -gt $lastTime -or $logSize -ne $lastLogSize -or $outSize -ne $lastOutSize) {
                            $lastTime = $currentTime; $lastLogSize = $logSize; $lastOutSize = $outSize
                            $lastProgressAt = $sw.Elapsed
                        } elseif ($sw.Elapsed.TotalSeconds -gt $script:MaxRuntimeSec) {
                            $hung = $true
                            Write-Host "`n  [!] $('Process hung detected: max runtime exceeded'). $('Stopping FFmpeg...')" -ForegroundColor Red
                            try { & taskkill /F /T /PID $proc.Id 2>$null | Out-Null; $proc.Kill() } catch {}
                            break
                        } elseif (($sw.Elapsed - $lastProgressAt).TotalSeconds -gt $script:NoProgressTimeoutSec) {
                            $hung = $true
                            Write-Host "`n  [!] $('Process hung detected: no progress for') $([int]$script:NoProgressTimeoutSec)$(' s'). $('Stopping FFmpeg...')" -ForegroundColor Red
                            try { & taskkill /F /T /PID $proc.Id 2>$null | Out-Null; $proc.Kill() } catch {}
                            break
                        }
                        Start-Sleep -Milliseconds 500
                    }
                    $sw.Stop()
                    Write-Progress -Activity "$('Compressing'): $($f.Name)" -Completed -Id 1

                    if ($hung) {
                        $savedLog = Save-FFmpegLogToRoot -SourceLog $logFile -Stage "hang" -SrcName $f.Name
                        Write-ErrorLog -Type "HANG" -FileName $f.FullName -Details (
                            "CRF: $currentCRF | Encoder: $script:hwDevice/$script:codec`n" +
                            "Elapsed: $($sw.Elapsed.ToString('hh\:mm\:ss'))`n" +
                            $(if ($savedLog) { "Full FFmpeg log saved to: $savedLog`n" } else { "" }) +
                            "Last FFmpeg output:`n" + (Get-FFmpegTail -Path $logFile)
                        )
                        Write-Host "  [X] $('Logged to'): $script:ErrorLogFile" -ForegroundColor DarkGray
                        Remove-Item $outFile -Force -ErrorAction SilentlyContinue
                        break
                    }

                    # проверяем выходной файл, а не код завершения
                    $compressOK = (Test-Path $outFile) -and ((Get-Item $outFile -ErrorAction SilentlyContinue).Length -gt 0)
                    if (-not $compressOK) {
                        Write-Host "  [X] $('FFmpeg Error')" -ForegroundColor Red
                        $savedLog = Save-FFmpegLogToRoot -SourceLog $logFile -Stage "error" -SrcName $f.Name
                        Write-ErrorLog -Type "ERROR" -FileName $f.FullName -Details (
                            "Command: ffmpeg $args`n" +
                            "ExitCode: $(try { $proc.ExitCode } catch { 'n/a' })`n" +
                            $(if ($savedLog) { "Full FFmpeg log saved to: $savedLog`n" } else { "" }) +
                            "Last FFmpeg output:`n" + (Get-FFmpegTail -Path $logFile)
                        )
                        Write-Host "  [X] $('Logged to'): $script:ErrorLogFile" -ForegroundColor DarkGray
                        break
                    }

                    # Логика VMAF и AutoCRF
                    $needsRecompress = $false
                    if ($script:enableVMAF -and $iteration -le $script:maxIterations) {
                        Write-Host "  -> $('Calculating VMAF...')" -ForegroundColor White
                        $vmafArgs = "-hide_banner -loglevel info -i `"$($f.FullName)`" -i `"$outFile`" -lavfi `"[0:v]scale=1920:1080,fps=30[ref];[1:v]scale=1920:1080,fps=30[dist];[ref][dist]libvmaf`" -f null -"
                        $vmafLog = Join-Path $env:TEMP "vmaf_log.txt"

                        $vmafProc = Start-Process -FilePath "ffmpeg" -ArgumentList $vmafArgs -RedirectStandardError $vmafLog -PassThru -NoNewWindow
                        $vmafSw = [System.Diagnostics.Stopwatch]::StartNew()

                        # Анти-зависание для расчёта VMAF
                        $vmafLastTime = -1.0; $vmafLastLogSize = 0; $vmafLastProgressAt = $vmafSw.Elapsed
                        $vmafHung = $false
                        $vmafSlowWarnState = @{ LastWarnAt = [DateTime]::MinValue }   # состояние предупреждения о медленных кадрах (VMAF)
                        while (-not $vmafProc.HasExited) {
                            $vmafTime = 0
                            if (Test-Path $vmafLog) {
                                try {
                                    $vmafLastLines = Get-Content $vmafLog -Tail 5 -ErrorAction SilentlyContinue
                                    foreach ($line in $vmafLastLines) {
                                        if ($line -match 'time=(\d+):(\d+):(\d+(?:\.\d+)?)') {
                                            $vmafTime = [int]$matches[1]*3600 + [int]$matches[2]*60 + [double]$matches[3]
                                        }
                                    }
                                } catch {}
                            }
                            $vmafPercent = 0
                            if ($duration -gt 0) { $vmafPercent = [math]::Min(100, ($vmafTime / $duration) * 100) }
                            $vmafElapsed = $vmafSw.Elapsed.ToString('hh\:mm\:ss')
                            $vmafStatus = "$('Time'): $vmafElapsed | $('Progress'): $([math]::Round($vmafPercent, 1))% | $('Press L to write log')"
                            Write-Progress -Activity "$('Calculating VMAF'): $($f.Name)" -Status $vmafStatus -PercentComplete $vmafPercent -Id 2

                            # Запоминаем текущий прогресс для записи лога по нажатию клавиши "L"
                            $script:LastProgressInfo.CurrentTime = $vmafTime
                            $script:LastProgressInfo.Percent = $vmafPercent

                            # Предупреждение, если на кадры тратится слишком много времени
                            Warn-IfSlowProcessing -ElapsedSec $vmafSw.Elapsed.TotalSeconds -ProcessedVideoSec $vmafTime -Ref $vmafSlowWarnState -Stage "VMAF"

                            # Лог по нажатию клавиши: [L] — записать текущее состояние процесса VMAF в корневой лог
                            if (Test-LoggingHotkey) {
                                $res = Write-ProgressLog -FileName $f.FullName -Stage "VMAF" -Iteration $iteration `
                                    -CurrentCRF $currentCRF -ElapsedSec $vmafSw.Elapsed.TotalSeconds -LogFile $vmafLog `
                                    -FileCount $files.Count -Index $i
                                if ($res.Success) {
                                    Write-Host "`n  [LOG] $('State written to log'): $($res.LogFile)" -ForegroundColor Magenta
                                } else {
                                    Write-Host "`n  [X] $('Failed to write log')" -ForegroundColor Red
                                }
                            }

                            $vmafLogSize = 0
                            try { if (Test-Path $vmafLog) { $vmafLogSize = (Get-Item $vmafLog).Length } } catch {}

                            if ($vmafTime -gt $vmafLastTime -or $vmafLogSize -ne $vmafLastLogSize) {
                                $vmafLastTime = $vmafTime; $vmafLastLogSize = $vmafLogSize
                                $vmafLastProgressAt = $vmafSw.Elapsed
                            } elseif (($vmafSw.Elapsed - $vmafLastProgressAt).TotalSeconds -gt $script:NoProgressTimeoutSec) {
                                $vmafHung = $true
                                Write-Host "`n  [!] $('VMAF process hung detected'). $('Stopping FFmpeg...')" -ForegroundColor Red
                                try { & taskkill /F /T /PID $vmafProc.Id 2>$null | Out-Null; $vmafProc.Kill() } catch {}
                                break
                            }
                            Start-Sleep -Milliseconds 500
                        }
                        $vmafSw.Stop()
                        Write-Progress -Activity "$('Calculating VMAF'): $($f.Name)" -Completed -Id 2

                        if ($vmafHung) {
                            $savedLog = Save-FFmpegLogToRoot -SourceLog $vmafLog -Stage "vmaf_hang" -SrcName $f.Name
                            Write-ErrorLog -Type "HANG" -FileName $f.FullName -Details (
                                "Stage: VMAF calculation`n" +
                                "CRF: $currentCRF | Encoder: $script:hwDevice/$script:codec`n" +
                                "Elapsed: $($vmafSw.Elapsed.ToString('hh\:mm\:ss'))`n" +
                                $(if ($savedLog) { "Full FFmpeg log saved to: $savedLog`n" } else { "" }) +
                                "Last FFmpeg output:`n" + (Get-FFmpegTail -Path $vmafLog)
                            )
                            Write-Host "  [X] $('Logged to'): $script:ErrorLogFile" -ForegroundColor DarkGray
                            Remove-Item $vmafLog -Force -ErrorAction SilentlyContinue
                            break
                        }

                        $vmafScore = 0
                        if (Test-Path $vmafLog) {
                            $logContent = Get-Content $vmafLog -Raw -ErrorAction SilentlyContinue
                            if ($logContent -match 'VMAF score:\s*([\d\.]+)') { $vmafScore = [math]::Round([double]$matches[1], 2) }
                            elseif ($logContent -match '"vmaf":\s*([\d\.]+)') { $vmafScore = [math]::Round([double]$matches[1], 2) }
                            else {
                                $savedLog = Save-FFmpegLogToRoot -SourceLog $vmafLog -Stage "vmaf_parse_error" -SrcName $f.Name
                                Write-ErrorLog -Type "ERROR" -FileName $f.FullName -Details (
                                    "Stage: VMAF score not found in output`n" +
                                    $(if ($savedLog) { "Full FFmpeg log saved to: $savedLog`n" } else { "" }) +
                                    "Last FFmpeg output:`n" + (Get-FFmpegTail -Path $vmafLog)
                                )
                                Write-Host "  [X] $('VMAF parse error, logged'): $script:ErrorLogFile" -ForegroundColor DarkGray
                            }
                            Remove-Item $vmafLog -Force -ErrorAction SilentlyContinue
                        }
                        Write-Host "  -> VMAF: $vmafScore" -ForegroundColor $(if ($vmafScore -ge $script:vmafThreshold) { "Green" } else { "Yellow" })

                        if ($script:enableAutoCRF -and $vmafScore -lt $script:vmafThreshold -and $currentCRF -gt $script:minCRF) {
                            $currentCRF -= 2
                            $needsRecompress = $true
                            Remove-Item $outFile -Force -ErrorAction SilentlyContinue
                            Write-Host "  -> $('AutoCRF: Retrying with CRF') $currentCRF" -ForegroundColor Cyan
                        }
                    }
                }

                if (Test-Path $outFile) { Write-Host "  [OK] $('Saved')" -ForegroundColor Green }
                $i++
            }
            } catch {
                # Любая непредвиденная ошибка во время процесса сжатия — в корневой лог
                Write-ErrorLog -Type "ERROR" -FileName $(if ($f) { $f.FullName } else { "(unknown)" }) -Details (
                    "Stage: Unexpected error during compression loop`n" +
                    "Message: $($_.Exception.Message)`n" +
                    "Line: $($_.InvocationInfo.ScriptLineNumber) | $($_.InvocationInfo.Line.Trim())"
                ) | Out-Null
                Write-Host "  [X] $('Unexpected error, logged to'): $script:ErrorLogFile" -ForegroundColor Red
            }
            Write-Host "`n  [OK] $('Done! Press Enter to return.')" -ForegroundColor Green
            Read-Host
            break MainLoop
        }
        '9' { break MainLoop }
    }
} while ($true)

# Скрипт завершён (exit / break MainLoop). Если запущен из Хаба через "& $path",
# return здесь отдаёт управление обратно в меню Хаба. Без этой строки хаб-цикл
# запускал бы окно сжатия по кругу, и "окно сжатия" казалось незакрытым/нерабочим.
return