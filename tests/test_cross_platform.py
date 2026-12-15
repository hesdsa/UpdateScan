import json
import plistlib
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_ROOT / "cross-platform"))

import updatescan as us  # noqa: E402


class CrossPlatformUpdateScanTests(unittest.TestCase):
    def test_version_comparison_semver_and_prerelease(self) -> None:
        self.assertEqual(us.compare_versions("1.2.3", "1.2.3-rc.1"), 1)
        self.assertEqual(us.compare_versions("1.2.3-beta.2", "1.2.3-beta.11"), -1)
        self.assertEqual(us.compare_versions("v0.40.22+build1", "0.40.22"), 0)

    def test_macos_homebrew_and_mas_and_plist_parsers(self) -> None:
        brew_fixture = json.dumps({
            "formulae": [
                {"name": "ollama", "installed_versions": ["0.40.21"], "current_version": "0.40.22", "pinned": False},
                {"name": "node", "installed_versions": ["22.1.0"], "current_version": "22.2.0", "pinned": True},
            ],
            "casks": [
                {"name": "visual-studio-code", "installed_versions": "1.95.0", "current_version": "1.96.0"},
            ],
        })
        rows = us.parse_brew_outdated_json(brew_fixture)
        self.assertEqual(len(rows), 3)
        self.assertEqual(rows[0]["Action"], "自动升级")
        self.assertTrue(rows[1]["ManualOnly"])
        self.assertEqual(rows[2]["Source"], "Homebrew Cask")

        mas_rows = us.parse_mas_outdated("497799835 Xcode (16.1 -> 16.2)\n")
        self.assertEqual(len(mas_rows), 1)
        self.assertEqual(mas_rows[0]["Id"], "mas:497799835")
        self.assertTrue(mas_rows[0]["ManualOnly"])

        plist_bytes = plistlib.dumps({
            "CFBundleDisplayName": "MATLAB_R2025b",
            "CFBundleShortVersionString": "25.2.0",
            "CFBundleIdentifier": "com.mathworks.matlab",
        })
        app_info = us.parse_macos_app_plist_bytes(plist_bytes)
        self.assertIsNotNone(app_info)
        self.assertEqual(app_info["Name"], "MATLAB_R2025b")
        self.assertEqual(app_info["Version"], "25.2.0")

    def test_linux_apt_dnf_pacman_flatpak_snap_parsers(self) -> None:
        apt_out = "Listing... Done\ncurl/noble-updates 8.5.0-2ubuntu10.6 amd64 [upgradable from: 8.5.0-2ubuntu10.4]\n"
        apt_rows = us.parse_apt_upgradable(apt_out)
        self.assertEqual(len(apt_rows), 1)
        self.assertEqual(apt_rows[0]["CurrentVersion"], "8.5.0-2ubuntu10.4")

        dnf_rows = us.parse_dnf_check_update("bash.x86_64   5.2.26-3.fc40   updates\n", {"bash": "5.2.26-1.fc40"})
        self.assertEqual(len(dnf_rows), 1)
        self.assertEqual(dnf_rows[0]["CurrentVersion"], "5.2.26-1.fc40")

        pac_rows = us.parse_pacman_qu("firefox 133.0-1 -> 133.0.3-1\n")
        self.assertEqual(len(pac_rows), 1)
        self.assertEqual(pac_rows[0]["AvailableVersion"], "133.0.3-1")

        fp_rows = us.parse_flatpak_updates("Obsidian\tmd.obsidian.Obsidian\t1.7.7\tstable\n", {"md.obsidian.Obsidian": "1.7.4"})
        self.assertEqual(len(fp_rows), 1)
        self.assertEqual(fp_rows[0]["CurrentVersion"], "1.7.4")

        snap_rows = us.parse_snap_refresh_list("Name  Version  Rev\ncode  1.96.0   175\n", {"code": "1.95.0"})
        self.assertEqual(len(snap_rows), 1)
        self.assertEqual(snap_rows[0]["AvailableVersion"], "1.96.0")

    def test_engineering_lock_html_sanitization_and_multi_os_fleet_merge(self) -> None:
        installed = [
            {"Name": "AutoCAD 2025", "Version": "25.0", "Publisher": "Autodesk", "PackageName": "autodesk.autocad", "Source": "Homebrew Cask"},
            {"Name": "COMSOL Multiphysics 6.2", "Version": "6.2", "Publisher": "COMSOL", "PackageName": "comsol", "Source": "dpkg/APT"},
            {"Name": "Ollama", "Version": "0.40.22", "Publisher": "Ollama", "PackageName": "ollama", "Source": "dpkg/APT"},
        ]
        suites = us.detect_sensitive_engineering_software(installed, ["zemax", "autodesk"])
        by_name = {s["Suite"]: s for s in suites}
        self.assertTrue(by_name["Autodesk / AutoCAD"]["AlreadyProtected"])
        self.assertFalse(by_name["COMSOL Multiphysics"]["AlreadyProtected"])

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            rep = {
                "SchemaVersion": 1,
                "UpdateScanVersion": us.UPDATESCAN_VERSION,
                "Platform": "linux",
                "OSRelease": "Linux 6.8 (x86_64)",
                "Timestamp": "2026-12-14T12:00:00+00:00",
                "ComputerName": "ubuntu-lab-01",
                "ExcludedKeywords": ["zemax", "autodesk"],
                "Counts": {"InstalledTotal": 3, "AutoUpgradable": 1, "ManualOrConfirm": 0, "Excluded": 0, "EngineeringSuitesUnprotected": 1},
                "EngineeringSuites": suites,
                "AppUpdates": [
                    {"Name": "Bad<script>alert(1)</script>", "CurrentVersion": "1.0", "AvailableVersion": "2.0", "Source": "APT", "Action": "自动升级", "Excluded": "否", "Url": "javascript:evil()", "Note": "ok"}
                ],
            }
            single_html = tmp_path / "single.html"
            us.render_html_report(rep, single_html)
            txt = single_html.read_text(encoding="utf-8")
            self.assertNotIn("<script>alert(1)</script>", txt)
            self.assertNotIn('href="javascript:', txt)

            # Multi-OS Fleet Merge (Windows + macOS + Linux)
            fleet_in = tmp_path / "fleet"
            fleet_in.mkdir()
            (fleet_in / "linux.json").write_text(json.dumps(rep), encoding="utf-8")
            (fleet_in / "mac.json").write_text(json.dumps({
                "SchemaVersion": 1, "Platform": "darwin", "OSRelease": "Darwin 24.1", "ComputerName": "mac-studio-02",
                "Timestamp": "2026-12-14T12:05:00+00:00",
                "Counts": {"InstalledTotal": 95, "AutoUpgradable": 2, "ManualOrConfirm": 1, "Excluded": 1, "EngineeringSuitesUnprotected": 0},
            }), encoding="utf-8")
            (fleet_in / "win.json").write_text(json.dumps({
                "SchemaVersion": 1, "Platform": "win32", "OSRelease": "Windows 11", "ComputerName": "win-optics-03",
                "Timestamp": "2026-12-14T12:06:00+00:00",
                "Counts": {"InstalledTotal": 402, "AutoUpgradable": 0, "DirectInstall": 1, "ManualOrConfirm": 8, "Excluded": 1, "EngineeringSuitesUnprotected": 0},
            }), encoding="utf-8")

            fleet_res = us.merge_fleet_reports(fleet_in, tmp_path / "FleetReport.html")
            self.assertEqual(fleet_res["Summary"]["TotalNodes"], 3)
            self.assertEqual(fleet_res["Summary"]["OSBreakdown"], {"Linux": 1, "macOS": 1, "Windows": 1})
            self.assertEqual(fleet_res["Summary"]["UnlockedEngineeringHosts"], ["ubuntu-lab-01"])

    def test_mcp_stdio_end_to_end_process(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            env = dict(**__import__("os").environ)
            env["UPDATESCAN_REPORT_ROOT"] = tmp
            env["UPDATESCAN_APPDATA_DIR"] = tmp
            proc = subprocess.Popen(
                [sys.executable, str(REPO_ROOT / "cross-platform" / "updatescan.py"), "--mcp"],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                env=env,
            )
            reqs = "\n".join([
                '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}',
                '{"jsonrpc":"2.0","method":"notifications/initialized"}',
                '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}',
                '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"get_update_overview","arguments":{}}}',
                '{"jsonrpc":"2.0","id":4,"method":"unknown/method","params":{}}',
            ]) + "\n"
            out_bytes, err_bytes = proc.communicate(reqs.encode("utf-8"), timeout=15)
            self.assertEqual(proc.returncode, 0)
            self.assertEqual(err_bytes.decode("utf-8", errors="replace"), "")
            lines = [l for l in out_bytes.decode("utf-8").splitlines() if l.strip()]
            self.assertEqual(len(lines), 4)
            r1 = json.loads(lines[0])
            self.assertEqual(r1["result"]["serverInfo"]["version"], us.UPDATESCAN_VERSION)
            r2 = json.loads(lines[1])
            self.assertEqual(len(r2["result"]["tools"]), 7)
            r3 = json.loads(lines[2])
            ov = json.loads(r3["result"]["content"][0]["text"])
            self.assertIn("hardwareProfile", ov)
            r4 = json.loads(lines[3])
            self.assertEqual(r4["error"]["code"], -32601)

    def test_hardware_profile_and_interactive_selection_and_html_checkboxes(self) -> None:
        hw = us.detect_hardware_profile()
        self.assertIn("Cpu", hw)
        self.assertIn("MemoryGB", hw)
        self.assertIn("DiskSummary", hw)
        self.assertEqual(us.parse_selection_indices("A", 4), [0, 1, 2, 3])
        self.assertEqual(us.parse_selection_indices("1, 3-4", 5), [0, 2, 3])
        self.assertEqual(us.parse_selection_indices("q", 5), [])
        self.assertEqual(
            us.build_upgrade_command({"Source": "Homebrew Cask", "PackageId": "visual-studio-code"}),
            ["brew", "upgrade", "--cask", "visual-studio-code"],
        )
        with tempfile.TemporaryDirectory() as tmp:
            html_out = Path(tmp) / "interactive.html"
            us.render_html_report({
                "UpdateScanVersion": us.UPDATESCAN_VERSION,
                "ComputerName": "test-node",
                "OSRelease": "Linux 6.8",
                "Timestamp": "2026-12-15T00:00:00Z",
                "Hardware": hw,
                "DriverSummary": {"LoadedDriverModules": 42, "Channel": "OS Kernel"},
                "Counts": {"InstalledTotal": 10, "AutoUpgradable": 1, "ManualOrConfirm": 0, "Excluded": 0},
                "AppUpdates": [
                    {"Name": "curl", "PackageId": "curl", "CurrentVersion": "8.5.0", "AvailableVersion": "8.6.0", "Source": "APT", "Action": "自动升级", "Excluded": "否", "Note": "ok"}
                ],
            }, html_out)
            txt = html_out.read_text(encoding="utf-8")
            self.assertIn("Hardware &amp; Driver Profile", txt)
            self.assertIn('class="upd-chk"', txt)
            self.assertIn("推荐勾选", txt)


if __name__ == "__main__":
    unittest.main()
