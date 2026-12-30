# Update DNS Record for domain after public IP change
using module Send-MailKitMessage
param (
    [switch]$ipcheck
)

# Config-File and Log Setup
$configPath = "$PSScriptRoot\Config\config.json"
$logDir     = "$PSScriptRoot\Logs"
$logFile    = "$logDir\DNS-Update.log"

# Create Log Directory if it doesn't exist
if (-not (Test-Path $logDir)) {
    try {
        New-Item -ItemType Directory -Path $logDir -Force | Out-Null
    }
    catch {
        Write-Error "Could not create log directory: $_"
    }
}

# Unified Logging Helper Function
function Write-Log {
    param (
        [string]$Message,
        [ValidateSet("INFO", "WARN", "ERROR")]
        [string]$Level = "INFO"
    )
    $timestamp = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    $logLine = "[$timestamp] [$Level] $Message"
    
    # Write to console
    switch ($Level) {
        "ERROR" { Write-Host $logLine -ForegroundColor Red }
        "WARN"  { Write-Host $logLine -ForegroundColor Yellow }
        default { Write-Host $logLine -ForegroundColor Gray }
    }
    
    # Write to persistent log file (append)
    if (Test-Path $logDir) {
        Add-Content -Path $logFile -Value $logLine -ErrorAction SilentlyContinue
    }
}

Write-Log "Script execution started." -Level INFO

# Check Config File
if (-not (Test-Path $configPath)) {
    Write-Log "Config-Datei missing at path: $configPath" -Level ERROR
    exit 1
}

try {
    $Config = Get-Content $configPath -Raw -ErrorAction Stop | ConvertFrom-Json
    Write-Log "Configuration file successfully loaded." -Level INFO
}
catch {
    Write-Log "Failed to parse Config JSON: $_" -Level ERROR
    exit 1
}

# Get Public IP of host if -ipcheck is set
if ($ipcheck) {
    Write-Log "Retrieving public IP via API..." -Level INFO
    try {
        $PublicIP = Invoke-RestMethod -Uri "https://api.ipify.org?format=json" -ErrorAction Stop
        $Config.NewIP = $PublicIP.ip
        Write-Log "Retrieved current public IP: $($Config.NewIP)" -Level INFO
    }
    catch {
        Write-Log "Could not retrieve Public IP. Error: $_" -Level ERROR
        exit 4
    }
}

# Ensure we actually have an IP to compare/update to
if (-not $Config.NewIP) {
    Write-Log "No NewIP provided in config or retrieved via -ipcheck." -Level ERROR
    exit 1
}

# Insert ZONE_ID into URIs
$Config.Records_URI = $Config.Records_URI -replace '\{ZONE_ID\}', $Config.ZONE_ID
$Config.Update_URI = $Config.Update_URI -replace '\{ZONE_ID\}', $Config.ZONE_ID

# Create a Header hashtable for universal compatibility
$Token = $Config.API_Token
$Headers = @{
    "Authorization" = "Bearer $Token"
}

# Get ID of record to update
try {
    Write-Log "Fetching DNS records from Cloudflare..." -Level INFO
    $DNS_Records = Invoke-RestMethod -Uri $Config.Records_URI -Headers $Headers -UseBasicParsing -ErrorAction Stop
}
catch {
    Write-Log "Failed to fetch DNS Records. API returned: $_" -Level ERROR
    exit 2
}

