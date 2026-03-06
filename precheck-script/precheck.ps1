# Requires: PowerCLI, Posh-SSH module
# Description: This script connects to a vCenter server, retrieves a list of ESXi hosts in a specified cluster,
# and runs a command on each host to create an application account using iLO credentials.   
# Usage: Run this script in PowerShell with administrative privileges. 
# If the script is blocked after downloading, unblock it first: Unblock-File -Path .\precheck.ps1
# Install Posh-SSH module: Install-Module -Name Posh-SSH -Force -Scope CurrentUser
# Download and install VMware PowerCLI if not already installed. Download from https://developer.broadcom.com/tools/vcf-powercli/latest/
# Ensure PowerCLI is installed and imported. Installation guide: https://developer.broadcom.com/powercli/installation-guide

# Prompt for vCenter and ESXi credentials
$vcenter = Read-Host "Enter vCenter hostname or IP"
$vcUser = Read-Host "Enter vCenter username"
$vcPass = Read-Host "Enter vCenter password" -AsSecureString
$esxiRoot = "root"
$esxiPass = Read-Host "Enter ESXi root password" -AsSecureString
$iloUser = Read-Host "Enter iLO username"
$iloPass = Read-Host "Enter iLO password"
$target = Read-Host "Enter cluster name or ESXi host IP"

# Convert secure strings to plain text for SSH (not recommended for production)
$vcPassPlain = [System.Runtime.InteropServices.Marshal]::PtrToStringAuto([System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($vcPass))
$esxiPassPlain = [System.Runtime.InteropServices.Marshal]::PtrToStringAuto([System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($esxiPass))

# Import required modules
Import-Module VMware.PowerCLI.vCenter
Import-Module Posh-SSH
Set-PowerCLIConfiguration -InvalidCertificateAction Ignore -Confirm:$false | Out-Null

# Connect to vCenter
Connect-VIServer -Server $vcenter -User $vcUser -Password $vcPassPlain | Out-Null

# Helper to run SSH command and capture output
function Run-SSHCommand {
    param($hostName, $user, $pass, $cmd)
    # Using Posh-SSH module for SSH with password
    $secPass = ConvertTo-SecureString $pass -AsPlainText -Force
    $cred = New-Object System.Management.Automation.PSCredential($user, $secPass)
    $session = New-SSHSession -ComputerName $hostName -Credential $cred -AcceptKey -Force -ErrorAction SilentlyContinue
    if ($session) {
        $result = Invoke-SSHCommand -SessionId $session.SessionId -Command $cmd -ErrorAction SilentlyContinue
        Remove-SSHSession -SessionId $session.SessionId | Out-Null
        return $result.Output
    }
    return "SSH connection failed"
}

# Get list of hosts
$hosts = @()
if ($target -match "^\d{1,3}(\.\d{1,3}){3}$") {
    # Single host IP
    $hosts += $target
} else {
    # Cluster: get all host IPs in the cluster
    $cluster = Get-Cluster -Name $target -ErrorAction Stop
    $vmhosts = Get-VMHost -Location $cluster
    foreach ($h in $vmhosts) {
        $hosts += $h.Name
    }
}


# Commands for server configuration
$HardwareInfo = "esxcli hardware platform get"
$SutInfo = "sut -info"
$SutSetMode = "sut -set mode=AutoDeploy"
$SutAppAccountCreate = "sut appaccount create -u $iloUser -p $iloPass"
$AmsAppAccountCheck = "/opt/amsdv/bin/amsdCli appaccount check"
$AmsAppAccountCreate = "/opt/amsdv/bin/amsdCli appaccount create -u $iloUser -p $iloPass"
$AmsStartService = "/etc/init.d/amsd start"
$AmsStartServiceGen12 = "/etc/init.d/amsdv start"

$results = @()
foreach ($h in $hosts) {
    Write-Host "`n========== Processing host: $h ==========" -ForegroundColor Cyan
    
    # Detect server generation by checking hardware platform info
    Write-Host "Detecting server generation on $h ..."
    $hardwareInfoOutput = Run-SSHCommand -hostName $h -user $esxiRoot -pass $esxiPassPlain -cmd $HardwareInfo
    $hardwareInfoText = $hardwareInfoOutput -join "`n"
    
    # Determine if Gen12 by checking Product Name in hardware info
    $isGen12iLO7 = $hardwareInfoText -match "Product Name.*Gen12"
    
    if ($isGen12iLO7) {
        Write-Host "Detected: Gen12 server with iLO7" -ForegroundColor Green
        
        # Gen12 iLO7: Create SUT App Account, Set Mode, Check/Create AMS App Account, Start AMS Service
        $gen12Commands = @(
            @{ Name = 'SUT AppAccount Create'; Cmd = $SutAppAccountCreate },
            @{ Name = 'SUT Set Mode'; Cmd = $SutSetMode },
            @{ Name = 'AMS AppAccount Create'; Cmd = $AmsAppAccountCreate; CheckCmd = $AmsAppAccountCheck },
            @{ Name = 'AMS Start Service'; Cmd = $AmsStartServiceGen12 }
        )
        
        foreach ($cli in $gen12Commands) {
            # For AMS AppAccount, check if it exists first
            if ($cli.CheckCmd) {
                Write-Host "Running [AMS AppAccount Check] on $h ..."
                $checkOutput = Run-SSHCommand -hostName $h -user $esxiRoot -pass $esxiPassPlain -cmd $cli.CheckCmd
                $checkText = $checkOutput -join "`n"
                if ($checkText -notmatch "not found in TPM") {
                    Write-Host "AMS App Account already exists on $h" -ForegroundColor Yellow
                    $results += [PSCustomObject]@{
                        Host = $h
                        Generation = "Gen12 (iLO7)"
                        Command = $cli.Name
                        Result = $checkText
                    }
                    continue
                }
            }
            Write-Host "Running [$($cli.Name)] on $h ..."
            $output = Run-SSHCommand -hostName $h -user $esxiRoot -pass $esxiPassPlain -cmd $cli.Cmd
            $outputText = $output -join "`n"
            if ($cli.Name -eq 'AMS Start Service' -and [string]::IsNullOrWhiteSpace($outputText)) {
                $outputText = "AMS Started"
            }
            $results += [PSCustomObject]@{
                Host = $h
                Generation = "Gen12 (iLO7)"
                Command = $cli.Name
                Result = $outputText
            }
        }
    } else {
        Write-Host "Detected: Gen10/Gen11 server (pre-iLO7)" -ForegroundColor Yellow
        
        # Gen10/Gen11: Set SUT Mode and Start AMS Service only
        $legacyCommands = @(
            @{ Name = 'SUT Set Mode'; Cmd = $SutSetMode },
            @{ Name = 'AMS Start Service'; Cmd = $AmsStartService }
        )
        
        foreach ($cli in $legacyCommands) {
            Write-Host "Running [$($cli.Name)] on $h ..."
            $output = Run-SSHCommand -hostName $h -user $esxiRoot -pass $esxiPassPlain -cmd $cli.Cmd
            $outputText = $output -join "`n"
            if ($cli.Name -eq 'AMS Start Service' -and [string]::IsNullOrWhiteSpace($outputText)) {
                $outputText = "AMS Started"
            }
            $results += [PSCustomObject]@{
                Host = $h
                Generation = "Gen10/Gen11"
                Command = $cli.Name
                Result = $outputText
            }
        }
    }
}

# Output summary table
$results | Format-Table -Property Host,Generation,Command,Result -AutoSize

# Disconnect from vCenter
Disconnect-VIServer -Server $vcenter -Confirm:$false | Out-Null
