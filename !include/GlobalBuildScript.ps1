#######################
## General Variables ##
#######################
$BuildScriptPath = $PSScriptRoot # The folder path the script was launched from
$ProgressPreference = 'SilentlyContinue'  # This speeds up the download of the installer files
$LogTimeStamp = Get-Date -Format o | foreach {$_ -replace ":", "."}
$packagePath = New-Item -Path "$env:USERPROFILE\Desktop" -Name "Package" -ItemType "directory" -Force  # create a Package folder on the Desktop
$LogPath = New-Item -Path $packagePath -Name "Log" -ItemType "directory" -Force  #  create a Log folder in the Package folder
$LogFile = "$LogPath\log-$LogTimeStamp.log"  # Set path of log file
$NewLine = "`r`n"  #  Adds a blank line to the Log file
$DownloadPath = New-Item -Path $packagePath -Name "Installer" -ItemType "directory" -Force # create an Installer directory in the Desktop Package folder

# Turbo Server sign-in for servers before and after 2.0 (Connect-TurboServer, Get-TurboHubRevisions).
. "$PSScriptRoot\HubAuth.ps1"


# WriteLog - writes string message parameter to log file and console.
Function WriteLog([String]$message) {
    Write-Host "$message"
    $timestamp = Get-Date -Format o | foreach {$_ -replace ":", "."}
    ("$timestamp $message").replace($NewLine,"") | Out-File -FilePath $LogFile -Append # Strip new lines from message then output to log
}

#####################
## Turbo Variables ##
#####################

# The path to XStudio.exe (Turbo Studio CLI)
$XStudio = $null

# Candidate root paths for XStudio.exe (ordered by preference)
$possibleXStudioPaths = @(
	"C:\Program Files (x86)\Turbo.net",
	"C:\Program Files (x86)\OpenText"
)

# Check explicit candidate paths for XStudio
foreach ($path in $possibleXStudioPaths) {
	if (Test-Path -Path $path) {
		$XStudio = Get-ChildItem -Path $path -Recurse -Filter "XStudio.exe" -File | Sort-Object FullName -Descending | Select-Object -First 1 -ExpandProperty FullName
		if ($XStudio) {
			break
		}
	}
}

if ($XStudio) {
    Write-Host "Found XStudio.exe at: $XStudio"
    $turboStudioVersion = (Get-Item $XStudio).VersionInfo.ProductVersion
    WriteLog "TurboStudioVersion=$turboStudioVersion"
} else {
    Write-Error "XStudio.exe was not found in expected locations.`nChecked:`n - $($possibleXStudioPaths -join "`n - ")"
}

# The path to turbo.exe (Turbo Client)
$Turbo = $null

# Candidate paths for turbo.exe (ordered by preference)
$possibleTurboPaths = @(
    Join-Path ${env:ProgramFiles(x86)}  'Turbo\Cmd\turbo.exe'    # All users Turbo Client installation
    Join-Path ${env:LOCALAPPDATA}       'Turbo\Cmd\turbo.exe'    # Per user Turbo Client installation
)

# Check explicit candidate paths for turbo.exe first
foreach ($path in $possibleTurboPaths) {
    if (Test-Path -LiteralPath $path) {
        $Turbo = $path
        break
    }
}

# Fallback: try resolving from PATH if not found in known locations
if (-not $Turbo) {
    if ((Get-Command 'turbo.exe') -and (Test-Path -LiteralPath (Get-Command 'turbo.exe').Source)) {
        $Turbo = $cmd.Path
    }
}

# Print path used / throw error if turbo.exe cannot be found
if ($Turbo) {
    Write-Host "Found turbo.exe at: $Turbo"
} else {
    Write-Error "turbo.exe was not found in expected locations or in PATH.`nChecked:`n - $($possibleTurboPaths -join "`n - ")"
}
$TurboCaptureDir = "$packagePath\TurboCapture"  # The folder that the Turbo capture will be saved to
$XapplPath = "$TurboCaptureDir\Capture.xappl"  #  Path to the captured XAPPL file
$SVM = "$TurboCaptureDir\build.svm"  # Path to the Turbo SVM build
$TurboLicense = "$BuildScriptPath\License.txt"  # Path to the Turbo Studio license file
$FinalXapplPath = "$TurboCaptureDir\FinalCapture.xappl"  #  XAPPL with any modifications applied

###############
## Functions ##
###############

# Stop-Build - the one place a build ends in failure. Logs the message, the FailureClass line
# (see CheckForError for the class contract) and the BuildResult line, then exits. Every helper
# that used to write those three lines itself calls this instead, so the lines cannot drift.
# -Result is "failed" for the version-check sites: the applab discover job keys a failed hosted
# check on that exact spelling and queues the app for the capture VM.
Function Stop-Build([string]$FailureClass, [string]$Message, [int]$ExitCode = 1, [string]$Result = 'Fail') {
    if ($Message) { WriteLog "Error: $Message" }
    if ($FailureClass) { WriteLog "FailureClass=$FailureClass" }
    WriteLog "BuildResult=$Result"
    Exit $ExitCode
}

