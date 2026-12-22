# Contributing

Thank you for your interest in this project. Bug reports, documentation improvements and pull requests are welcome.

## Reporting a bug

Open an issue with the [bug report template](.github/ISSUE_TEMPLATE/bug_report.md) and include:

- the Windows, PowerShell and Zabbix versions;
- the command line used;
- the console output or the log file, **with tokens, host names, IP addresses and internal names removed**.

Security issues must not be reported in public issues: see [SECURITY.md](SECURITY.md).

## Development setup

```powershell
Install-Module -Name Pester -MinimumVersion 5.5.0 -Scope CurrentUser -Force -SkipPublisherCheck
Install-Module -Name PSScriptAnalyzer -Scope CurrentUser -Force
```

Before opening a pull request:

```powershell
Invoke-Pester -Path .\tests -Output Detailed
Invoke-ScriptAnalyzer -Path . -Recurse -Settings .\PSScriptAnalyzerSettings.psd1
```

Then run a simulation on a test server (`.\Deploy-ZabbixAgent.ps1`) and attach the anonymised output to the pull request.

## Coding conventions

- **Compatibility**: the script must run on Windows PowerShell 5.1. Do not use PowerShell 7 only syntax such as `?:`, `??`, `&&`, `||` or `ForEach-Object -Parallel`.
- **Configuration**: every environment-specific value belongs in `config.psd1`, never in the script. New settings must be documented in `config/config.example.psd1` and in the README, and validated in `Test-DeploymentConfiguration`.
- **Decision logic**: keep it in pure functions that receive collected data and have no side effect, and cover it with Pester tests.
- **Functions**: approved verbs (`Get-Verb`), singular nouns, comment-based help with at least a `.SYNOPSIS`, named parameters in calls, no aliases.
- **Errors**: blocking issues call `Stop-Deployment` with an exit code from `$script:ExitCodes`; never call `exit` outside the entry point.
- **Output**: use `Write-Log`; never print a secret.
- **Encoding**: UTF-8 with BOM and CRLF line endings for `.ps1` and `.psd1` files (enforced by `.editorconfig` and `.gitattributes`).

## Pull requests

- One topic per pull request, with a clear description of the change and its motivation.
- Update `CHANGELOG.md` under an `Unreleased` section.
- Commit messages follow [Conventional Commits](https://www.conventionalcommits.org/) when possible, for example `feat: add Service role rule` or `fix: handle hosts without default gateway`.
- The CI workflow must pass.
