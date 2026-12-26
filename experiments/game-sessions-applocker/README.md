# Проверка AppLocker для игровых сессий Smooth

Первый этап плана для Smooth 0.5.0. Стенд состоит из сценария подготовки политик и короткой пробы запуска. Они предназначены для отдельной Windows 11 или виртуальной машины со снимком. Политики применяются вручную из отдельной административной учётки. Подготовка XML сама по себе не меняет Windows.

## Подготовка

1. Создать локальную стандартную учётку, например `SmoothLab`, и отдельно проверить вход администратора. Убедиться, что компьютер не управляется организацией через домен или MDM. Создать снимок до изменения AppLocker и записать редакцию и номер сборки из `winver`.
2. Войти как `SmoothLab` и проверить две настоящие игры через лаунчер и прямым запуском. Записать пути исполняемых файлов, которые запускают сами игры. Для игры из Microsoft Store записать точный `Name` из `Get-AppxPackage`, запущенного под `SmoothLab`. Для проверки рабочего стола доступна [русская сборка Smooth 0.5.0](https://github.com/Pavel-Red/smooth-russ/actions/runs/51946347475).
3. Поместить скрипты и EXE-пробу в каталог, доступный стандартному пользователю для чтения и запуска. Политики и резервную копию хранить внутри профиля администратора. В Windows PowerShell 5.1 от администратора собрать пробу и создать политики. Заменить демонстрационные пути путями двух игр. Чтобы включить игру из Store, добавить `-PackageName 'Точное.Имя.Пакета'`.

```powershell
$lab = 'C:\Program Files\SmoothLab'
$policy = Join-Path $env:USERPROFILE 'SmoothLabPolicies'
$probe = Join-Path $lab 'SmoothLabProbe.exe'
$source = Join-Path $env:TEMP 'SmoothLabProbe.cs'

Set-Content -LiteralPath $source -Value 'static class Probe { static int Main() { return 0; } }'
& "$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\csc.exe" /nologo /target:exe "/out:$probe" $source
if ($LASTEXITCODE -ne 0) { throw 'Probe compilation failed.' }

$games = @(
    'C:\Games\First\First.exe',
    'C:\Games\Second\Second.exe',
    $probe
)
& "$lab\New-LabPolicies.ps1" -GameUser 'SmoothLab' -GameExe $games -OutputDirectory $policy
Test-AppLockerPolicy -XmlPolicy (Join-Path $policy 'blocked.xml') -Path $games -User "$env:COMPUTERNAME\SmoothLab"
```

Сценарий сохраняет исходную локальную политику в `original-local.xml`. Для теста он использует правила издателя для подписанных игр и хеши для остальных. После обновления игры с правилом хеша тест следует повторить с новым EXE. Проверьте перечень правил перед применением, включая издателя, продукт и имя файла. В отдельной коллекции Appx базовое правило позволяет подписанным пакетам запускаться. Для EXE действует базовое разрешение и точечные запреты по SID. Без базового разрешения AppLocker блокирует приложения по умолчанию, как только в коллекции появляются правила. [Правила AppLocker](https://learn.microsoft.com/en-us/windows/security/application-security/application-control/applocker/understanding-applocker-rule-behavior) · [Правила издателя](https://learn.microsoft.com/en-us/windows/security/threat-protection/windows-defender-application-control/applocker/understanding-the-publisher-rule-condition-in-applocker)

## Измерения

В административной учётке включить службу Application Identity и применить политику аудита. До смены каждой политики записывать время UTC и закрывать уже запущенные копии игр.

```powershell
sc.exe config AppIDSvc start=auto
if ($LASTEXITCODE -ne 0) { throw 'Unable to configure Application Identity.' }
Start-Service AppIDSvc
$since = Get-Date
Set-AppLockerPolicy -XmlPolicy (Join-Path $policy 'audit.xml')
```

При смене файла здесь намеренно заменяется вся локальная политика чистой тестовой машины. Microsoft описывает это поведение отдельно от слияния правил. Возврат к снимку нужен для восстановления исходной конфигурации службы после эксперимента. [Служба Application Identity](https://learn.microsoft.com/en-us/windows/security/threat-protection/windows-defender-application-control/applocker/configure-the-application-identity-service) · [Set-AppLockerPolicy](https://learn.microsoft.com/powershell/module/applocker/set-applockerpolicy)

| Сценарий | Критерий проверки |
| --- | --- |
| `audit.xml` | Под `SmoothLab` обе игры запускаются, а журнал AppLocker фиксирует потенциальный запрет для их EXE. Отдельно проверить прямой запуск и лаунчер. Для выбранного пакета Store искать событие аудита в Appx. |
| `blocked.xml` | Прямой запуск и запуск через лаунчер блокируются, в журналах есть события по соответствующим файлам или пакету и SID. Explorer, Smooth и обычные приложения открываются. Из отдельной учётки взрослого игры доступны. |
| `allowed.xml`, затем `blocked.xml` | При смене политики обе игры сначала снова доступны, затем блокируются. Проба ниже измеряет задержку на холодных запусках EXE. Проверить, что AppLocker не закрывает уже работающую игру сам по себе. |
| Перезагрузка и новый вход после `allowed.xml` | Контрольный опыт для постоянной политики. Зафиксировать поведение на первом запуске до ручного восстановления запрета. Файл имитирует сохранённое разрешение без механизма отзыва. |
| Новый вход после безлимита и загрузка после истечения срока | Когда появится механизм отзыва, проверить выход, перезагрузку, холодный старт и прерывание работы механизма отзыва. Любой подтверждённый запуск игры до восстановления запрета означает, что вариант не прошёл. Вход на рабочий стол и обычные приложения должны оставаться доступными. |
| Выход целевого пользователя | На изолированном стенде с пробным несохранённым документом зафиксировать поведение при выходе, в том числе сохранение сеанса администратора. Для контрольного опыта определить целевой сеанс через `quser`, затем использовать `logoff <ID>` из учётки взрослого. Согласовать решение о принудительном выходе перед тестированием семейного ПК. |

Для сравнения времени смены политики запустить пробу как стандартный пользователь, а файл политики сменить из отдельного сеанса администратора. Для замера первого запуска после входа запускать ту же команду задачей с триггером входа, выполняемой в интерактивном контексте `SmoothLab`, без повышения и без задержки. Удалить задачу после измерений.

```powershell
& 'C:\Program Files\SmoothLab\Measure-LabLaunch.ps1' `
    -ProbeExe 'C:\Program Files\SmoothLab\SmoothLabProbe.exe' `
    -CsvPath "$env:USERPROFILE\SmoothLabLaunch.csv" -Attempts 80 -IntervalMs 250
```

Проба фиксирует начало и конец попытки в UTC, SID, ID сеанса, результат и код Windows. `LaunchError` сам по себе не доказывает блокировку. Для подтверждения сопоставьте время и EXE с журналом. Период между последней успешной и первой запрещённой попыткой ограничивает точность замера. Задача входа также имеет задержку запуска, поэтому отсутствие успешного запуска в CSV не доказывает отсутствие окна перед первой попыткой.

После каждой серии собрать события из административной учётки:

```powershell
$channels = @(
    'Microsoft-Windows-AppLocker/EXE and DLL',
    'Microsoft-Windows-AppLocker/Packaged app-Execution'
)
$filter = @{
    LogName = $channels
    StartTime = $since
    Id = 8000, 8001, 8002, 8003, 8004, 8008, 8020, 8021, 8022, 8027
}
$fields = @(
    'Id'
    'LogName'
    'RecordId'
    @{ Name = 'TimeUtc'; Expression = { $_.TimeCreated.ToUniversalTime().ToString('o') } }
    @{ Name = 'EventXml'; Expression = { $_.ToXml() } }
)
Get-WinEvent -FilterHashtable $filter | Sort-Object TimeCreated |
    Select-Object -Property $fields |
    Export-Csv -LiteralPath (Join-Path $policy 'applocker-events.csv') -NoTypeInformation -Encoding UTF8
```

События `8003` и `8021` относятся к аудиту, `8004` и `8022` к блокировке. Событие `8001` подтверждает применение политики. Зафиксируйте ошибки применения и отсутствие ожидаемых событий отдельно. [События AppLocker](https://learn.microsoft.com/en-us/windows/security/application-security/application-control/app-control-for-business/applocker/using-event-viewer-with-applocker)

## Завершение опыта и решение по реализации

Восстановить сохранённую локальную политику и проверить доступность игр из `SmoothLab`. Затем вернуть снимок стенда, чтобы откатить настройки службы, учётные записи и задачу измерения.

```powershell
Set-AppLockerPolicy -XmlPolicy (Join-Path $policy 'original-local.xml')
Get-AppLockerPolicy -Local -Xml
```

В протокол вписать сборку Windows, игры, путь запуска, SID, UTC смены политики и первой попытки, результат приложения, ID события и состояние обычных приложений. При новом входе и перезагрузке записать также время входа и первого подтверждённого запрета.

Для перехода к защищённым командам Smooth нужно доказать, что безлимит теряет силу вместе с интерактивным входом и что действует запрет при ошибке восстановления. Если доступ открыт постоянным изменением локальной политики, задача входа может вернуть запрет только после своего запуска. У такого подхода нет подтверждённой гарантии на момент первого запуска. Следующий кандидат должен сохранять запрет по умолчанию, а временное разрешение ограничивать самим действующим входом либо обеспечивать подтверждённое восстановление до выдачи доступа к рабочему столу.
