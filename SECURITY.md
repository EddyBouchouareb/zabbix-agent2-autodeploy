# Security policy

## Supported versions

| Version | Supported |
|---|---|
| 1.x | Yes |

## Reporting a vulnerability

Please **do not open a public issue** for security problems. Use GitHub private vulnerability reporting instead (**Security** tab, **Report a vulnerability**).

Include a description of the issue, the affected version and the steps to reproduce. You can expect an acknowledgement within a few days.

## Handling secrets

This script needs a Zabbix API token. To keep it safe:

- pass it with `-ApiToken` (SecureString), the `ZABBIX_API_TOKEN` variable of a single session, or the interactive prompt;
- never store it in the script, in `config.psd1`, in a repository or in a shared folder such as SYSVOL;
- use a dedicated Zabbix user whose role restricts API access to the methods the script needs, with write access to the target host groups only;
- give the token an expiry date and revoke it when the deployment campaign ends.

The script never writes the token to the console or to the log file.
