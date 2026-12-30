# Update DNS Record for domain after public IP change
using module Send-MailKitMessage
param (
    [switch]$ipcheck
)

# Config-File
$configPath = "$PSScriptRoot\Config\config.json"

if (-not (Test-Path $configPath)) {
    Write-Error "Config-Datei missing at path: $configPath"
    exit 1
}

try {
    $Config = Get-Content $configPath -Raw -ErrorAction Stop | ConvertFrom-Json
}
catch {
    Write-Error "Failed to parse Config JSON: $_"
    exit 1
}

# Get Public IP of host if -ipcheck is set
if ($ipcheck) {
    try {
        $PublicIP = Invoke-RestMethod -Uri "https://api.ipify.org?format=json" -ErrorAction Stop
        $Config.NewIP = $PublicIP.ip
    }
    catch {
        Write-Error "Could not retrieve Public IP. Error: $_"
        exit 4
    }
}

# Ensure we actually have an IP to compare/update to
if (-not $Config.NewIP) {
    Write-Error "No NewIP provided in config or retrieved via -ipcheck."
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
    $DNS_Records = Invoke-RestMethod -Uri $Config.Records_URI -Headers $Headers -UseBasicParsing -ErrorAction Stop
}
catch {
    Write-Error "Failed to fetch DNS Records. API returned: $_"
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
            Write-Host "Public IP ($($Record.content)) has not changed. No update or notification required. Exiting."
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
        $FromAddress = [MimeKit.MailboxAddress]::new($Config.Email_From, $Config.Email_From)
        
        $RecipientList = [MimeKit.InternetAddressList]::new()
        $RecipientList.Add([MimeKit.MailboxAddress]::new($Config.Email_To, $Config.Email_To))

        # Set up Email Notification parameters (Compatible with Send-MailKitMessage v3.x)
        $smtpParams = @{
            SMTPServer    = $Config.SMTP_Server
            Port          = $Config.SMTP_Port
            Credential    = New-Object System.Management.Automation.PSCredential ($Config.SMTP_Username, (ConvertTo-SecureString $Config.SMTP_Password -AsPlainText -Force))
            From          = $FromAddress
            RecipientList = $RecipientList
        }

        # Execute the update (Only runs when IP has changed)
        try {
            Write-Host "IP Change detected! Updating DNS record $Config.Domain_Name from $($Record.content) to $Config.NewIP..."
            
            # Encoded JSON body to satisfy PowerShell 5.1
            $encodedBody = [System.Text.Encoding]::UTF8.GetBytes($body)
            $Update_Result = Invoke-RestMethod -Uri $Update_URI -Headers $Headers -Method Patch -ContentType 'application/json; charset=utf-8' -Body $encodedBody -UseBasicParsing -ErrorAction Stop
            Write-Host "Update successful! Response content: $Update_Result"

            # Send Email Notification
            $EmailBody = $Config.Email_Body -replace '\{Domain_Name\}', $Config.Domain_Name -replace '\{NewIP\}', $Config.NewIP
            
            $smtpParams.Subject  = $Config.Email_Subject
            $smtpParams.TextBody = $EmailBody
            
            Send-MailKitMessage @smtpParams
            Write-Host "Success email notification sent."
        }
        catch {
            Write-Error "Failed to update DNS Record. API response: $_"

            $ErrorDetails = $_.Exception.Message
            if ($_.Exception -and $null -ne $_.Exception.InnerException) {
                $ErrorDetails += " | " + $_.Exception.InnerException.Message
            }

            # Send Email with failure info
            $EmailBody = "Failed to update DNS record for domain: $($Config.Domain_Name).`n`nError details: $ErrorDetails"
            $smtpParams.Subject  = "Failed to update DNS record: $($Config.Domain_Name)" 
            $smtpParams.TextBody = $EmailBody
            
            Send-MailKitMessage @smtpParams
            exit 3
        }
    }
    else {
        Write-Error "No matching '$($Config.Record_Type)' record found for '$($Config.Domain_Name)'."
        exit 3
    }
}
else {
    Write-Error "No records found in the API response."
    exit 2
}