# Get current Hub revisions of application
Function GetHubRevisions($HubOrg,$URL) {
    if (!$URL) {
        $URL = $PushURL
    }
    # Split the repo parts into owner and name values
    $repoOwner, $repoName = $HubOrg -split "[_/]", 2
    WriteLog "Getting the current $HubOrg version from $URL"
    
    # $APIKey is an API key (a server before 2.0) or client:<id>:<secret> (a registered OAuth
    # client of a 2.0 server); see HubAuth.ps1.
    # A 404 for the revisions means the repo has never been published: a brand-new app or
    # variant whose first build has to create it. That is the bootstrap case, not an error, so
    # return $null and let the caller decide. Only that request is mapped -- a failure to sign
    # in is a bad hub URL or credential and must still fail loudly. Any other status (401, 5xx,
    # network) is rethrown so real outages are never mistaken for a new repo.
    try {
        $response = Get-TurboHubRevisions -Server $URL -Credential $APIKey -Owner $repoOwner -Name $repoName
    } catch {
        # Not a 404 (that returns $null above): the hub is down, unreachable, or refused the
        # credential. Say so with a class, so the caller can tell an outage from an app bug;
        # before this the exception ended the script with no BuildResult line at all.
        Stop-Build hub-unreachable "could not read the $HubOrg revisions from $URL`: $($_.Exception.Message)" -Result failed
    }
    if ($null -eq $response) {
        WriteLog "Repo $HubOrg does not exist on $URL. Treating as a first build."
    }
    Return $response
}

# The hubs a version check also consults, besides the one it was given. The pipeline has
# two: applab (the staging hub captures push to) and turbo.net (the public hub releases go
# to). A capture is only worth running when the vendor version beats the highest version
# on EITHER hub: an app captured on applab but not yet published must not be captured
# again every night, and one published but missing from applab (cleaned up, or never
# staged there) must not be captured again from scratch. Each hub is an env pair with its
# own credential, TURBO_HUB_SERVER / TURBO_HUB_API_KEY and APPLAB_HUB_SERVER /
# APPLAB_HUB_API_KEY, which applab's App Captures sets on every check and capture step.
# The pair that is the primary (-URL / $PushURL) is skipped, so this is a no-op with one
# hub, and a pair whose URL is set but whose key is not is skipped with a note.
Function Get-OtherHubs($PrimaryURL) {
    $Primary = "$PrimaryURL".Trim().TrimEnd('/')
    $Others = @()
    foreach ($Pair in @(@('TURBO_HUB_SERVER', 'TURBO_HUB_API_KEY'), @('APPLAB_HUB_SERVER', 'APPLAB_HUB_API_KEY'))) {
        $HubURL = [Environment]::GetEnvironmentVariable($Pair[0])
        if ([string]::IsNullOrWhiteSpace($HubURL)) { continue }
        $HubURL = $HubURL.Trim().TrimEnd('/')
        if ($HubURL -ieq $Primary) { continue }
        $HubKey = [Environment]::GetEnvironmentVariable($Pair[1])
        if ([string]::IsNullOrWhiteSpace($HubKey)) {
            WriteLog "Not checking $HubURL for the current version: $($Pair[0]) is set but $($Pair[1]) is not"
            continue
        }
        $Others += @{ URL = $HubURL; Credential = $HubKey }
    }
    return ,$Others
}

# The highest version tag of $HubOrg on one hub, or 0.0 when the repo is not there.
# GetCurrentHubVersion's per-hub step. $Credential is that hub's key: GetHubRevisions
# reads $APIKey from the calling scope, so it is set here for the call.
# -IgnoreAliasTags skips single-part tags (eg a "2022" year alias pushed next to the real
# version). Such a tag sorts as 2022.0 and outranks every real version, so without the
# switch the version check skips every build once an alias has been published.
Function Get-HubVersionOn($HubOrg, $URL, $Credential, [switch]$IgnoreAliasTags) {
    $APIKey = $Credential
    $response = GetHubRevisions $HubOrg $URL

    # Repo not on the hub yet (first build): report 0.0 rather than an empty string.
    # Compare-Versions treats null/""/".0" as "failed to read the hub" and aborts the
    # build, which is right for a lookup failure but wrong here -- nothing is published,
    # so any real web version is newer and the build should proceed. 0.0 casts to
    # a version and loses that comparison to every real version, so the existing
    # comparison logic handles this case unchanged.
    if ($null -eq $response) {
        WriteLog "Current $HubOrg version on ${URL}: 0.0 (nothing published there yet)"
        Return '0.0'
    }

    $Tags = $response.tags
    if ($IgnoreAliasTags) {
        $Tags = $Tags | Where-Object { $_ -match '\.' }
        # Only alias tags published (no dotted version yet) - build rather than abort
        if (-not $Tags) {
            WriteLog "Current $HubOrg version on ${URL}: 0.0 (no version tags, only aliases)"
            Return '0.0'
        }
    }

    # Pick the highest tag with Compare-VersionStrings rather than sorting on a
    # [System.Version] cast. The cast only takes 2-4 parts, so a 5-part tag such as
    # Adobe's 6.11.0.478.6 failed to convert, sorted to the bottom, and an older 4-part
    # tag was reported as the latest. Tags that are not dotted numbers (eg "latest") are
    # skipped, as the cast also dropped them to the bottom. If no tag is a dotted number,
    # keep the old result (the first tag) so behaviour for such repos is unchanged.
    $LatestHubVer = $null
    foreach ($Tag in $Tags) {
        if ($null -eq (Compare-VersionStrings $Tag $Tag)) { continue }
        if ($null -eq $LatestHubVer -or (Compare-VersionStrings $Tag $LatestHubVer) -gt 0) {
            $LatestHubVer = "$Tag".Trim()
        }
    }
    if ($null -eq $LatestHubVer) {
        $LatestHubVer = $Tags | Select-Object -First 1
    }
    $LatestHubVer = RemoveTrailingZeros $LatestHubVer
    WriteLog "Current $HubOrg version on ${URL}: $LatestHubVer"
    return $LatestHubVer
}

