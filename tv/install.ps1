# Пульт YaMUC: установка на Android TV с Windows. Работает в PowerShell 2.0 и новее.
# Ничего не ставит на компьютер: adb от Google скачивается во временную папку и в конце удаляется.

function Install-YamucRemote {
    $base = 'https://raw.githubusercontent.com/Mag1c3R/YaMUC-iOS/main/tv'
    $pkg = 'io.github.mag1c3r.yamuc.remote'
    $service = "$pkg/$pkg.RemoteService"
    # adb пишет в поток ошибок и обычные сообщения: старый PowerShell остановился бы на них.
    $ErrorActionPreference = 'Continue'
    $script:adb = $null; $script:tv = $null

    function Step($t) { Write-Host ''; Write-Host $t -ForegroundColor Cyan }
    function Ask($t) { return ([string](Read-Host $t)) -replace '\s', '' }
    function Adb { return ((& $script:adb $args 2>&1 | ForEach-Object { "$_" }) -join "`n") }
    function Tv { $all = @('-s', $script:tv) + $args; return ((& $script:adb $all 2>&1 | ForEach-Object { "$_" }) -join "`n").Trim() }

    function Get-File($url, $to) {
        # TLS 1.2 числом: в старом .NET у него нет имени.
        try { [Net.ServicePointManager]::SecurityProtocol = [Enum]::ToObject([Net.SecurityProtocolType], 3072) } catch { }
        try { (New-Object Net.WebClient).DownloadFile($url, $to); return } catch { $why = $_.Exception.Message }
        $curl = Get-Command curl.exe -ErrorAction SilentlyContinue
        if ($curl) { & curl.exe -fsSL -o $to $url; if ($LASTEXITCODE -eq 0) { return } }
        # Без .NET, средствами самого Windows.
        try {
            $r = New-Object -ComObject WinHttp.WinHttpRequest.5.1
            try { $r.Option(9) = 2048 } catch { }
            $r.Open('GET', $url, $false); $r.Send()
            if ($r.Status -eq 200) { [IO.File]::WriteAllBytes($to, [byte[]]$r.ResponseBody); return }
        } catch { }
        throw "Не скачалось: $url`n$why"
    }

    function Expand-Zip($zip, $to) {
        try {
            Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
            [IO.Compression.ZipFile]::ExtractToDirectory($zip, $to)
        } catch {
            # Старый .NET не умеет открывать архивы, а сам Windows умеет.
            $shell = New-Object -ComObject Shell.Application
            $shell.NameSpace($to).CopyHere($shell.NameSpace($zip).Items(), 0x14)
        }
    }

    function Get-Adb($tmp) {
        $own = @(Get-Command adb -CommandType Application -ErrorAction SilentlyContinue)
        if ($own.Count -gt 0) { return $own[0].Definition }
        $os = 'windows'; $exe = 'adb.exe'
        if ([Environment]::OSVersion.Platform -eq 'Unix') { $exe = 'adb'; $os = 'linux'; if (Test-Path /System/Library) { $os = 'darwin' } }
        Write-Host 'Скачиваю adb с сайта Google...'
        $zip = Join-Path $tmp 'adb.zip'
        Get-File "https://dl.google.com/android/repository/platform-tools-latest-$os.zip" $zip
        Expand-Zip $zip $tmp
        $file = Join-Path (Join-Path $tmp 'platform-tools') $exe
        if (-not (Test-Path $file)) { throw 'Архив с adb не открылся. Запустите команду ещё раз.' }
        if ($exe -eq 'adb') { & chmod +x $file }
        return $file
    }

    function Get-State {
        foreach ($l in (Adb devices) -split "`n") { $p = $l.Trim() -split '\s+'; if ($p[0] -eq $script:tv) { return $p[1] } }
        return ''
    }

    # Ждёт, пока на телевизоре нажмут «Разрешить».
    function Test-Reach {
        $null = Adb connect $script:tv
        $told = $false
        for ($n = 0; $n -lt 45; $n++) {
            $s = Get-State
            if ($s -eq 'device') { return $true }
            if ($s -eq 'unauthorized' -and -not $told) {
                $told = $true
                Write-Host 'На телевизоре появился вопрос об отладке. Отметьте «Всегда разрешать» и нажмите «Разрешить».'
            }
            # Телевизора по этому адресу нет: долго ждать нечего.
            if ($s -eq '' -and $n -ge 2) { return $false }
            if ($s -eq 'offline') { $null = Adb disconnect $script:tv; $null = Adb connect $script:tv }
            Start-Sleep -Seconds 2
        }
        return $false
    }

    function Connect-Tv {
        Step 'Подключение к телевизору'
        Write-Host 'IP-адрес есть на телевизоре: Настройки → Сеть и интернет → ваша сеть.'
        while ($true) {
            $a = Ask 'IP-адрес телевизора'
            if ($a -notmatch '^\d+\.\d+\.\d+\.\d+(:\d+)?$') { Write-Host 'Нужен адрес из цифр, например 192.168.1.50'; continue }
            $ip = ($a -split ':')[0]
            if ($a -match ':') { $script:tv = $a } else { $script:tv = $ip + ':5555' }
            if (Test-Reach) { return }
            Write-Host ''
            Write-Host "Телевизор $($script:tv) не ответил."
            Write-Host '  1 - ввести адрес ещё раз (проверьте, что отладка включена, а сеть у компьютера и телевизора одна)'
            Write-Host '  2 - на телевизоре включена «Отладка по Wi-Fi», есть код подключения'
            if ((Ask 'Выберите 1 или 2') -ne '2') { continue }
            Write-Host 'На телевизоре: Отладка по Wi-Fi → Подключить устройство с помощью кода.'
            $port = Ask 'Порт рядом с кодом (цифры после двоеточия)'
            $code = Ask 'Код из 6 цифр'
            if ((Adb pair ($ip + ':' + $port) $code) -notmatch 'Successfully paired') { Write-Host 'Код не подошёл. Откройте на телевизоре новый код и попробуйте ещё раз.'; continue }
            Write-Host 'Теперь закройте окно с кодом. На экране «Отладка по Wi-Fi» есть строка «IP-адрес и порт».'
            $script:tv = $ip + ':' + (Ask 'Порт из этой строки')
            if (Test-Reach) { return }
            Write-Host "Не получилось подключиться к $($script:tv)."
        }
    }

    function Test-Installed { return ((Tv shell pm list packages $pkg) -split '\s+') -contains "package:$pkg" }
    function Get-Services { $v = Tv shell settings get secure enabled_accessibility_services; if ($v -eq 'null') { $v = '' }; return $v }
    function Test-Service($list) { return (':' + $list + ':').Contains(":$pkg/") }

    function Install-Helper($tmp) {
        $sdk = 0; $null = [int]::TryParse((Tv shell getprop ro.build.version.sdk), [ref]$sdk)
        if ($sdk -lt 26) { throw 'Нужен Android TV 8 или новее.' }
        Step 'Установка'
        $apk = Join-Path $tmp 'yamuc-remote.apk'
        if ($env:YAMUC_APK -and (Test-Path $env:YAMUC_APK)) { Copy-Item $env:YAMUC_APK $apk } else { Get-File "$base/yamuc-remote.apk" $apk }
        $out = Tv install -r $apk
        if ($out -match 'UPDATE_INCOMPATIBLE') { $null = Tv uninstall $pkg; $out = Tv install $apk }
        if ($out -match 'INSTALL_FAILED|rror|ailure' -or -not (Test-Installed)) { throw "Телевизор не принял помощника: $out" }
        # Чтобы помощник мог ставить свои новые версии.
        $null = Tv shell "appops set $pkg REQUEST_INSTALL_PACKAGES allow; appops set --uid $pkg REQUEST_INSTALL_PACKAGES allow 2>/dev/null; true"
        # Чужие службы в этом списке остаются: наша только добавляется.
        $list = Get-Services
        if (-not (Test-Service $list)) { if ($list) { $list = $list + ':' + $service } else { $list = $service } }
        $null = Tv shell "settings put secure enabled_accessibility_services '$list'"
        $null = Tv shell settings put secure accessibility_enabled 1
        Start-Sleep -Seconds 2
        # На главный экран: помощник узнаёт, какая программа открыта, только когда она сменяется.
        $null = Tv shell input keyevent 3
        if (-not (Test-Service (Get-Services))) { throw 'Помощник установлен, но не включился. Включите его сами: Настройки → Система → Спец. возможности → Пульт YaMUC.' }
        Step 'Готово: «Пульт YaMUC» установлен и включён.'
        Write-Host 'Включите музыку в YaMUC на iPhone и выведите экран на телевизор.'
    }

    function Remove-Helper {
        Step 'Удаление'
        if (-not (Test-Installed)) { Write-Host 'Помощника на телевизоре нет.'; return }
        $null = Tv uninstall $pkg
        if (Test-Installed) { throw 'Не удалилось. Удалите сами: Настройки → Приложения → Пульт YaMUC.' }
        Step 'Готово: «Пульт YaMUC» удалён.'
    }

    Step 'Пульт YaMUC для Android TV'
    Write-Host '  1 - установить или обновить'
    Write-Host '  2 - удалить'
    $what = Ask 'Выберите 1 или 2'
    if ($what -ne '1' -and $what -ne '2') { Write-Host 'Нужно 1 или 2.' -ForegroundColor Red; return }

    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('yamuc-' + [Guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $tmp
    # Свой порт: adb, который уже запущен на компьютере, не трогаем.
    $port = $env:ANDROID_ADB_SERVER_PORT; $env:ANDROID_ADB_SERVER_PORT = '5137'
    try {
        $script:adb = Get-Adb $tmp
        Connect-Tv
        if ($what -eq '2') { Remove-Helper } else { Install-Helper $tmp }
    } catch {
        Write-Host ''; Write-Host $_.Exception.Message -ForegroundColor Red
    } finally {
        if ($script:adb) { $null = Adb kill-server; Start-Sleep -Milliseconds 500 }
        $env:ANDROID_ADB_SERVER_PORT = $port
        Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
    }
}

Install-YamucRemote