if ($DNS_Records -and $DNS_Records.result) {
    # Filter matching record
    $Record = @($DNS_Records.result).Where({ $_.type -eq $Config.Record_Type -and $_.name -eq $Config.Domain_Name })[0]

    if ($Record) {
        $Record_ID = $Record.id

        # STRICT IP CHECK: Is the live DNS IP different from our current Public IP?
        $ipChanged = $Record.content -ne $Config.NewIP

        # Stop script if the IP has NOT changed
        if (-not $ipChanged) {
            Write-Log "Public IP ($($Record.content)) has not changed. No update or notification required. Exiting." -Level INFO
            exit 0
        }

        # Insert Record_ID into Update URI
        $Update_URI = $Config.Update_URI -replace '\{Record_ID\}', $Record_ID

        # Create body for PATCH request
        $body = @{
            name    = $Config.Domain_Name
            ttl     = $Config.Record_TTL
            type    = $Config.Record_Type
            comment = $Config.Record_Comment + " Updated: $(Get-Date)"
            content = $Config.NewIP
            proxied = $Config.Record_Proxied
        } | ConvertTo-Json -Depth 3

        # Instantiate the strongly-typed objects required by MailKit/MimeKit
        try {
            $FromAddress = [MimeKit.MailboxAddress]::new($Config.Email_From, $Config.Email_From)
            $RecipientList = [MimeKit.InternetAddressList]::new()
            $RecipientList.Add([MimeKit.MailboxAddress]::new($Config.Email_To, $Config.Email_To))
        }
        catch {
            Write-Log "Failed to instantiate MimeKit email objects. Ensure Send-MailKitMessage module is correctly loaded. Error: $_" -Level ERROR
            exit 1
        }

        # Set up Email Notification parameters
        $smtpParams = @{
            SMTPServer    = $Config.SMTP_Server
            Port          = $Config.SMTP_Port
            Credential    = New-Object System.Management.Automation.PSCredential ($Config.SMTP_Username, (ConvertTo-SecureString $Config.SMTP_Password -AsPlainText -Force))
            From          = $FromAddress
            RecipientList = $RecipientList
        }

        # Execute the update (Only runs when IP has changed)
        try {
            Write-Log "IP Change detected! Updating DNS record $Config.Domain_Name from $($Record.content) to $Config.NewIP..." -Level WARN
            
            # Encoded JSON body to satisfy PowerShell 5.1
            $encodedBody = [System.Text.Encoding]::UTF8.GetBytes($body)
            $Update_Result = Invoke-RestMethod -Uri $Update_URI -Headers $Headers -Method Patch -ContentType 'application/json; charset=utf-8' -Body $encodedBody -UseBasicParsing -ErrorAction Stop
            Write-Log "DNS record update successful." -Level INFO

            # Send Email Notification
            $EmailBody = $Config.Email_Body -replace '\{Domain_Name\}', $Config.Domain_Name -replace '\{NewIP\}', $Config.NewIP
            
            $smtpParams.Subject  = $Config.Email_Subject
            $smtpParams.TextBody = $EmailBody
            
            Write-Log "Sending success email notification..." -Level INFO
            Send-MailKitMessage @smtpParams
            Write-Log "Success email notification sent to $($Config.Email_To)." -Level INFO
        }
        catch {
            Write-Log "Failed to update DNS Record. API response: $_" -Level ERROR

            $ErrorDetails = $_.Exception.Message
            if ($_.Exception -and $null -ne $_.Exception.InnerException) {
                $ErrorDetails += " | " + $_.Exception.InnerException.Message
            }

            # Send Email with failure info
            $EmailBody = "Failed to update DNS record for domain: $($Config.Domain_Name).`n`nError details: $ErrorDetails"
            $smtpParams.Subject  = "Failed to update DNS record: $($Config.Domain_Name)" 
            $smtpParams.TextBody = $EmailBody
            
            try {
                Write-Log "Sending failure email notification..." -Level WARN
                Send-MailKitMessage @smtpParams
                Write-Log "Failure email notification sent." -Level INFO
            }
            catch {
                Write-Log "Could not send failure email. Error: $_" -Level ERROR
            }
            exit 3
        }
    }
    else {
        Write-Log "No matching '$($Config.Record_Type)' record found for '$($Config.Domain_Name)'." -Level ERROR
        exit 3
    }
}
else {
    Write-Log "No records found in the API response." -Level ERROR
    exit 2
}