# Get Current Hub Version of application: the highest version on the hub given (or
# $PushURL) and on every other hub Get-OtherHubs finds. One "HubVersion=" line at the
# end, as before, for the callers and logs that read it.
Function GetCurrentHubVersion($HubOrg,$URL,[switch]$IgnoreAliasTags) {
    if (!$URL) {
        $URL = $PushURL
    }
    $Best = Get-HubVersionOn $HubOrg $URL $APIKey -IgnoreAliasTags:$IgnoreAliasTags
    foreach ($Hub in (Get-OtherHubs $URL)) {
        $Other = Get-HubVersionOn $HubOrg $Hub.URL $Hub.Credential -IgnoreAliasTags:$IgnoreAliasTags
        $Cmp = Compare-VersionStrings $Other $Best
        # Take the other hub's version when it is higher, or when it is a dotted version
        # and the best so far is not one (a repo whose only tag is an alias such as
        # "latest", which the no-switch path returns as-is).
        if (($null -ne $Cmp -and $Cmp -gt 0) -or
            ($null -eq $Cmp -and $null -ne (Compare-VersionStrings $Other $Other) -and
             $null -eq (Compare-VersionStrings $Best $Best))) {
            $Best = $Other
        }
    }
    WriteLog "HubVersion=$Best"
    return $Best
}

# Get the current Hub hash of the application
Function GetCurrentHubHash($HubOrg,$URL) {
    $response = GetHubRevisions $HubOrg $URL

    # No repo on the hub means no image and so no hash. Return $null explicitly rather
    # than indexing into a null response.
    if ($null -eq $response) {
        Return $null
    }

    # Get the first imageID from the repo (this is the hash)
    if ($response.imageid.count -gt 1) {
        $imageID = $response.imageID[0]
        }
    else {
        $imageID = $response.imageID
    }

    Return $imageID
}

Function CheckHubVersion() {
    If ([string]::IsNullOrWhiteSpace($PushURL)) {
         WriteLog "No PushURL parameter. Proceeding to download installer."
    } else {
         $VersionScriptPath = Join-Path -Path $scriptPath -ChildPath "VersionCheck.ps1"  #Get the path to the VersionCheck.ps1
         If (Test-Path -Path $VersionScriptPath) {
             . $VersionScriptPath  # Include the script that compares the Hub version to the latest web version
             WriteLog "VersionCheck script found.  Comparing Hub version to Web version."
             # A throw inside the check (a vendor page returning 503, a hub call failing in a way
             # GetHubRevisions does not catch, a parse error in the app's VersionCheck.ps1) ended
             # the script with no BuildResult line, which the applab pipeline could only read as
             # no-build-result. Stop-Build's Exit is not an exception, so the Skipped / failed
             # exits inside the check pass through this untouched.
             try {
                 RunVersionCheck
             } catch {
                 Stop-Build version-check "version check threw: $($_.Exception.Message)" -Result failed
             }
         } else {
             WriteLog "No VersionCheck script. Proceeding to download installer."
         }
     }
}


