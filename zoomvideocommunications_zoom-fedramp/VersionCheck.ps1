Function RunVersionCheck {

#############################################
## Get the current Hub version for the app ##
#############################################

$HubVersion = GetCurrentHubVersion $HubOrg

#############################################
## Get latest version from the vendor site ##
#############################################

# zoomgov.com/download/admin no longer lists the ZoomInstallerFull.msi link, so use the
# direct latest-client endpoint (it redirects to the current versioned MSI) and read the
# version from the downloaded MSI.
$DownloadLink = "https://zoomgov.com/client/latest/ZoomInstallerFull.msi?archType=x86"

# Name of the downloaded installer file
$InstallerName = "ZoomInstallerFull.msi"

$Installer = DownloadInstaller $DownloadLink $DownloadPath $InstallerName

$LatestWebVersion = Get-MsiProductVersion "$Installer"
$LatestWebVersion = RemoveTrailingZeros "$LatestWebVersion"

WriteLog "WebVersion=$LatestWebVersion"


###########################################
## Compare latest version to hub version ##
###########################################

Compare-Versions $HubVersion $LatestWebVersion #Script will exit if Hub version is the same or newer.

}
