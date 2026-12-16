# This script intentionally installs software. NEVER run it on a family/development PC.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
if (!$env:BG_CHANNEL) { $env:BG_CHANNEL='stable' }
if ($env:BG_CHANNEL -notin @('stable','test')) { throw 'Invalid release channel' }
Set-StrictMode -Version Latest
$lab = $env:GITHUB_REPOSITORY -eq 'vexonastudios/bodee-guard' -and $env:BG_INSTALLER_LAB -eq 'private-validation'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or
    (!$lab -and $env:GITHUB_REPOSITORY -ne 'vexonastudios/bodeeguard-stable-releases')) { throw 'Disposable GitHub-hosted release VM required' }
if ($lab -and ($env:BG_CHANNEL -ne 'test' -or $env:GITHUB_EVENT_NAME -ne 'workflow_dispatch')) { throw 'Private lab requires a manual validation run' }
if ($env:BG_VERSION -notmatch '^\d{1,5}\.\d{1,5}\.\d{1,5}$' -or $env:BG_EXPECTED_SHA -notmatch '^[a-f0-9]{64}$' -or $env:BG_EXPECTED_SIZE -notmatch '^\d{4,9}$') { throw 'Invalid artifact identity' }
$out = Join-Path $env:GITHUB_WORKSPACE 'acceptance-output'
New-Item -ItemType Directory -Path $out -Force | Out-Null
$receipt = [ordered]@{ schemaVersion=2; purpose='bodeeguard-real-installer-smoke'; channel=$env:BG_CHANNEL; version=$env:BG_VERSION; sha256=$env:BG_EXPECTED_SHA; size=[long]$env:BG_EXPECTED_SIZE; runUrl="https://github.com/$env:GITHUB_REPOSITORY/actions/runs/$env:GITHUB_RUN_ID"; runnerImage=$env:ImageVersion; checkedAt=(Get-Date).ToUniversalTime().ToString('o'); status='failed'; checks=@() }
$builds = @{ 'standard-2022' = 20348; 'spaced-profile-2025' = 26100; 'recovery-2022' = 20348 }
$os = Get-CimInstance Win32_OperatingSystem
if (!$builds.ContainsKey($env:BG_PROFILE) -or [int]$os.BuildNumber -ne $builds[$env:BG_PROFILE] -or $os.ProductType -ne 3) { throw 'Wrong Windows test image' }
$recovery = $env:BG_PROFILE -eq 'recovery-2022'
$secondary = $env:BG_PROFILE -eq 'spaced-profile-2025'
$receipt.profile = $env:BG_PROFILE
$receipt.windowsBuild = [int]$os.BuildNumber
$receipt.workflowCommit = $env:GITHUB_SHA
if ($lab) {
  $receipt.purpose = 'bodeeguard-private-installer-rehearsal'
  $receipt.runUrl = "https://github.com/vexonastudios/bodee-guard/actions/runs/$env:GITHUB_RUN_ID"
}
$receipt.runAttempt = [int]$env:GITHUB_RUN_ATTEMPT
$receipt.limitations = @('Disposable Windows Server VM without consumer UAC. Desktop Windows, physical hardware, pairing, reboot and automatic updates require separate tests.')
$root = Join-Path $env:ProgramFiles 'BodeeGuard Cloud Child'
$state = $root + '.InstallState'
try {
  if ((Test-Path $root) -or (Get-Service BodeeGuardCloudGuardian -ErrorAction SilentlyContinue)) { throw 'Fresh VM already contains BodeeGuard' }
  $file = Join-Path $env:RUNNER_TEMP ("BodeeGuard-Cloud-Child-Setup-" + $env:BG_VERSION + '.exe')
  if ($lab) {
    $folder = Join-Path $env:RUNNER_TEMP 'private-candidate'
    $candidate = Get-Content -LiteralPath (Join-Path $folder 'PRIVATE-VALIDATION-receipt.json') -Raw | ConvertFrom-Json
    if ($candidate.purpose -ne 'bodeeguard-private-validation' -or $candidate.sourceCommit -ne $env:GITHUB_SHA -or
        $candidate.fileName -notmatch '^BodeeGuard-PRIVATE-VALIDATION-[0-9.]+-[a-f0-9]{8}\.exe$' -or
        $candidate.sha256 -ne $receipt.sha256 -or $candidate.version -ne $receipt.version) { throw 'Wrong private candidate' }
    Copy-Item -LiteralPath (Join-Path $folder $candidate.fileName) -Destination $file
  } else {
    $url = ('https://bodeeguard-cloud-assets.james-7f8.workers.dev/v1/updates/' + $env:BG_CHANNEL + '/') + [IO.Path]::GetFileName($file)
    Invoke-WebRequest -UseBasicParsing -Uri $url -UserAgent 'BodeeGuard-ReleaseVerifier/1.0' -OutFile $file -TimeoutSec 180
  }
  if ((Get-Item $file).Length -ne $receipt.size -or (Get-FileHash $file -Algorithm SHA256).Hash.ToLowerInvariant() -ne $receipt.sha256) { throw 'Downloaded installer differs from exact build receipt' }
  Write-Host 'Verified exact installer bytes.'

  # Keep the intentional failure and other synthetic setup events off the live support service.
  Add-Content -LiteralPath "$env:SystemRoot\System32\drivers\etc\hosts" -Value "`r`n127.0.0.1 guard-api.bodeebooks.com" -Encoding Ascii
  # Do not patch product files, authentication, service or installation checks.
  $testUser = if ($env:BG_PROFILE -eq 'spaced-profile-2025') { 'BG Learner' } else { 'bgaccept' }
  $testPassword = 'Bg!' + [Guid]::NewGuid().ToString('N') + 'a7'
  Write-Host "::add-mask::$testPassword"
  New-LocalUser -Name $testUser -Password (ConvertTo-SecureString $testPassword -AsPlainText -Force) -AccountNeverExpires | Out-Null
  Add-LocalGroupMember -SID 'S-1-5-32-545' -Member $testUser
  if (@(Get-LocalGroupMember -SID 'S-1-5-32-544' | Where-Object Name -EQ "$env:COMPUTERNAME\$testUser").Count -ne 0) { throw 'Test desktop must not be administrator' }
  if (!$secondary) {
    Add-LocalGroupMember -SID 'S-1-5-32-555' -Member $testUser
    # Keep external RDP blocked: only this VM's loopback client is used.
    Get-NetFirewallRule -DisplayGroup 'Remote Desktop' -ErrorAction SilentlyContinue | Disable-NetFirewallRule
    Set-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server' fDenyTSConnections 0
    New-NetFirewallRule -DisplayName 'BodeeGuard acceptance loopback only' -Direction Inbound -Action Allow -Protocol TCP -LocalPort 3389 -LocalAddress 127.0.0.0/8 -RemoteAddress 127.0.0.0/8 | Out-Null
    Start-Service TermService
    Get-NetTCPConnection -LocalPort 3389 -State Listen | Select-Object LocalAddress,LocalPort | ConvertTo-Json | Set-Content (Join-Path $out 'rdp-listener.json')
  }
  Add-Type -AssemblyName System.Windows.Forms
  Add-Type -ReferencedAssemblies System.Windows.Forms -TypeDefinition @"
using System;
using System.Windows.Forms;
using System.Runtime.InteropServices;
public static class BgWindow {
 [DllImport("user32.dll")] public static extern bool SetCursorPos(int x,int y);
 [DllImport("user32.dll")] public static extern void mouse_event(uint flags,uint x,uint y,uint data,IntPtr extra);
 public static void Click(int x,int y){SetCursorPos(x,y);mouse_event(2,0,0,0,IntPtr.Zero);mouse_event(4,0,0,0,IntPtr.Zero);}
 public delegate bool EnumProc(IntPtr h, IntPtr l);
 [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb,IntPtr l);
 [DllImport("user32.dll")] static extern bool EnumChildWindows(IntPtr parent,EnumProc cb,IntPtr l);
 [DllImport("user32.dll",CharSet=CharSet.Unicode)] static extern int GetClassName(IntPtr h,System.Text.StringBuilder s,int n);
 [DllImport("user32.dll",CharSet=CharSet.Unicode)] static extern IntPtr SendMessageTimeout(IntPtr h,uint msg,IntPtr count,System.Text.StringBuilder s,uint flags,uint ms,out IntPtr result);
 public static string SetupError(int pid, out IntPtr dialog) {
   // Read only static labels from this setup process's visible modal dialog.
   // Windows UI Automation can omit NSIS static controls.
   var message = new System.Text.StringBuilder();
   IntPtr match=IntPtr.Zero;
   EnumWindows((h,l)=>{
     uint owner; GetWindowThreadProcessId(h,out owner);
     if(owner!=pid || !IsWindowVisible(h)) return true;
     var body = new System.Text.StringBuilder();
     EnumChildWindows(h,(child,unused)=>{
       var kind=new System.Text.StringBuilder(64); GetClassName(child,kind,kind.Capacity);
       if(kind.ToString()=="Static" && IsWindowVisible(child)) {
         var text=new System.Text.StringBuilder(4096); IntPtr read;
         SendMessageTimeout(child,13,(IntPtr)text.Capacity,text,2,1000,out read);
         body.AppendLine(text.ToString());
       }
       return true;
     },IntPtr.Zero);
     if(body.ToString().Contains("Setup stopped while")){match=h;message.Append(body);return false;}
     return true;
   },IntPtr.Zero);
   dialog=match;
   return message.ToString();
 }
 [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h,out uint p);
 [DllImport("user32.dll")] public static extern IntPtr GetDlgItem(IntPtr h,int id);
 [DllImport("user32.dll")] public static extern bool IsWindowEnabled(IntPtr h);
 [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
 [DllImport("user32.dll",CharSet=CharSet.Unicode)] public static extern int GetWindowText(IntPtr h,System.Text.StringBuilder s,int n);
 [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h,uint m,IntPtr w,IntPtr l);
 public static string Text(IntPtr h) {var s=new System.Text.StringBuilder(512);GetWindowText(h,s,512);return s.ToString();}
 public static IntPtr SetupWindow(int pid) { IntPtr found=IntPtr.Zero; EnumWindows((h,l)=>{uint p;GetWindowThreadProcessId(h,out p);if(p==pid&&Text(h).Trim()=="BodeeGuard Setup")found=h;return true;},IntPtr.Zero);return found; }
}
"@
  Add-Type -AssemblyName UIAutomationClient
  Add-Type -AssemblyName UIAutomationTypes
  if ($secondary) {
    # Server 2025 uses a separate standard-user profile on the interactive VM desktop.
    $account = New-Object System.Management.Automation.PSCredential("$env:COMPUTERNAME\$testUser", (ConvertTo-SecureString $testPassword -AsPlainText -Force))
    $desktopSession = (Get-Process -Id $PID).SessionId
    $probe = Start-Process -FilePath "$env:SystemRoot\System32\whoami.exe" -Credential $account -LoadUserProfile -WorkingDirectory $env:SystemRoot -WindowStyle Hidden -Wait -PassThru
    if ($probe.ExitCode -ne 0) { throw 'Could not prepare standard Windows profile' }
  } else {
    # Use Windows' supported RDP client, with a disposable loopback credential.
    & cmdkey /generic:TERMSRV/127.0.0.2 "/user:$env:COMPUTERNAME\$testUser" "/pass:$testPassword" | Out-Null
    $rdpProcess=Start-Process -FilePath "$env:SystemRoot\System32\mstsc.exe" -ArgumentList @('/v:127.0.0.2','/w:1280','/h:800') -WindowStyle Hidden -PassThru
    $desktopSession=$null
    $deadline=(Get-Date).AddSeconds(90)
    do {
      [Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 500
      $rdpControls=[Windows.Automation.AutomationElement]::RootElement.FindAll([Windows.Automation.TreeScope]::Descendants,(New-Object Windows.Automation.PropertyCondition([Windows.Automation.AutomationElement]::ProcessIdProperty,[int]$rdpProcess.Id)))
      $rdpConsent=@($rdpControls | Where-Object { $_.Current.Name -eq 'I understand and allow RDP files to open on this device for my account' })
      if ($rdpConsent.Count -eq 1) {
        $toggle=$rdpConsent[0].GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern)
        if ($toggle.Current.ToggleState -eq [Windows.Automation.ToggleState]::Off) { $toggle.Toggle() }
        $okay=@($rdpControls | Where-Object { $_.Current.Name -eq 'OK' -and $_.Current.IsEnabled })
        if ($okay.Count -eq 1) { $point=$okay[0].GetClickablePoint(); [BgWindow]::Click([int]$point.X,[int]$point.Y); Write-Host 'Accepted first-use RDP prompt inside disposable VM.' }
      }
      # Trust only this disposable VM's self-signed RDP certificate, reached on
      # 127.0.0.2. No trust store or product certificate policy is changed.
      $rdpIds=@(Get-Process mstsc -ErrorAction SilentlyContinue | ForEach-Object Id)
      $desktopControls=[Windows.Automation.AutomationElement]::RootElement.FindAll([Windows.Automation.TreeScope]::Descendants,[Windows.Automation.Condition]::TrueCondition)
      $certificateControls=@($desktopControls | Where-Object { $_.Current.ProcessId -in $rdpIds })
      $names=@($certificateControls | ForEach-Object { $_.Current.Name })
      if ($names -contains 'Do you want to connect despite these certificate errors?' -and $names -contains $env:COMPUTERNAME) {
        $yes=@($certificateControls | Where-Object { $_.Current.Name -eq 'Yes' -and $_.Current.IsEnabled })
        if ($yes.Count -eq 1) { $point=$yes[0].GetClickablePoint();[BgWindow]::Click([int]$point.X,[int]$point.Y);Write-Host 'Confirmed this disposable VM certificate on loopback.' }
      }
      foreach ($explorer in @(Get-CimInstance Win32_Process -Filter "Name='explorer.exe'")) {
        $owner=Invoke-CimMethod -InputObject $explorer -MethodName GetOwner
        if ($owner.User -eq $testUser) { $desktopSession=[int]$explorer.SessionId; break }
      }
    } until ($null -ne $desktopSession -or (Get-Date) -gt $deadline)
    if ($null -eq $desktopSession) {
      Get-Process mstsc,CredentialUIBroker -ErrorAction SilentlyContinue | Select-Object Id,MainWindowTitle | ConvertTo-Json | Set-Content (Join-Path $out 'rdp-client.json')
        [Windows.Automation.AutomationElement]::RootElement.FindAll([Windows.Automation.TreeScope]::Descendants,[Windows.Automation.Condition]::TrueCondition) | ForEach-Object { $_.Current.Name } | Select-Object -First 140 | Set-Content (Join-Path $out 'rdp-dialog.txt')
      & query user 2>&1 | Out-File (Join-Path $out 'desktop-sessions.txt')
      foreach ($log in @('Microsoft-Windows-TerminalServices-LocalSessionManager/Operational','Microsoft-Windows-TerminalServices-RemoteConnectionManager/Operational','Microsoft-Windows-RemoteDesktopServices-RdpCoreTS/Operational')) {
        Get-WinEvent -FilterHashtable @{LogName=$log;StartTime=(Get-Date).AddMinutes(-3)} -MaxEvents 12 -ErrorAction SilentlyContinue | Select-Object Id,Message | ConvertTo-Json -Depth 4 | Out-File (Join-Path $out (($log -replace '[^a-zA-Z0-9]','-') + '.json'))
      }
      & secedit /export /cfg (Join-Path $env:RUNNER_TEMP 'rights.inf') /areas USER_RIGHTS | Out-Null
      Select-String -Path (Join-Path $env:RUNNER_TEMP 'rights.inf') -Pattern 'RemoteInteractiveLogonRight' | ForEach-Object Line | Set-Content (Join-Path $out 'remote-logon-rights.txt')
      throw 'Could not establish standard-user desktop in disposable VM'
    }
    & cmdkey /delete:TERMSRV/127.0.0.2 | Out-Null
  }
  $profile = (Get-CimInstance Win32_UserProfile -Filter "SID='$((Get-LocalUser -Name $testUser).SID.Value)'").LocalPath
  if (!$profile -or ($env:BG_PROFILE -eq 'spaced-profile-2025' -and $profile -notmatch ' ')) { throw 'Unexpected standard-user profile path' }
  $receipt.profileHasSpace = $profile.Contains(' ')
  if (!$secondary) {
    $launchAction=New-ScheduledTaskAction -Execute (Join-Path $root 'BodeeGuard Cloud Child.exe')
    $launchPrincipal=New-ScheduledTaskPrincipal -UserId "$env:COMPUTERNAME\$testUser" -LogonType Interactive -RunLevel Limited
    Register-ScheduledTask -TaskName 'BodeeGuardAcceptanceOpenApp' -Action $launchAction -Principal $launchPrincipal -Force | Out-Null
  }
  Write-Host 'Standard-user desktop ready; beginning actual setup wizard.'

  # Check only BodeeGuard-created records on this disposable machine.
  # A launch as the installing admin can hide an owner mismatch with SYSTEM.
  function Assert-BodeeGuardMachineRecord([string]$Path) {
    $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
    $sid = [System.Security.Principal.SecurityIdentifier]
    $trusted = @('S-1-5-18','S-1-5-32-544')
    if (!$acl.AreAccessRulesProtected -or $acl.GetOwner($sid).Value -notin $trusted) {
      throw 'Setup record has an unexpected owner or inherited permissions'
    }
    $full = [System.Security.AccessControl.FileSystemRights]::FullControl
    $grants = @($acl.GetAccessRules($true,$true,$sid))
    foreach ($principal in $trusted) {
      $matchesForPrincipal = @($grants | Where-Object {
        $_.IdentityReference.Value -eq $principal -and $_.AccessControlType -eq 'Allow' -and $_.FileSystemRights -eq $full
      })
      if ($matchesForPrincipal.Count -ne 1) { throw 'Missing setup record access for Windows or Administrators' }
    }
    if ($grants.Count -ne 2) { throw 'Unexpected access to a private setup record' }
  }

  $script:previousSetupReport = $null
  function Invoke-Installer([string]$stage) {
    # GUI installer; /S is reserved for authentic signed automatic-update tickets.
    $script:stageName = $stage
    $script:stageStart = Get-Date
    Write-Host "Starting $stage"
    $proc=Start-Process -FilePath $file -PassThru -WindowStyle Hidden
    $watch=[Diagnostics.Stopwatch]::StartNew()
    $clicked=@()
    $readyButton=''
    $opened=$false
    $expectFailure = $stage -eq 'blocked-startup'
    $sawFailure = $false
    $dialogWatch = 0
    $referencePath = Join-Path $state 'diagnostic-reference.json'
    while (!$proc.HasExited -and $watch.Elapsed.TotalSeconds -lt 240) {
      # The blocked scenario must never receive a manual launch.
      # Wait until the installer has activated its actual service and health phase.
      $activePath=Join-Path $state 'active.json'
      if (!$expectFailure -and !$opened -and (Test-Path $activePath)) {
        try { $pending=Get-Content $activePath -Raw | ConvertFrom-Json } catch { $pending=$null }
        $pendingService=Get-Service BodeeGuardCloudGuardian -ErrorAction SilentlyContinue
        if ($pending -and $pending.phase -eq 'health-pending' -and $pendingService -and $pendingService.Status -eq 'Running') {
          if ($secondary) {
            Start-Process -FilePath (Join-Path $root 'BodeeGuard Cloud Child.exe') -WorkingDirectory $root -Credential $account -LoadUserProfile -WindowStyle Hidden
          } else {
            Start-ScheduledTask -TaskName 'BodeeGuardAcceptanceOpenApp'
            Write-Host "$stage opened installed app in standard-user desktop."
          }
          $opened=$true
        }
      }
      if ($expectFailure -and !$sawFailure -and (Test-Path -LiteralPath $referencePath)) {
        $diagnostic = Get-Content -LiteralPath $referencePath -Raw | ConvertFrom-Json
        if ($diagnostic.code -ne 'setup_failed' -or $diagnostic.stage -ne 'installer-1244-launch-3' -or $diagnostic.version -ne $env:BG_VERSION) {
          throw "Unexpected failure detail: $($diagnostic.stage)"
        }
        $prefix = 'BG-' + $diagnostic.id.Replace('-','').Substring(0,12)
        Assert-BodeeGuardMachineRecord $referencePath
        $dialog=[IntPtr]::Zero
        $message=[BgWindow]::SetupError($proc.Id,[ref]$dialog)
        if ($message -and $dialog -ne [IntPtr]::Zero) {
          if ($message -notmatch "Support reference: $prefix" -or $message -notmatch 'Error code: 1244' -or $message -notmatch 'standard Windows account') { throw 'Setup did not show usable 1244 guidance and matching support reference' }
          $script:previousSetupReport = $diagnostic.id
          # Close only the verified MB_OK dialog. A Windows error dialog
          # need not expose the same control IDs as the NSIS wizard.
          if (![BgWindow]::PostMessage($dialog,0x0010,[IntPtr]::Zero,[IntPtr]::Zero)) { throw 'Could not close verified setup error' }
          $sawFailure = $true
          Write-Host 'Verified visible 1244 account guidance and matching support reference.'
        } elseif (++$dialogWatch -gt 24) { throw 'Expected 1244 dialog was missing' }
      }
      $window=[BgWindow]::SetupWindow($proc.Id)
      if ($window -ne [IntPtr]::Zero) {
        if ($sawFailure -and [BgWindow]::IsWindowEnabled($window)) {
          [BgWindow]::PostMessage($window,0x0010,[IntPtr]::Zero,[IntPtr]::Zero) | Out-Null
        }
        $next=[BgWindow]::GetDlgItem($window,1)
        if ($next -ne [IntPtr]::Zero -and [BgWindow]::IsWindowEnabled($next)) {
          $text=[BgWindow]::Text($next)
          # Wait for a stable wizard page before pressing its button once.
          if ($text -ne $readyButton) { $readyButton = $text }
          elseif ($text -match '(?i)next|install|finish|close' -and $text -notin $clicked) {
            Write-Host "$stage wizard action $text after $([int]$watch.Elapsed.TotalSeconds)s"
            $clicked+=$text
            [BgWindow]::PostMessage($window,0x111,[IntPtr]1,$next) | Out-Null
          }
        }
      }
      Start-Sleep -Milliseconds 600
      $proc.Refresh()
    }
    if (!$proc.HasExited) { throw "$stage installer timed out; no acceptance recorded" }
    $proc.WaitForExit()
    if ($expectFailure) {
      if (!$sawFailure -or $proc.ExitCode -ne 1244 -or (Test-Path (Join-Path $state 'active.json')) -or
          (Get-Service BodeeGuardCloudGuardian -ErrorAction SilentlyContinue) -or
          (Test-Path (Join-Path $root 'BodeeGuard Cloud Child.exe')) -or
          @(Get-ChildItem -LiteralPath $state -Filter committed.json -Recurse).Count) { throw 'Blocked startup did not roll back cleanly' }
      $receipt.checks+=@{name=$stage;status='passed';installerExitCode=$proc.ExitCode;errorCode=1244;matchingReference=$true;accountGuidance=$true;rollback='verified'}
      Write-Host 'Blocked startup rolled back cleanly. Testing a second installation using the same file.'
      return
    }
    if ($proc.ExitCode -ne 0) { throw "$stage installer exited $($proc.ExitCode)" }
    $service=Get-Service BodeeGuardCloudGuardian
    if ($service.Status -ne 'Running') { throw "$stage service not running" }
    if (Test-Path (Join-Path $state 'active.json')) { throw "$stage left unfinished install transaction" }
    $commits=@(Get-ChildItem -LiteralPath $state -Filter committed.json -Recurse | Sort-Object LastWriteTimeUtc -Descending)
    if (!$commits.Count) { throw "$stage no committed install receipt" }
    $journal=Get-Content $commits[0].FullName -Raw | ConvertFrom-Json
    $healthFile=Join-Path $commits[0].DirectoryName 'health.json'
    if (!(Test-Path $healthFile)) { throw "$stage no real application-health confirmation" }
    $health=Get-Content $healthFile -Raw | ConvertFrom-Json
    if ($health.challenge -ne $journal.healthId -or $health.manifestHash -ne $journal.candidateHash) { throw "$stage mismatched app health" }
    $app=Get-Process -Id $health.processId
    if ($app.Path -ne (Join-Path $root 'BodeeGuard Cloud Child.exe') -or $app.SessionId -ne $desktopSession) { throw "$stage wrong app/session" }
    $running = Get-CimInstance Win32_Process -Filter "ProcessId=$($app.Id)"
    if (!$opened -or (Invoke-CimMethod -InputObject $running -MethodName GetOwnerSid).Sid -ne (Get-LocalUser -Name $testUser).SID.Value) {
      throw "$stage incorrect Windows user"
    }
    $windowsProductVersion=(Get-Item $app.Path).VersionInfo.ProductVersion
    if ($windowsProductVersion -ne $env:BG_VERSION -and $windowsProductVersion -ne ($env:BG_VERSION + '.0')) { throw "$stage wrong installed version: $windowsProductVersion" }
    $referencePath = Join-Path $state 'diagnostic-reference.json'
    foreach ($record in @($commits[0].FullName, $healthFile, $referencePath, (Join-Path $state 'install.lock'))) {
      Assert-BodeeGuardMachineRecord $record
    }
    $diagnostic = Get-Content -LiteralPath $referencePath -Raw | ConvertFrom-Json
    if ($diagnostic.code -ne 'setup_completed' -or $diagnostic.stage -ne 'installer-0' -or
        $diagnostic.version -ne $env:BG_VERSION -or $diagnostic.id -notmatch '^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$' -or
        $diagnostic.id -eq $script:previousSetupReport) { throw "$stage missing or stale setup diagnostic" }
    $script:previousSetupReport = $diagnostic.id
    Write-Host "$stage verified private machine records and a new setup diagnostic."
    $installedVersion=$env:BG_VERSION
    $entry=@{name=$stage;status='passed';installerExitCode=$proc.ExitCode;service='Running';applicationHealth='confirmed';standardUser=$true;launchMode='standard-user-start-menu';privateSetupRecords='verified';freshSetupDiagnostic=$true;installedVersion=$installedVersion;windowsProductVersion=$windowsProductVersion;buttons=$clicked;transactionId=$journal.id}
    if ($secondary) { $entry.launchMode = 'standard-user-secondary-logon' }
    $entry.verifiedUser = $true
    $entry.seconds = [Math]::Round($watch.Elapsed.TotalSeconds,1)
    $receipt.checks+=$entry
    Write-Host "$stage installer committed and real app confirmed UI/storage/recovery health."
  }
  if ($recovery) { Invoke-Installer 'blocked-startup' }
  Invoke-Installer 'fresh-install'
  # This synthetic marker is not a child file; it verifies repair preserves
  # the standard user's profile. Never pair this disposable user to a family.
  $profileName=if ($env:BG_CHANNEL -eq 'test') { 'BodeeGuard-Cloud-Child-Validation' } else { 'BodeeGuard-Cloud-Child' }
  $marker=Join-Path $profile ("AppData\Roaming\" + $profileName + '\Acceptance\synthetic-draft.txt')
  New-Item -ItemType Directory -Path (Split-Path $marker) -Force | Out-Null
  Set-Content -LiteralPath $marker -Value 'synthetic acceptance work; preserve during repair'
  $markerHash=(Get-FileHash $marker).Hash
  # No enrolled/locked child exists. Stop only this disposable app before repair.
  # An intermittent installer crash on Server 2025 survived single-pass testing.
  # Require every pass to succeed. Do not retry failures.
  $repairs = if ($secondary) { 5 } else { 1 }
  for ($attempt=1; $attempt -le $repairs; $attempt++) {
    $closing = @(Get-Process -Name 'BodeeGuard Cloud Child' -ErrorAction SilentlyContinue)
    $closing | Stop-Process -Force
    foreach ($app in $closing) { if (!$app.WaitForExit(15000)) { throw 'Test app did not exit before repair' } }
    Invoke-Installer 'same-version-repair'
    if ((Get-FileHash $marker).Hash -ne $markerHash) { throw 'Repair changed synthetic saved work' }
  }
  $receipt.checks+=@{name='repair-preserves-synthetic-work';status='passed'}
  $receipt.status='passed'
} catch {
  $receipt.error=$_.Exception.Message
  Write-Host ('Acceptance failed: ' + $_.Exception.Message)
  # Retain only bounded crash fields. Never upload a memory dump, raw event,
  # account, command line or path from the test desktop.
  if (Get-Variable stageStart -Scope Script -ErrorAction SilentlyContinue) {
    $receipt.failedStage = $script:stageName
    Start-Sleep -Seconds 3
    $events = Get-WinEvent -FilterHashtable @{ LogName='Application'; Id=1000; StartTime=$script:stageStart } -MaxEvents 12 -ErrorAction SilentlyContinue
    foreach ($event in $events) {
      $fields = @{}
      foreach ($field in ([xml]$event.ToXml()).Event.EventData.Data) {
        if ($field.Name -in @('AppName','ModuleName','ModuleVersion','ExceptionCode','FaultingOffset') -and
            $field.InnerText -match '^[a-zA-Z0-9 ._-]{1,120}$') { $fields[$field.Name]=$field.InnerText }
      }
      if ($fields.AppName -like 'BodeeGuard*.exe') {
        $receipt.crash = $fields
        Write-Host ('Windows crash summary ' + ($fields | ConvertTo-Json -Compress))
        break
      }
    }
  }
  throw
} finally {
  $receipt.checkedAt=(Get-Date).ToUniversalTime().ToString('o')
  # Preserve only machine-install diagnostics. No accounts, secrets or pairing codes.
  Get-Process | Where-Object { $_.ProcessName -like 'BodeeGuard*' } | Select-Object Id,ProcessName,SessionId,MainWindowTitle | ConvertTo-Json | Set-Content (Join-Path $out 'test-processes.json')
  if (Test-Path $state) {
    foreach ($name in @('startup.json','active.json','diagnostic-reference.json')) {
      $source=Join-Path $state $name
      if (Test-Path $source) { Copy-Item -LiteralPath $source -Destination (Join-Path $out $name) }
    }
  }
  $receipt | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $out 'acceptance.json') -Encoding UTF8
}