# Download latest installer
Function DownloadInstaller($DownloadLink,$DownloadPath, $InstallerName) {
    # Download installer if it does not already exist
    if (Test-Path -Path $DownloadPath\$InstallerName -PathType Leaf) {
        WriteLog "File already downloaded: $DownloadPath\$InstallerName"
    } else {
        $target = "$DownloadPath\$InstallerName"
        WriteLog "Downloading latest installer to $target"
        WriteLog "DownloadUrl=$DownloadLink"
        # Bounded and visible. `wget` here is PowerShell's alias for Invoke-WebRequest, which
        # has no overall timeout: a vendor server that stalls mid-file held the job until the
        # Actions timeout with nothing in the log. The download runs in a job while this loop
        # logs the bytes on disk every 30 s and gives up at the deadline (60 min, or
        # DOWNLOAD_TIMEOUT_MINUTES), removing the partial file so a re-run starts clean.
        $timeoutMinutes = 60.0
        if ($env:DOWNLOAD_TIMEOUT_MINUTES -match '^\d+(\.\d+)?$') { $timeoutMinutes = [double]$env:DOWNLOAD_TIMEOUT_MINUTES }
        $job = Start-Job -ScriptBlock {
            param($Uri, $OutFile)
            $ProgressPreference = 'SilentlyContinue'
            Invoke-WebRequest -Uri $Uri -OutFile $OutFile -UseBasicParsing
        } -ArgumentList $DownloadLink, $target
        $started  = Get-Date
        $deadline = $started.AddMinutes($timeoutMinutes)
        $lastReport = $started
        $lastSize = -1
        while ($job.State -eq 'Running' -and (Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 2
            if (((Get-Date) - $lastReport).TotalSeconds -ge 30) {
                $lastReport = Get-Date
                $size = 0
                if (Test-Path $target) { $size = (Get-Item $target).Length }
                $elapsed = [math]::Round(((Get-Date) - $started).TotalMinutes, 1)
                $stalled = if ($size -eq $lastSize) { ' (no new bytes in the last 30 s)' } else { '' }
                WriteLog ("Downloading: {0:N1} MB after {1} min{2}" -f ($size / 1MB), $elapsed, $stalled)
                $lastSize = $size
            }
        }
        if ($job.State -eq 'Running') {
            Stop-Job $job; Remove-Job $job -Force
            Remove-Item $target -Force -ErrorAction SilentlyContinue
            Stop-Build download-timeout "Download of $DownloadLink did not finish in $timeoutMinutes minutes"
        }
        $jobOutput = @(Receive-Job $job 2>&1)
        $jobFailed = ($job.State -eq 'Failed')
        $jobError  = ($jobOutput | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | Select-Object -First 1)
        Remove-Job $job -Force
        $size = 0
        if (Test-Path $target) { $size = (Get-Item $target).Length }
        if ($jobFailed -or $jobError -or $size -eq 0) {
            Remove-Item $target -Force -ErrorAction SilentlyContinue
            $why = if ($jobError) { "$($jobError.Exception.Message)" } elseif ($jobFailed) { 'the download job failed' } else { 'the server sent an empty file' }
            Stop-Build download-failed "Download of $DownloadLink failed: $why"
        }
        WriteLog ("Downloaded {0:N1} MB in {1} min" -f ($size / 1MB), [math]::Round(((Get-Date) - $started).TotalMinutes, 1))
        $hash = (Get-FileHash $target -Algorithm SHA256).Hash
        WriteLog "DownloadHash=sha256:$($hash.ToLower())"
    }
    Return "$DownloadPath\$InstallerName"
}

# Check if any given process name is running
Function CheckRunningProcess($processName) {
    # Check if the process is running
    if (Get-Process -ProcessName $processName -ErrorAction SilentlyContinue) {
        WriteLog "$processName is running."
        Return 1
    } else {
        WriteLog "$processName is not running."
        Return 0
    }
}

# Start Turbo Capture
Function StartTurboCapture() {
    WriteLog "Starting Turbo Capture."
    $ProcessExitCode = RunProcess "cmd.exe" "/C `"$XStudio`" /capture start /destination $TurboCaptureDir" $False
    # `xstudio /capture query` exits 0 once the capture is fully initialized. Poll it
    # every 3 s for up to 2 min rather than sleeping a fixed 10 s and then trying five
    # times 2 s apart: a capture that is ready in 4 s no longer waits 10, and one that
    # needs 40 s on a slow VM is no longer failed at 20.
    WriteLog "Waiting for Turbo Capture to initialize..."
    $started  = Get-Date
    $deadline = $started.AddSeconds(120)
    $captureStarted = 1  # non-zero until the query says ready
    $attempts = 0
    Do {
        Start-Sleep -Seconds 3
        $attempts++
        $captureStarted = RunProcess "cmd.exe" "/C `"$XStudio`" /capture query" $True
    } While ($captureStarted -ne 0 -and (Get-Date) -lt $deadline)

    if ($captureStarted -ne 0) {
        Stop-Build capture-init "Turbo Capture did not initialize within 120 s ($attempts queries)"
    }
    WriteLog ("Turbo Capture initialized after {0} s" -f [int]((Get-Date) - $started).TotalSeconds)

}

# Compare two dotted version strings of any length. [System.Version] only accepts 2-4
# parts, so it throws on a 5-part version such as Adobe Creative Cloud's 6.11.0.478.6.
# Parts are compared as integers, and a missing part counts as 0 (6.11 equals 6.11.0).
# Returns -1 if Version1 is lower, 0 if equal, 1 if higher, or $null if either value is
# not a dotted number (eg "latest" or "1.2-beta").
function Compare-VersionStrings($Version1, $Version2) {
    $Pattern = '^\d+(\.\d+)*$'
    $V1 = "$Version1".Trim()
    $V2 = "$Version2".Trim()
    if ($V1 -notmatch $Pattern -or $V2 -notmatch $Pattern) {
        return $null
    }

    $Parts1 = $V1 -split '\.'
    $Parts2 = $V2 -split '\.'
    $Count = [Math]::Max($Parts1.Count, $Parts2.Count)
    for ($i = 0; $i -lt $Count; $i++) {
        # [decimal] rather than [int] so long build numbers (eg 20261119) cannot overflow.
        $Part1 = if ($i -lt $Parts1.Count) { [decimal]$Parts1[$i] } else { [decimal]0 }
        $Part2 = if ($i -lt $Parts2.Count) { [decimal]$Parts2[$i] } else { [decimal]0 }
        if ($Part1 -lt $Part2) { return -1 }
        if ($Part1 -gt $Part2) { return 1 }
    }
    return 0
}

