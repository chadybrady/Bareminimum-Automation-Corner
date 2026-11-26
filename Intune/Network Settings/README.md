# Windows DNS settings

Use these scripts as an Intune Remediations pair on managed Windows devices. Both scripts target all active adapters.

| Script | Purpose |
|---|---|
| [Detect-DNSServers.ps1](Detect-DNSServers.ps1) | Checks the order of the first two IPv4 DNS servers. Exit code 1 triggers remediation. |
| [Change-DNSServers.ps1](Change-DNSServers.ps1) | Sets the configured IPv4 DNS servers on active adapters. |

1. Set `$PrimaryDNS` and `$SecondaryDNS` to the intended addresses in both scripts. The current values are `1.1.1.1` and `8.8.8.8`.
2. Create an Intune Remediations package with the corresponding detection and remediation scripts. Use SYSTEM context by setting **Run this script using the logged-on credentials** to **No**.
3. Test on a device that uses your corporate network and VPN before assigning the package broadly. Replacing DNS servers can interrupt internal name resolution.

[Back to Microsoft Intune](../README.md)
