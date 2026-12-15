## Summary / 变更说明

- Describe what this PR changes and why.

## Checklist / 提交前检查

- [ ] Windows PowerShell 5.1 `.ps1` / `.psm1` files are saved as **UTF-8 with BOM**
- [ ] `Test-UpdateScan.ps1` passes locally (`ALL_TESTS_PASSED`)
- [ ] `python -m unittest discover -s tests -p "test_*.py" -v` passes locally
- [ ] No Authenticode / SHA-256 / post-install version verification gates were weakened
- [ ] No personal usernames, scan snapshots, or local paths are included