function RemoveTrailingZeros {
    param (
        [string[]]$version
    )
	
    # Trim spaces from version
    $trimmedVersion = $version.Trim()

    # Split into array of version numbers.
	$verArray = $trimmedVersion.split(".")
	
	# Reverse array to look at trailing zeroes first
	[array]::Reverse($verArray)

	# Find first non-zero index
	$index = 0
    $len = $verArray.length
	ForEach ($v in $verArray[0..($len-1)]) {
	  if ([int]$v -ne 0) {
		$index = $verArray.IndexOf($v)
		break
	  }
	}
	
	# Copy array from first non-zero index to end.
	$verArrayTrimmed = $verArray[$index..($verArray.length - 1)]
	# Reverse back to normal version order
	[array]::Reverse($verArrayTrimmed)
    If ($verArrayTrimmed.Length -eq 1) {
        $verArrayTrimmed = $verArrayTrimmed + "0"
    }
    
	$verTrimmed = $verArrayTrimmed -join "."
    
	return $verTrimmed
}

# Get the latest version from Turbo.net hub
Function GetTurboNetHubVersion($HubOrg) {
    $HubURL = "https://hub.turbo.net/run/"  # URL used to get the current Hub version
    $HubURL = $HubURL + $HubOrg
    WriteLog "Getting the current version from $HubURL"
    $HubPage = Invoke-WebRequest -Uri ($HubURL) -UseBasicParsing
    $VersionLink = ($HubPage.Links | Where-Object {$_.class -like "*tag-badge ellipsis*"})
    $CurrentHubVersion = $VersionLink.title
    $CurrentHubVersion = RemoveTrailingZeros $CurrentHubVersion
    #If the hub version is comma separated, use the last version
    if ($CurrentHubVersion -like "*,*") {
        # Split the variable by the comma delimiter
        $splitArray = $CurrentHubVersion -split ','

        # Set the variable to the last value in the array
        $CurrentHubVersion = $splitArray[-1]
    }

    WriteLog "HubVersion=$CurrentHubVersion"
    Return $CurrentHubVersion
}

# Compare the current Turbo Hub Version to the latest available download version.
# Exits the script if Hub is the same or newer.
# Exits with code 1 if either version could not be read, so a failed check is never
# mistaken for "up to date" by callers that only look at the exit code.
function Compare-Versions($Version1, $Version2) {
    WriteLog "Comparing Current Turbo Hub version to Latest available version."
    If ($Version1 -eq $null -or $Version1 -eq ".0" -or $Version1 -eq "") {
         Stop-Build version-check "Failed to get Hub Version. Exiting." -Result failed
    }
    If ($Version2 -eq $null -or $Version2 -eq ".0" -or $Version2 -eq "") {
         Stop-Build version-check "Failed to get Web Version. Exiting." -Result failed
    } 
    $Comparison = Compare-VersionStrings $Version1 $Version2
    If ($null -eq $Comparison) {
         Stop-Build version-check "Could not compare Hub version '$Version1' to Web version '$Version2': both must be dotted numbers. Exiting." -Result failed
    }
    If ($Comparison -lt 0) {
         WriteLog "A newer version is available."
         Return 1
    } Else {
         WriteLog "Turbo Hub version is the same or newer. Exiting."
         WriteLog "BuildResult=Skipped"
         Exit 0
    }
}

# Use the Windows Installer object to get the ProducVersion property from an unsigned MSI file
Function Get-MsiProductVersion {
    param (
        [Parameter(Mandatory=$True)]
        [string]$MsiPath
    )

    $windowsInstaller = New-Object -ComObject WindowsInstaller.Installer
    $database = $windowsInstaller.OpenDatabase($MsiPath, 0)
    $view = $database.OpenView("SELECT Value FROM Property WHERE Property='ProductVersion'")
    $view.Execute()
    $record = $view.Fetch()
    $msiproductVersion = $record.StringData(1)
    $view.Close()
    Return $msiproductVersion
}

# Get the version from the EXE file from the VersionInfo.ProductVersion property
Function Get-VersionFromExe {
    param (
        [Parameter(Mandatory=$True)]
        [string]$ExePath
    )
    $ExeFile = Get-Item "$ExePath"
    $exeproductVersion = $ExeFile.VersionInfo.ProductVersion
    
    Return $exeproductVersion
}

Function GetVersionFromRegistry($AppPartName) {
 # Get the installed version from the 64 bit registry
 $key = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
 $subKey = $key.OpenSubKey("SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Uninstall")
 $subKeyNames = $subKey.GetSubKeyNames()
 foreach($name in $subKeyNames) {
     $sub = $subKey.OpenSubKey($name)
     $displayName = $sub.GetValue("DisplayName")
     if($displayName -match "$AppPartName") {
         # Output the key name and display name
         $RegistryVersion = $sub.GetValue("DisplayVersion")
     }
 }

 if ([string]::IsNullOrWhiteSpace($RegistryVersion)) { # Check the 32bit reg keys if no version found
      foreach ($subkey in Get-ChildItem ("HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall")) {
        $name = (Get-ItemProperty $subkey.PSPath).DisplayName
        if ($name -match "$AppPartName") {
            $RegistryVersion = (Get-ItemProperty $subkey.PSPath).DisplayVersion
        }
      }
 }

 if ([string]::IsNullOrWhiteSpace($RegistryVersion)) { # Check MSIX apps if no version found
      $RegistryVersion = Get-AppPackage -AllUsers | Where-Object { $_.Name -match "$AppPartName" } | Select-Object Version
      $RegistryVersion = $RegistryVersion.version
 }

 $RegistryVersion = RemoveTrailingZeros $RegistryVersion 
 WriteLog "Registry Display Version: $RegistryVersion"
 Return $RegistryVersion
}

