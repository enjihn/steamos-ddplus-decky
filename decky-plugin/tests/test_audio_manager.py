from __future__ import annotations

import getpass
import hashlib
import json
import os
import tempfile
import unittest
from pathlib import Path
from typing import Mapping, Optional, Sequence

from ddplus_manager import (
    CUSTOM_PROFILE_IDS,
    MANAGED_BEGIN,
    PROFILE_IDS,
    STOCK_PROFILE_IDS,
    DDPlusError,
    DDPlusManager,
    HDMIEndpoint,
    add_managed_block,
    parse_eld_text,
    remove_managed_block,
    render_asound_block,
    render_profile_set,
    render_wireplumber,
)


ELD_71 = """monitor_present 1
eld_valid 1
monitor_name Test Soundbar
speakers [0x4f] FL/FR LFE FC RL/RR RLC/RRC
sad0_coding_type [0x07] E-AC-3/DD+
sad0_channels 8
sad0_rates [0x1c0] 32000 44100 48000
"""


class FakeRunner:
    def __init__(self, wireplumber: Path) -> None:
        self.wireplumber = wireplumber
        self.active = "output:hdmi-surround71"
        self.default = "alsa_output.pci-0000_03_00.1.hdmi-surround71"
        self.restarts = 0
        self.fail_restart = False

    def _profiles(self) -> list[dict[str, object]]:
        ids = ["off", *STOCK_PROFILE_IDS]
        if self.wireplumber.exists():
            ids.extend(sorted(CUSTOM_PROFILE_IDS))
        return [
            {
                "name": profile,
                "description": profile,
                "available": "yes",
                "priority": 800,
            }
            for profile in sorted(ids)
        ]

    def _sink(self) -> str:
        return "alsa_output.pci-0000_03_00.1." + self.active.removeprefix("output:")

    def run(
        self,
        argv: Sequence[str],
        *,
        env: Optional[Mapping[str, str]] = None,
        user: Optional[str] = None,
        timeout: float = 15.0,
    ) -> str:
        del env, user, timeout
        args = list(argv)
        if args[:4] == ["pactl", "--format=json", "list", "cards"]:
            return json.dumps(
                [
                    {
                        "name": "alsa_card.pci-0000_03_00.1",
                        "properties": {"alsa.card": "0"},
                        "profiles": self._profiles(),
                        "active_profile": {"name": self.active},
                    }
                ]
            )
        if args[:4] == ["pactl", "--format=json", "list", "sinks"]:
            return json.dumps([{"name": self._sink()}])
        if args == ["pactl", "get-default-sink"]:
            return self.default + "\n"
        if args[:2] == ["pactl", "set-card-profile"]:
            self.active = args[3]
            return ""
        if args[:2] == ["pactl", "set-default-sink"]:
            self.default = args[2]
            return ""
        if args[:4] == ["systemctl", "--user", "restart", "pipewire.service"]:
            self.restarts += 1
            if self.fail_restart:
                self.fail_restart = False
                raise DDPlusError("injected audio restart failure")
            return ""
        if args[:4] == ["systemctl", "--user", "is-active", "--quiet"]:
            return ""
        if args and args[0].endswith("pcm-eac3-71-selftest"):
            return "PASS\n"
        raise AssertionError(f"unexpected command: {args}")


