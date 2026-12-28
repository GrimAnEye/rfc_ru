# Настройки
$InputFile  = ".\rfc3261_clean.txt"
$OutputFile = ".\rfc3261_ru.md"
$StateFile  = ".\progress_pages.txt"
$Model      = "rfc-translator"
$ApiUrl     = "http://localhost:11434/api/chat"

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$utf8NoBom = New-Object System.Text.UTF8Encoding $false

if (-not (Test-Path $InputFile)) {
    Write-Error "Файл $InputFile не найден!"
    exit 1
}

# Подключаем HttpClient для построчного чтения потока (stream)
Add-Type -AssemblyName System.Net.Http
$httpClient = New-Object System.Net.Http.HttpClient
$httpClient.Timeout = [TimeSpan]::FromMinutes(15)

function Test-RawBlock {
    param([string]$Text)

    # 1. Псевдографика и таблицы (+---, --->, <---, ===>, |   |, _____)
    if ($Text -match '(\+---+|---+>|<-{3,}|={3,}>|<={3,}|\|\s{2,}\||_{5,})') {
        return $true
    }

    # 2. Сырые SIP-сообщения и заголовки
    if ($Text -match '(?m)^\s*(INVITE|ACK|BYE|CANCEL|REGISTER|OPTIONS)\s+sips?:.+SIP/2\.0' -or
        $Text -match '(?m)^\s*SIP/2\.0\s+\d{3}\s+' -or
        $Text -match '(?m)^\s*(Via|Record-Route|Route|Contact|Call-ID|CSeq|Max-Forwards|WWW-Authenticate|Proxy-Authenticate):\s+') {
        return $true
    }

    # 3. Формальная грамматика ABNF (Раздел 25)
    if ($Text -match '(?m)^\s*[a-zA-Z0-9_-]+\s*=\s*(1\*|\*|\(|"|%x[0-9A-Fa-f]{2}|ALPHA|DIGIT|SP|CRLF|HCOLON|SWS)') {
        return $true
    }

    return $false
}

function Invoke-TranslateStream {
    param(
        [string]$Text,
        [int]$PageNum,
        [int]$TotalPages
    )

    $prompt = "You are a professional English (en) to Russian (ru) translator. Your goal is to accurately convey the meaning and nuances of the original English text while adhering to Russian grammar, vocabulary, and cultural sensitivities. Produce only the Russian translation, without any additional explanations or commentary. Please translate the following English text into Russian:`n`n`n$Text"

    $bodyObj = @{
        model    = $Model
        stream   = $true
        messages = @(
            @{
                role    = "user"
                content = $prompt
            }
        )
    }

    $jsonBody = $bodyObj | ConvertTo-Json -Depth 4 -Compress
    $content  = New-Object System.Net.Http.StringContent($jsonBody, $utf8NoBom, "application/json")
    $request  = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Post, $ApiUrl)
    $request.Content = $content

    # Отправляем запрос и начинаем читать ответ сразу по мере поступления заголовков
    $response = $httpClient.SendAsync($request, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
    if (-not $response.IsSuccessStatusCode) {
        throw "HTTP ошибка Ollama: $($response.StatusCode)"
    }

    $stream = $response.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
    $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8)

    $sb = New-Object System.Text.StringBuilder
    $tokenCount = 0
    $sw = [System.Diagnostics.Stopwatch]::StartNew()

    Write-Host "`n--- [Стр. $PageNum/$TotalPages] Старт генерации ($($Text.Length) симв.) ---" -ForegroundColor DarkCyan

    while (-not $reader.EndOfStream) {
        $line = $reader.ReadLine()
        if ([string]::IsNullOrWhiteSpace($line)) { continue }

        $chunkObj = $line | ConvertFrom-Json
        if ($chunkObj.message -and $chunkObj.message.content) {
            $piece = $chunkObj.message.content
            [void]$sb.Append($piece)
            $tokenCount++

            # Выводим каждый токен в консоль в реальном времени
            Write-Host $piece -NoNewline -ForegroundColor Gray
        }

        if ($chunkObj.done -eq $true) {
            $sw.Stop()
            $sec = [math]::Round($sw.Elapsed.TotalSeconds, 1)
            $tps = if ($sec -gt 0) { [math]::Round($tokenCount / $sec, 1) } else { 0 }
            Write-Host "`n--- [Стр. $PageNum/$TotalPages] Готово: $tokenCount токенов за $sec сек. ($tps ток/сек) ---" -ForegroundColor Green
            break
        }
    }

    $reader.Dispose()
    $stream.Dispose()
    $response.Dispose()

    return $sb.ToString().Trim()
}