# Stop Turbo Capture
Function StopTurboCapture() {
    WriteLog "Stopping Turbo Capture."
    $ProcessExitCode = RunProcess $XStudio "/capture stop" $True
    CheckForError "Checking process exit code:" 0 $ProcessExitCode  # Fail on turbo capture failure
    WriteLog "Waiting for .xappl file to be created..."
    Wait-ForFileExistence $XapplPath -Iterations 7200 -SleepTime 1 -FailureClass capture-stop  # Fail if the file does not exist after 120 minutes
    # XStudio keeps running while it writes the capture out. Poll until it is gone, but not
    # forever: a wedged XStudio held the job to the Actions timeout with nothing in the log.
    WriteLog "Waiting for Turbo Capture to finalize..."
    $started  = Get-Date
    $deadline = $started.AddMinutes(30)
    while ((CheckRunningProcess "xstudio") -ne 0) {
        if ((Get-Date) -ge $deadline) {
            Stop-Build capture-stop "XStudio was still running 30 min after /capture stop"
        }
        Start-Sleep -Seconds 5
    }
    WriteLog ("Turbo Capture finalized after {0} s" -f [int]((Get-Date) - $started).TotalSeconds)
}

# Returns the XAPPL node reached by following $Names (Directory/Key "name" attributes, matched
# case-insensitively since captures mix "SOFTWARE" and "Software") from $Parent, or $null.
Function GetXapplChild($Parent, [string[]]$Names) {
    $node = $Parent
    foreach ($n in $Names) {
        if ($null -eq $node) { return $null }
        $node = @($node.ChildNodes | Where-Object { $_.NodeType -eq 'Element' -and $_.GetAttribute('name') -eq $n }) | Select-Object -First 1
    }
    return $node
}

# Removes the node at $Names below $Root, then any parent it leaves empty (up to, not
# including, the first segment, so a root folder or hive is never removed).
Function RemoveXapplNode($Root, [string[]]$Names) {
    $node = GetXapplChild $Root $Names
    if ($null -eq $node) { return }
    WriteLog "Removing capture noise: $($Names -join '\')"
    for ($depth = $Names.Count - 1; $depth -ge 1; $depth--) {
        $parent = $node.ParentNode
        [void]$parent.RemoveChild($node)
        if (@($parent.ChildNodes | Where-Object { $_.NodeType -eq 'Element' }).Count -gt 0) { break }
        $node = $parent
    }
}

# The applab capture VMs run Grafana Alloy (the pipeline's log shipper) while a capture is
# recording, so its data folder (positions.yml, WAL) lands in every image. None of it belongs
# to the app. Applied by default to every capture after the app's own post-capture script; an
# app that needs these paths (eg one packaging Alloy itself) passes -SkipCaptureNoiseRemoval to
# CustomizeTurboXappl.
Function RemoveCaptureNoise($Xappl) {
    $layer      = $Xappl.Configuration.Layers.SelectSingleNode("Layer[@name='Default']")
    $filesystem = $layer.SelectSingleNode("Filesystem")
    $registry   = $layer.SelectSingleNode("Registry")
    RemoveXapplNode $filesystem @('@APPDATACOMMON@', 'GrafanaLabs', 'Alloy')
    RemoveXapplNode $filesystem @('@PROGRAMFILES@', 'GrafanaLabs', 'Alloy')
    RemoveXapplNode $registry   @('@HKLM@', 'SOFTWARE', 'GrafanaLabs', 'Alloy')
    RemoveXapplNode $registry   @('@HKLM@', 'SOFTWARE', 'WOW6432Node', 'GrafanaLabs', 'Alloy')
    RemoveXapplNode $registry   @('@HKLM@', 'SYSTEM', 'CurrentControlSet', 'Services', 'Alloy')
}

# Apply Customizations from a helper script to the XAPPL
# Usage: CustomizeTurboXappl "$SupportFiles\PostCaptureModifications.ps1" [-SkipCaptureNoiseRemoval]
Function CustomizeTurboXappl($PostCaptureModificationsPath, [switch]$SkipCaptureNoiseRemoval) {
    WriteLog "Applying post-capture modifications using: $PostCaptureModificationsPath"
    # Load snapshot xappl
    $Xappl = New-Object XML
    $Xappl.Load($XapplPath)
    # Run post snap modifications script
    $result = . $PostCaptureModificationsPath *>&1 # Pipe all output to success stream
    # Print Errors
    WriteLog "Errors found while applying post-capture modifications: $NewLine"
    $result | ForEach-Object { If ($_.GetType().Name -eq 'ErrorRecord') {WriteLog "$($_.Exception)"; WriteLog "$($_.InvocationInfo.ScriptName)"; WriteLog "$($_.InvocationInfo.Line)"}} # Print details for each error found
    If ($SkipCaptureNoiseRemoval) {
        WriteLog "Capture noise removal skipped (-SkipCaptureNoiseRemoval)."
    } else {
        RemoveCaptureNoise $Xappl
    }
    # Save XAPPL
    $xappl.Save($FinalXapplPath)
    WriteLog "Processed output configuration: $FinalXapplPath. $NewLine"
}

