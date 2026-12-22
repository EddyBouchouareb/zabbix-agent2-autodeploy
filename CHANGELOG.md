# Changelog

All notable changes to this project are documented in this file.
The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [1.0.0] - 2026-12-22

### Added

- Site resolution from declared networks (`/24` shorthand or CIDR), longest prefix wins.
- Host name prefix check, with an unclassified group when the name and the network disagree.
- Per-site group rules based on computer name patterns.
- Declarative role rules (`SqlServer`, `NameLike`, `WindowsFeature`, `Service`, `Default`) selecting exactly one template, with fallback when a template is missing.
- Host creation through the Zabbix API with groups, template, tags and pre-filled automatic inventory.
- `-OnCall` switch adding an on-call group and tags.
- Duplicate protection by host name and IP address; existing hosts are reported, never modified.
- Silent Zabbix Agent 2 installation, legacy agent replacement, restricted firewall rule, availability check.
- Simulate mode by default, timestamped log file, documented exit codes.
- API token from `-ApiToken`, `ZABBIX_API_TOKEN` or an interactive prompt.
- External configuration file (`config.psd1`) with startup validation.
- Pester unit tests, PSScriptAnalyzer settings and a CI workflow on Windows PowerShell 5.1 and PowerShell 7.