# Читаем файл и делим на страницы по 4 и более переводам строки
$rawText = [System.IO.File]::ReadAllText($InputFile, [System.Text.Encoding]::UTF8)
$pages = $rawText -split "(\r?\n){4,}" | Where-Object { $_.Trim() -ne "" }

$startPage = 0
if (Test-Path $StateFile) {
    $startPage = [int](Get-Content $StateFile -Raw).Trim()
    Write-Host "Продолжаем со страницы $($startPage + 1) из $($pages.Count)..." -ForegroundColor Cyan
} else {
    Write-Host "Найдено страниц: $($pages.Count)" -ForegroundColor Cyan
}

$totalSw = [System.Diagnostics.Stopwatch]::StartNew()

for ($pIdx = $startPage; $pIdx -lt $pages.Count; $pIdx++) {
    $pageNum  = $pIdx + 1
    $pageText = $pages[$pIdx]

    # Верхний прогресс-бар в окне терминала с расчётом оставшегося времени (ETA)
    $doneCount = $pIdx - $startPage
    $pct = [int](($pIdx / $pages.Count) * 100)
    $etaStr = "расчёт..."
    if ($doneCount -gt 0) {
        $avgSecPerPage = $totalSw.Elapsed.TotalSeconds / $doneCount
        $remSec = [int]($avgSecPerPage * ($pages.Count - $pIdx))
        $etaStr = ([TimeSpan]::FromSeconds($remSec)).ToString("hh\:mm\:ss")
    }
    Write-Progress -Activity "Перевод RFC 3261 ($Model)" -Status "Страница $pageNum из $($pages.Count) ($pct%) | Осталось: ~$etaStr" -PercentComplete $pct

    $blocks = $pageText -split "(\r?\n){2,}" | Where-Object { $_.Trim() -ne "" }
    $pageResult = [System.Collections.Generic.List[string]]::new()
    $textBuffer = ""

    try {
        foreach ($b in $blocks) {
            if (Test-RawBlock $b) {
                if ($textBuffer.Trim().Length -gt 0) {
                    $pageResult.Add((Invoke-TranslateStream -Text $textBuffer.Trim() -PageNum $pageNum -TotalPages $pages.Count))
                    $textBuffer = ""
                }
                Write-Host "[Стр. $pageNum/$($pages.Count)] Пропуск псевдографики / примера кода" -ForegroundColor DarkYellow
                $pageResult.Add("``````text`n$($b.TrimEnd())`n``````")
            }
            else {
                if ($textBuffer.Length -gt 0) { $textBuffer += "`n`n" }
                $textBuffer += $b
            }
        }

        if ($textBuffer.Trim().Length -gt 0) {
            $pageResult.Add((Invoke-TranslateStream -Text $textBuffer.Trim() -PageNum $pageNum -TotalPages $pages.Count))
        }

        $finalPage = ($pageResult -join "`n`n")
        [System.IO.File]::AppendAllText($OutputFile, "$finalPage`n`n", $utf8NoBom)
        [System.IO.File]::WriteAllText($StateFile, ($pIdx + 1).ToString(), $utf8NoBom)
    }
    catch {
        Write-Host "`nОШИБКА на странице $pageNum!" -ForegroundColor Red
        Write-Error $_.Exception.Message
        Write-Host "Прогресс сохранён. Перезапустите скрипт для продолжения." -ForegroundColor Yellow
        $httpClient.Dispose()
        exit 1
    }
}

Write-Progress -Activity "Перевод RFC 3261 ($Model)" -Completed
$httpClient.Dispose()
Write-Host "`nПеревод полностью завершён за $($totalSw.Elapsed.ToString('hh\:mm\:ss'))! Результат в $OutputFile" -ForegroundColor Green