## Build SVM image
Function BuildTurboSvmImage() {

    WriteLog "Building Turbo SVM Image."
    $ProcessExitCode = RunProcess $XStudio "$FinalXapplPath /o $SVM /l `"$TurboLicense`"" $True
    CheckForError "Checking process exit code:" 0 $ProcessExitCode $True build # Fail on the svm build
    WriteLog "Waiting for .svm file to be created..."
    Wait-ForFileExistence $SVM -Iterations 3600 -SleepTime 1 -FailureClass build  # Fail if the file does not exist after 60 minutes
    WriteLog "BuildResult=Success"
        
}

# Returns a description of each XStudio crash during this capture job, or nothing.
# A capture whose XStudio crashed cannot be trusted even when the build reported
# success (a crash in "/capture stop" only warns, and a crashed child does not show
# in the launcher's exit code), so PushImage refuses to import or push it.
# The applab App Captures workflow sets XSTUDIO_DUMP_DIR (WER LocalDumps folder for
# XStudio.exe) and XSTUDIO_EVIDENCE_SINCE (job start, ISO 8601). Without them (a
# manual run) the check is skipped.
Function Get-XStudioCrashBeforePush() {
    if (-not $env:XSTUDIO_EVIDENCE_SINCE) { return @() }
    try {
        $since = [datetime]::Parse($env:XSTUDIO_EVIDENCE_SINCE, [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::RoundtripKind).ToLocalTime()
    } catch {
        WriteLog "XStudio crash check skipped: XSTUDIO_EVIDENCE_SINCE '$env:XSTUDIO_EVIDENCE_SINCE' is not a date."
        return @()
    }
    # WER may still be writing the dump of a crash in the last moments.
    $deadline = (Get-Date).AddSeconds(60)
    while ((Get-Process WerFault, WerFaultSecure -ErrorAction SilentlyContinue) -and (Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 2
    }
    $found = @()
    $dumpDirs = @($env:XSTUDIO_DUMP_DIR, (Join-Path $env:LOCALAPPDATA 'CrashDumps')) | Where-Object { $_ -and (Test-Path -LiteralPath $_) }
    foreach ($dir in $dumpDirs) {
        Get-ChildItem -LiteralPath $dir -Filter 'XStudio*.dmp' -File -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTime -ge $since } |
            ForEach-Object { $found += "dump $($_.FullName)" }
    }
    Get-WinEvent -FilterHashtable @{ LogName = 'Application'; Id = 1000, 1026; StartTime = $since } -ErrorAction SilentlyContinue |
        Where-Object { ($_.Id -eq 1000 -and $_.Message -match 'Faulting application name:\s*XStudio\.exe') -or
                       ($_.Id -eq 1026 -and $_.Message -match 'Application:\s*XStudio\.exe') } |
        ForEach-Object { $found += "event $($_.Id) at $($_.TimeCreated.ToString('o')) ($($_.ProviderName))" }
    return $found
}

# Imports the image, and pushes to the Turbo Hub
Function PushImage($PushVersion) {
    $xstudioCrash = @(Get-XStudioCrashBeforePush)
    if ($xstudioCrash.Count -gt 0) {
        $xstudioCrash | ForEach-Object { WriteLog "XStudio crash: $_" }
        Stop-Build xstudio-crash "XStudio crashed during this capture. The image cannot be trusted; not importing or pushing it."
    }
    WriteLog "Import parameter = $Import"
    If ($Import -eq $true) {
        WriteLog "Importing image: $HubOrg`:$PushVersion"
        WriteLog "Push URL parameter = $PushURL"
        WriteLog "ApiKey parameter = $(if ($ApiKey) { '(set)' } else { '(not set)' })"
        $ProcessExitCode = RunProcess $Turbo "import svm $SVM --overwrite --name=$HubOrg`:$PushVersion" $True
        CheckForError "Checking process exit code:" 0 $ProcessExitCode $True import # Fail on turbo import failure
       # $ProcessExitCode = RunProcess $Turbo "check $HubOrg" $True
       # CheckForError "Checking process exit code:" 0 $ProcessExitCode $True # Fail on turbo check failure

        If ($PushURL -like 'http*') {
            WriteLog "Pushing image to Turbo Server: $PushURL"
            # Not through RunProcess, which logs the command line - and the credential with it.
            if (-not (Connect-TurboServer -Server $PushURL -Credential $ApiKey -Turbo $Turbo)) {
                CheckForError "Signing in to $PushURL" 0 1 $True hub-signin # Fail on turbo config/login failure
            }
            $ProcessExitCode = RunProcess $Turbo "push $HubOrg`:$PushVersion $HubOrg`:$PushVersion" $True
            CheckForError "Checking process exit code:" 0 $ProcessExitCode $True push # Fail on turbo push failure
            WriteLog "PushResult=Success"
        }
    } else {
        WriteLog "PushResult=Skipped"
    }
}