class DDPlusManagerTests(unittest.TestCase):
    def test_eld_requires_connected_eac3_48k_and_71_allocation(self) -> None:
        parsed = parse_eld_text(ELD_71)
        self.assertTrue(parsed.connected)
        self.assertTrue(parsed.supports_ddplus_51)
        self.assertTrue(parsed.supports_ddplus_71)
        self.assertEqual(parsed.max_ddplus_channels, 8)

        bad = parse_eld_text(ELD_71.replace("[0x4f]", "[0x0f]"))
        self.assertTrue(bad.supports_ddplus_51)
        self.assertFalse(bad.supports_ddplus_71)

        disconnected = parse_eld_text(ELD_71.replace("monitor_present 1", "monitor_present 0"))
        self.assertFalse(disconnected.supports_ddplus_51)
        self.assertFalse(disconnected.supports_ddplus_71)

    def test_generated_profile_is_additive_and_has_both_ddplus_modes(self) -> None:
        endpoint = HDMIEndpoint(
            endpoint_id="card0-device9",
            card_index=0,
            device_index=9,
            port_index=3,
            pipewire_card="alsa_card.pci-0000_03_00.1",
            monitor_name="Test",
            supports_ddplus_51=True,
            supports_ddplus_71=True,
        )
        profile = render_profile_set(endpoint)
        self.assertEqual(profile.count(".include /usr/share/alsa-card-profile/mixer/profile-sets/hdmi-ac3.conf"), 1)
        self.assertIn("[Profile output:hdmi-eac3-surround]", profile)
        self.assertIn("[Profile output:hdmi-eac3-surround71]", profile)
        self.assertIn("hw:%f,9", profile)
        self.assertIn("paths-output = hdmi-output-3", profile)
        wireplumber = render_wireplumber(endpoint, Path("/home/deck/profile.conf"))
        self.assertIn('device.name = "alsa_card.pci-0000_03_00.1"', wireplumber)
        self.assertEqual(wireplumber.count("device.profile-set ="), 1)

    def test_managed_alsa_block_round_trip_preserves_user_content(self) -> None:
        original = "# user setting\npcm.example { type null }\n"
        block = render_asound_block(Path("/home/deck/plugin.so"))
        combined = add_managed_block(original, block)
        self.assertIn(MANAGED_BEGIN, combined)
        self.assertEqual(remove_managed_block(combined, block), original)
        with self.assertRaises(DDPlusError):
            add_managed_block(combined, block)

    def test_install_switch_all_five_and_uninstall_preserve_stock(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            home = root / "home/deck"
            plugin = root / "plugin"
            state = root / "state"
            proc = root / "proc"
            os_release = root / "os-release"
            stock = root / "usr/share/alsa-card-profile/mixer/profile-sets/hdmi-ac3.conf"
            wireplumber = home / ".config/wireplumber/wireplumber.conf.d/99-steamos-ddplus-decky.conf"
            (proc / "asound/card0").mkdir(parents=True)
            (proc / "asound/card0/eld#0.9").write_text(ELD_71, encoding="utf-8")
            stock.parent.mkdir(parents=True)
            stock.write_text("# stock\n", encoding="utf-8")
            os_release.write_text("ID=steamos\n", encoding="utf-8")
            runtime = plugin / "payload/runtime"
            (runtime / "lib/alsa-lib").mkdir(parents=True)
            (runtime / "bin").mkdir(parents=True)
            files = {
                "lib/alsa-lib/libasound_module_pcm_steamos_eac3_71.so": b"plugin",
                "bin/pcm-eac3-71-selftest": b"selftest",
            }
            sums: dict[str, str] = {}
            for relative, contents in files.items():
                path = runtime / relative
                path.write_bytes(contents)
                if relative.startswith("bin/"):
                    path.chmod(0o755)
                sums[relative] = hashlib.sha256(contents).hexdigest()
            manifest = {
                "schema": 1,
                "runtime_version": "fixture-1",
                "files": sums,
                "symlinks": {},
            }
            (plugin / "payload/runtime-manifest.json").write_text(
                json.dumps(manifest), encoding="utf-8"
            )
            home.mkdir(parents=True)
            (home / ".asoundrc").write_text("# retained\n", encoding="utf-8")
            runner = FakeRunner(wireplumber)
            runner.active = "off"
            runner.default = "bluez_output.fixture"
            manager = DDPlusManager(
                plugin_dir=plugin,
                state_dir=state,
                deck_user=getpass.getuser(),
                deck_home=home,
                runner=runner,
                proc_root=proc,
                os_release_path=os_release,
                stock_profile_set=stock,
                machine="x86_64",
            )

            installed = manager.install("card0-device9")
            self.assertTrue(installed["installed"])
            self.assertEqual(runner.active, "off")
            self.assertEqual(runner.default, "bluez_output.fixture")
            self.assertTrue(wireplumber.is_file())
            self.assertEqual({item["id"] for item in installed["profiles"]}, set(PROFILE_IDS))

            committed_state = json.loads(manager.state_file.read_text(encoding="utf-8"))
            manager._write_json(
                manager.journal_file,
                {
                    "schema": 1,
                    "operation": "install",
                    "asound_before": "# retained\n",
                    "wireplumber_before": "",
                    "profile_before": "",
                    "endpoint": committed_state["endpoint"],
                },
            )
            self.assertTrue(manager.recover_pending())
            self.assertFalse(manager.journal_file.exists())
            self.assertTrue(manager.status()["installed"])

            for profile_id in PROFILE_IDS:
                selected = manager.select_profile(profile_id)
                self.assertEqual(selected["active_profile"], profile_id)

            removed = manager.uninstall()
            self.assertFalse(removed["installed"])
            self.assertFalse(wireplumber.exists())
            self.assertFalse(manager.profile_path.exists())
            self.assertEqual((home / ".asoundrc").read_text(encoding="utf-8"), "# retained\n")
            self.assertGreaterEqual(runner.restarts, 2)
            self.assertTrue(set(STOCK_PROFILE_IDS).issubset({item["id"] for item in removed["profiles"]}))

    def test_failed_install_restores_exact_user_files(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            home = root / "home/deck"
            plugin = root / "plugin"
            state = root / "state"
            proc = root / "proc"
            os_release = root / "os-release"
            stock = root / "stock/hdmi-ac3.conf"
            wireplumber = home / ".config/wireplumber/wireplumber.conf.d/99-steamos-ddplus-decky.conf"
            (proc / "asound/card0").mkdir(parents=True)
            (proc / "asound/card0/eld#0.9").write_text(ELD_71, encoding="utf-8")
            stock.parent.mkdir(parents=True)
            stock.write_text("# stock\n", encoding="utf-8")
            os_release.write_text("ID=steamos\n", encoding="utf-8")
            runtime = plugin / "payload/runtime"
            (runtime / "lib/alsa-lib").mkdir(parents=True)
            (runtime / "bin").mkdir(parents=True)
            plugin_binary = runtime / "lib/alsa-lib/libasound_module_pcm_steamos_eac3_71.so"
            selftest = runtime / "bin/pcm-eac3-71-selftest"
            plugin_binary.write_bytes(b"plugin")
            selftest.write_bytes(b"selftest")
            selftest.chmod(0o755)
            (plugin / "payload/runtime-manifest.json").write_text(
                json.dumps(
                    {
                        "schema": 1,
                        "runtime_version": "fixture-1",
                        "files": {
                            "lib/alsa-lib/libasound_module_pcm_steamos_eac3_71.so": hashlib.sha256(b"plugin").hexdigest(),
                            "bin/pcm-eac3-71-selftest": hashlib.sha256(b"selftest").hexdigest(),
                        },
                        "symlinks": {},
                    }
                ),
                encoding="utf-8",
            )
            home.mkdir(parents=True)
            original = "# exact user file\npcm.keep { type null }\n"
            (home / ".asoundrc").write_text(original, encoding="utf-8")
            runner = FakeRunner(wireplumber)
            runner.fail_restart = True
            manager = DDPlusManager(
                plugin_dir=plugin,
                state_dir=state,
                deck_user=getpass.getuser(),
                deck_home=home,
                runner=runner,
                proc_root=proc,
                os_release_path=os_release,
                stock_profile_set=stock,
                machine="x86_64",
            )
            with self.assertRaises(DDPlusError):
                manager.install("card0-device9")
            self.assertEqual((home / ".asoundrc").read_text(encoding="utf-8"), original)
            self.assertFalse(wireplumber.exists())
            self.assertFalse(manager.state_file.exists())
            self.assertFalse(manager.journal_file.exists())


if __name__ == "__main__":
    unittest.main()