# Wait for the provided file to exist; fail the build if it is not there after Iterations * SleepTime
# seconds. FailureClass names what the file stands for (download-timeout, capture-stop, build; an
# app script's own wait gets file-timeout). Before 2026-12 a timeout here exited with code 0 and no
# BuildResult line, so a 60 minute download that never arrived left the job looking green.
function Wait-ForFileExistence {
  param (
    [string]$FileExPath,
    [int]$Iterations,
    [int]$SleepTime,
    [string]$FailureClass = 'file-timeout'
  )
  for ($i = 0; $i -lt $Iterations; $i++) {
    if (Test-Path $FileExPath) {
      WriteLog "File exists: $FileExPath"
      return
    }
    Start-Sleep -Seconds $SleepTime
  }
  Stop-Build $FailureClass "file does not exist after $Iterations iterations: $FileExPath - Exiting."
}

# RunProcess - start process
# - FilePath = string path to process executable
# - arguments = argument string to pass to process
# - ShouldWait = boolean: True = waits until process exits | False = returns to execution after starting process
# Returns process exit code if ShouldWait = true
Function RunProcess([String]$EXEPath,[String]$arguments,[Bool]$ShouldWait) {
  WriteLog "$($NewLine)Executing: $EXEPath $arguments"
  $ProcessInfo = New-Object System.Diagnostics.ProcessStartInfo
  $ProcessInfo.FileName = $EXEPath
  $ProcessInfo.Arguments = $arguments
  $Process = New-Object System.Diagnostics.Process
  $Process.StartInfo = $ProcessInfo
  $Process.Start() | Out-Null # Pipe out the "True" message, so that only process exit code is returned
  If ($ShouldWait) {
    WriteLog "Waiting for process to finish..."
    $Process.WaitForExit()
    WriteLog "Process finished with exit code $($Process.ExitCode)"
    Return $Process.ExitCode
  }
}

# CheckForError - prints message, result, and expected value.
# Continues script if result = expected value OR $ShouldTerminate = false.
# Stops script with error if result != expected value AND $ShouldTerminate = true.
#
# FailureClass (optional, fifth argument) names the kind of failure on a terminating error, logged
# as a "FailureClass=<class>" line just before "BuildResult=Fail". The applab capture pipeline reads
# that line to tell an infrastructure fault from an app or script failure, so the classes are a
# contract: do not rename one without changing applab AppPipeline/Capture as well. The classes this
# script writes are hub-unreachable, version-check, download-timeout, download-failed, capture-init,
# capture-stop, build, import, hub-signin, push, xstudio-crash and file-timeout. A call without a class (every
# per-app BuildTurboImage.ps1 install check) logs no FailureClass line, which the pipeline reads as
# a failure in the app's own capture steps.
Function CheckForError($ErrMessage, $ExpectedValue, $ResultValue, $ShouldTerminate, $FailureClass) {
  If ($ResultValue -eq $ExpectedValue) {
    WriteLog "Success: $ErrMessage"
    WriteLog "Success: Expected ($ExpectedValue) = Result ($ResultValue) $NewLine"
  }
  Else {
    If ($ShouldTerminate) {
      WriteLog "Error: $ErrMessage"
      Stop-Build $FailureClass "Expected ($ExpectedValue) != Result ($ResultValue)" -ExitCode $ResultValue
    }
    Else {
      WriteLog "Warning: $ErrMessage"
      WriteLog "Warning: Expected ($ExpectedValue) != Result ($ResultValue)"
      WriteLog "Warning: Continuing script. $NewLine"
      $global:ScriptError = 0 # Reset script error level if this is a warning
    }
  }
}

# Uses headless Edge to get the user-agent string for the headless browser
Function EdgeGetUserAgentString([String]$headlessMode) {
    $browser = "C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe"
    $arguments =  "--headless=$headlessMode --temp-profile --disable-gpu --dump-dom --virtual-time-budget=10000 $BuildScriptPath\HelperFiles\get-user-agent.html"
    
    # Create a temporary file to capture the output
    $tempFile = [System.IO.Path]::GetTempFileName()
    
    $process = Start-Process -FilePath $browser -ArgumentList $arguments -NoNewWindow -RedirectStandardOutput $tempFile -PassThru

        # Wait for the process to exit
        $process.WaitForExit()

        # Read the content from the temporary file
        $content = Get-Content -Path $tempFile -Raw       
        $userAgent = [regex]::Match($content, '(?<=<p id="uastring">).+?(?=</p>)').Value
        $userAgent = $userAgent -replace 'Headless',''  # Remove 'Headless' from the userAgent

        # Clean up the temporary file
        Remove-Item -Path $tempFile

        # Return the content
        return $userAgent
}


# Uses headless Edge to scrape the contents of a web page including JavaScript created content
Function EdgeGetContent([String]$url,[String]$headlessMode) {
    $userAgent = EdgeGetUserAgentString -headlessMode "old"
    $browser = "C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe"
    $arguments =  "--headless=$headlessMode --temp-profile --disable-gpu --dump-dom --virtual-time-budget=10000 --user-agent=`"$userAgent`" $url"
    
    # Create a temporary file to capture the output
    $tempFile = [System.IO.Path]::GetTempFileName()
    
    $process = Start-Process -FilePath $browser -ArgumentList $arguments -NoNewWindow -RedirectStandardOutput $tempFile -PassThru

        # Wait for the process to exit
        $process.WaitForExit()

        # Read the content from the temporary file
        $content = Get-Content -Path $tempFile -Raw

        # Clean up the temporary file
        Remove-Item -Path $tempFile

        # Return the content
        return $content
}
