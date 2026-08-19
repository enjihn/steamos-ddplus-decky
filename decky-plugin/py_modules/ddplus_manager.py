"""Transactional user-local SteamOS DD+ profile manager.

The manager never writes below /usr.  It composes Valve's stock HDMI profile
set with two additional profiles, installs a checksummed ALSA plugin runtime in
the Decky user's home, and can remove only the exact files/blocks it owns.
"""

from __future__ import annotations

import fcntl
import hashlib
import json
import os
import platform
import pwd
import re
import shutil
import subprocess
import tempfile
import time
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Any, Iterable, Mapping, Optional, Protocol, Sequence


PLUGIN_VERSION = "1.0.0-beta.1"
STATE_SCHEMA = 1
MANAGED_BEGIN = "# BEGIN steamos-ddplus-decky managed block v1"
MANAGED_END = "# END steamos-ddplus-decky managed block v1"
STOCK_PROFILE_SET = Path(
    "/usr/share/alsa-card-profile/mixer/profile-sets/hdmi-ac3.conf"
)
WIREPLUMBER_RELATIVE = Path(
    ".config/wireplumber/wireplumber.conf.d/99-steamos-ddplus-decky.conf"
)
PROFILE_IDS = (
    "output:hdmi-stereo",
    "output:hdmi-surround",
    "output:hdmi-surround71",
    "output:hdmi-eac3-surround",
    "output:hdmi-eac3-surround71",
)
PROFILE_LABELS = {
    "output:hdmi-stereo": "Stereo (stock)",
    "output:hdmi-surround": "5.1 LPCM (stock)",
    "output:hdmi-surround71": "7.1 LPCM (stock)",
    "output:hdmi-eac3-surround": "Dolby Digital Plus 5.1",
    "output:hdmi-eac3-surround71": "Dolby Digital Plus 7.1",
}
CUSTOM_PROFILE_IDS = frozenset(PROFILE_IDS[-2:])
STOCK_PROFILE_IDS = frozenset(PROFILE_IDS[:3])


class DDPlusError(RuntimeError):
    """An expected, user-facing validation or transaction failure."""


class Runner(Protocol):
    def run(
        self,
        argv: Sequence[str],
        *,
        env: Optional[Mapping[str, str]] = None,
        user: Optional[str] = None,
        timeout: float = 15.0,
    ) -> str: ...


class SubprocessRunner:
    def run(
        self,
        argv: Sequence[str],
        *,
        env: Optional[Mapping[str, str]] = None,
        user: Optional[str] = None,
        timeout: float = 15.0,
    ) -> str:
        command = list(argv)
        child_env = os.environ.copy()
        if env:
            child_env.update(env)
        if user and os.geteuid() == 0 and user != "root":
            env_args = [f"{key}={value}" for key, value in sorted((env or {}).items())]
            command = ["runuser", "-u", user, "--", "env", *env_args, *command]
            child_env = os.environ.copy()
        try:
            completed = subprocess.run(
                command,
                check=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                env=child_env,
                timeout=timeout,
            )
        except (OSError, subprocess.SubprocessError) as error:
            detail = getattr(error, "stderr", "") or str(error)
            raise DDPlusError(f"command failed: {argv[0]}: {detail.strip()}") from error
        return completed.stdout


@dataclass(frozen=True)
class EldCapabilities:
    monitor_name: str
    connected: bool
    supports_ddplus_51: bool
    supports_ddplus_71: bool
    max_ddplus_channels: int
    speaker_mask: int


@dataclass(frozen=True)
class HDMIEndpoint:
    endpoint_id: str
    card_index: int
    device_index: int
    port_index: int
    pipewire_card: str
    monitor_name: str
    supports_ddplus_51: bool
    supports_ddplus_71: bool

    @property
    def output_prefix(self) -> str:
        if not self.pipewire_card.startswith("alsa_card."):
            raise DDPlusError("unexpected PipeWire card name")
        return "alsa_output." + self.pipewire_card.removeprefix("alsa_card.")

    def sink_for_profile(self, profile_id: str) -> str:
        if profile_id not in PROFILE_IDS:
            raise DDPlusError(f"unsupported profile: {profile_id}")
        return f"{self.output_prefix}.{profile_id.removeprefix('output:')}"


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def _parse_int_token(value: str) -> int:
    match = re.search(r"0[xX]([0-9a-fA-F]+)", value)
    if match:
        return int(match.group(1), 16)
    match = re.search(r"\b([0-9]+)\b", value)
    return int(match.group(1)) if match else 0


def parse_eld_text(contents: str) -> EldCapabilities:
    values: dict[str, str] = {}
    for raw in contents.splitlines():
        line = raw.strip()
        if not line:
            continue
        key, _, value = line.partition(" ")
        values[key] = value.strip()

    connected = values.get("monitor_present") == "1" and values.get("eld_valid") == "1"
    max_channels = 0
    supports_48k = False
    for key, value in values.items():
        match = re.fullmatch(r"sad([0-9]+)_coding_type", key)
        if not match or "E-AC-3/DD+" not in value:
            continue
        sad = match.group(1)
        channels = _parse_int_token(values.get(f"sad{sad}_channels", ""))
        rates = values.get(f"sad{sad}_rates", "")
        rate_48 = re.search(r"(?:^|\s)48000(?:\s|$)", rates) is not None
        if rate_48:
            supports_48k = True
            max_channels = max(max_channels, channels)

    speaker_value = values.get("speakers", "")
    speaker_mask = _parse_int_token(speaker_value)
    supports_51 = connected and supports_48k and max_channels >= 6
    # Match the encoder's live ELD rule: an absent allocation is allowed only
    # after the E-AC-3 SAD itself proves eight channels. A present allocation
    # must contain the accepted 0x4f 7.1 positions.
    supports_71 = (
        connected
        and supports_48k
        and max_channels >= 8
        and (speaker_mask == 0 or (speaker_mask & 0x4F) == 0x4F)
    )
    return EldCapabilities(
        monitor_name=values.get("monitor_name", "Unknown HDMI display").strip() or "Unknown HDMI display",
        connected=connected,
        supports_ddplus_51=supports_51,
        supports_ddplus_71=supports_71,
        max_ddplus_channels=max_channels,
        speaker_mask=speaker_mask,
    )


def _card_index(card: Mapping[str, Any]) -> Optional[int]:
    properties = card.get("properties", {})
    if not isinstance(properties, Mapping):
        return None
    value = properties.get("alsa.card")
    try:
        return int(str(value))
    except (TypeError, ValueError):
        return None


def parse_pactl_cards(contents: str) -> list[dict[str, Any]]:
    try:
        value = json.loads(contents)
    except json.JSONDecodeError as error:
        raise DDPlusError(f"pactl returned invalid JSON: {error}") from error
    if not isinstance(value, list) or any(not isinstance(item, dict) for item in value):
        raise DDPlusError("pactl card response has an unexpected shape")
    return value


def card_profiles(card: Mapping[str, Any]) -> dict[str, dict[str, Any]]:
    raw = card.get("profiles", [])
    result: dict[str, dict[str, Any]] = {}
    if isinstance(raw, Mapping):
        iterable: Iterable[tuple[str, Any]] = raw.items()
    elif isinstance(raw, list):
        iterable = ((str(item.get("name", "")), item) for item in raw if isinstance(item, Mapping))
    else:
        return result
    for name, item in iterable:
        if not name:
            continue
        data = dict(item) if isinstance(item, Mapping) else {}
        data.setdefault("name", name)
        result[name] = data
    return result


def active_profile(card: Mapping[str, Any]) -> Optional[str]:
    value = card.get("active_profile")
    if isinstance(value, str):
        return value
    if isinstance(value, Mapping) and isinstance(value.get("name"), str):
        return str(value["name"])
    return None


def profile_available(profile: Mapping[str, Any]) -> bool:
    value = profile.get("available", profile.get("availability", "yes"))
    return str(value).lower() not in {"no", "false", "0", "not available"}


def hdmi_port_index(device_index: int) -> int:
    conventional = {3: 0, 7: 1, 8: 2, 9: 3}
    if device_index in conventional:
        return conventional[device_index]
    if 3 <= device_index <= 32:
        return device_index - 3
    raise DDPlusError(f"unsupported HDMI PCM device index: {device_index}")


def render_asound_block(plugin_path: Path) -> str:
    escaped = _alsa_quote_path(plugin_path)
    return f"""{MANAGED_BEGIN}
pcm_type.steamos_eac3_impl {{
    lib \"{escaped}\"
    open \"_snd_pcm_steamos_eac3_open\"
}}

pcm.steamos_eac3 {{
    @args [ CARD DEVICE SLAVE RATE BITRATE CHANNELS ]
    @args.CARD {{ type integer default 0 }}
    @args.DEVICE {{ type integer default 3 }}
    @args.SLAVE {{ type string }}
    @args.RATE {{ type integer default 48000 }}
    @args.BITRATE {{ type integer default 768 }}
    @args.CHANNELS {{ type integer default 6 }}
    type steamos_eac3_impl
    card $CARD
    device $DEVICE
    slavepcm $SLAVE
    rate $RATE
    bitrate $BITRATE
    channels $CHANNELS
}}

pcm_type.steamos_eac3_7_1_impl {{
    lib \"{escaped}\"
    open \"_snd_pcm_steamos_eac3_7_1_open\"
}}

pcm.steamos_eac3_7_1 {{
    @args [ CARD DEVICE SLAVE RATE BASE_BITRATE DEPENDENT_BITRATE CHANNELS ]
    @args.CARD {{ type integer default 0 }}
    @args.DEVICE {{ type integer default 3 }}
    @args.SLAVE {{ type string }}
    @args.RATE {{ type integer default 48000 }}
    @args.BASE_BITRATE {{ type integer default 768 }}
    @args.DEPENDENT_BITRATE {{ type integer default 512 }}
    @args.CHANNELS {{ type integer default 8 }}
    type steamos_eac3_7_1_impl
    card $CARD
    device $DEVICE
    slavepcm $SLAVE
    rate $RATE
    base_bitrate $BASE_BITRATE
    dependent_bitrate $DEPENDENT_BITRATE
    channels $CHANNELS
}}
{MANAGED_END}
"""


def render_profile_set(endpoint: HDMIEndpoint) -> str:
    device = endpoint.device_index
    port = endpoint.port_index
    return f"""# Generated by SteamOS DD+ Decky. Valve's stock set remains authoritative.
.include {STOCK_PROFILE_SET}

[Mapping hdmi-eac3-surround]
description = Digital Surround 5.1 (HDMI/eARC, Dolby Digital Plus)
device-strings = plug:{{SLAVE=\"steamos_eac3:%f,{device},'hw:%f,{device}',48000,768,6\"}}
paths-output = hdmi-output-{port}
channel-map = front-left,front-right,rear-left,rear-right,front-center,lfe
priority = 8
direction = output
exact-channels = yes

[Profile output:hdmi-eac3-surround]
description = Digital Surround 5.1 (HDMI/eARC, Dolby Digital Plus)
output-mappings = hdmi-eac3-surround
priority = 800
skip-probe = yes

[Mapping hdmi-eac3-surround71]
description = Digital Surround 7.1 (HDMI/eARC, Dolby Digital Plus)
device-strings = plug:{{SLAVE=\"steamos_eac3_7_1:%f,{device},'hw:%f,{device}',48000,768,512,8\"}}
paths-output = hdmi-output-{port}
channel-map = front-left,front-right,rear-left,rear-right,front-center,lfe,side-left,side-right
priority = 8
direction = output
exact-channels = yes

[Profile output:hdmi-eac3-surround71]
description = Digital Surround 7.1 (HDMI/eARC, Dolby Digital Plus)
output-mappings = hdmi-eac3-surround71
priority = 800
skip-probe = yes
"""


def render_wireplumber(endpoint: HDMIEndpoint, profile_path: Path) -> str:
    profile = _lua_quote_path(profile_path)
    return f"""# Generated by SteamOS DD+ Decky. No stock rule or module is replaced.
monitor.alsa.rules = [
  {{
    matches = [ {{ device.name = \"{endpoint.pipewire_card}\" }} ]
    actions = {{
      update-props = {{ device.profile-set = \"{profile}\" }}
    }}
  }}
  {{
    matches = [ {{ node.name = \"{endpoint.sink_for_profile(PROFILE_IDS[3])}\" }} ]
    actions = {{ update-props = {{
      api.alsa.start-delay = 1536
      api.alsa.headroom = 2048
    }} }}
  }}
  {{
    matches = [ {{ node.name = \"{endpoint.sink_for_profile(PROFILE_IDS[4])}\" }} ]
    actions = {{ update-props = {{
      api.alsa.start-delay = 1536
      api.alsa.headroom = 2048
    }} }}
  }}
]
"""


def _alsa_quote_path(path: Path) -> str:
    text = str(path)
    if not text.startswith("/") or any(char in text for char in ('"', "\n", "\r")):
        raise DDPlusError("unsafe ALSA plugin path")
    return text.replace("\\", "\\\\")


def _lua_quote_path(path: Path) -> str:
    text = str(path)
    if not text.startswith("/") or any(char in text for char in ('"', "\n", "\r", "\\")):
        raise DDPlusError("unsafe WirePlumber profile path")
    return text


def add_managed_block(existing: str, block: str) -> str:
    if MANAGED_BEGIN in existing or MANAGED_END in existing:
        raise DDPlusError("the ALSA configuration already contains SteamOS DD+ markers")
    if re.search(r"^\s*(pcm_type|pcm)\.steamos_eac3(?:_7_1)?(?:_impl)?\b", existing, re.MULTILINE):
        raise DDPlusError("an unmanaged steamos_eac3 ALSA definition already exists")
    prefix = existing
    if prefix and not prefix.endswith("\n"):
        prefix += "\n"
    if prefix and not prefix.endswith("\n\n"):
        prefix += "\n"
    return prefix + block


def remove_managed_block(existing: str, expected_block: str) -> str:
    begin_count = existing.count(MANAGED_BEGIN)
    end_count = existing.count(MANAGED_END)
    if begin_count != 1 or end_count != 1:
        raise DDPlusError("the managed ALSA block is missing or malformed")
    start = existing.index(MANAGED_BEGIN)
    finish = existing.index(MANAGED_END, start) + len(MANAGED_END)
    if finish < len(existing) and existing[finish] == "\n":
        finish += 1
    actual = existing[start:finish]
    normalized_expected = expected_block if expected_block.endswith("\n") else expected_block + "\n"
    if actual != normalized_expected:
        raise DDPlusError("the managed ALSA block was modified; refusing removal")
    before = existing[:start]
    after = existing[finish:]
    if before.endswith("\n\n") and not after:
        before = before[:-1]
    return before + after


class DDPlusManager:
    def __init__(
        self,
        *,
        plugin_dir: Path,
        state_dir: Path,
        deck_user: str,
        deck_home: Path,
        runner: Optional[Runner] = None,
        proc_root: Path = Path("/proc"),
        os_release_path: Path = Path("/etc/os-release"),
        stock_profile_set: Path = STOCK_PROFILE_SET,
        machine: Optional[str] = None,
    ) -> None:
        self.plugin_dir = plugin_dir.resolve()
        self.state_dir = state_dir.resolve()
        self.deck_user = deck_user
        self.deck_home = deck_home.resolve()
        self.runner = runner or SubprocessRunner()
        self.proc_root = proc_root
        self.os_release_path = os_release_path
        self.stock_profile_set = stock_profile_set
        self.machine = machine or platform.machine()
        self.payload_dir = self.plugin_dir / "payload" / "runtime"
        self.payload_manifest = self.plugin_dir / "payload" / "runtime-manifest.json"
        self.install_base = self.deck_home / ".local/share/steamos-ddplus-decky"
        self.current_link = self.install_base / "current"
        self.profile_path = self.install_base / "generated/hdmi-ddplus-decky.conf"
        self.asoundrc = self.deck_home / ".asoundrc"
        self.wireplumber_path = self.deck_home / WIREPLUMBER_RELATIVE
        self.state_file = self.state_dir / "install-state.json"
        self.journal_file = self.state_dir / "transaction.json"
        self.lock_file = self.state_dir / "transaction.lock"
        self._validate_fixed_paths()

    def _validate_fixed_paths(self) -> None:
        if self.deck_home == Path("/") or not self.deck_home.is_absolute():
            raise DDPlusError("unsafe Decky user home")
        for path in (
            self.install_base,
            self.current_link,
            self.profile_path,
            self.asoundrc,
            self.wireplumber_path,
        ):
            try:
                path.relative_to(self.deck_home)
            except ValueError as error:
                raise DDPlusError(f"managed path escapes the Decky user home: {path}") from error

    def _user_env(self) -> dict[str, str]:
        try:
            uid = pwd.getpwnam(self.deck_user).pw_uid
        except KeyError:
            uid = os.getuid()
        runtime = f"/run/user/{uid}"
        return {
            "HOME": str(self.deck_home),
            "USER": self.deck_user,
            "LOGNAME": self.deck_user,
            "XDG_RUNTIME_DIR": runtime,
            "DBUS_SESSION_BUS_ADDRESS": f"unix:path={runtime}/bus",
            "PULSE_SERVER": f"unix:{runtime}/pulse/native",
        }

    def _user_run(self, argv: Sequence[str], *, timeout: float = 15.0) -> str:
        return self.runner.run(
            argv,
            env=self._user_env(),
            user=self.deck_user,
            timeout=timeout,
        )

    def _pactl_cards(self) -> list[dict[str, Any]]:
        return parse_pactl_cards(
            self._user_run(["pactl", "--format=json", "list", "cards"])
        )

    def discover_endpoints(self) -> list[HDMIEndpoint]:
        cards = self._pactl_cards()
        card_by_index = {
            index: card
            for card in cards
            if (index := _card_index(card)) is not None
        }
        endpoints: list[HDMIEndpoint] = []
        asound = self.proc_root / "asound"
        for eld_path in sorted(asound.glob("card*/eld#*.*")):
            card_match = re.fullmatch(r"card([0-9]+)", eld_path.parent.name)
            device_match = re.fullmatch(r"eld#[0-9]+\.([0-9]+)", eld_path.name)
            if not card_match or not device_match:
                continue
            try:
                capabilities = parse_eld_text(eld_path.read_text(encoding="utf-8"))
            except OSError:
                # HDMI hotplug can remove an ELD between glob and read.
                continue
            if not capabilities.supports_ddplus_51:
                continue
            card_index = int(card_match.group(1))
            device_index = int(device_match.group(1))
            card = card_by_index.get(card_index)
            if card is None or not isinstance(card.get("name"), str):
                continue
            pipewire_card = str(card["name"])
            if not pipewire_card.startswith("alsa_card."):
                continue
            endpoint_id = f"card{card_index}-device{device_index}"
            endpoints.append(
                HDMIEndpoint(
                    endpoint_id=endpoint_id,
                    card_index=card_index,
                    device_index=device_index,
                    port_index=hdmi_port_index(device_index),
                    pipewire_card=pipewire_card,
                    monitor_name=capabilities.monitor_name,
                    supports_ddplus_51=capabilities.supports_ddplus_51,
                    supports_ddplus_71=capabilities.supports_ddplus_71,
                )
            )
        return endpoints

    def compatibility_error(self) -> Optional[str]:
        if self.machine.lower() not in {"x86_64", "amd64"}:
            return "only x86_64 SteamOS systems are supported"
        try:
            os_release = self.os_release_path.read_text(encoding="utf-8")
        except OSError as error:
            return f"cannot read SteamOS identity: {error}"
        if not re.search(r"^ID=['\"]?steamos['\"]?$", os_release, re.MULTILINE):
            return "this release is limited to SteamOS"
        if not self.stock_profile_set.is_file():
            return f"Valve stock HDMI profile set is missing: {self.stock_profile_set}"
        return None

    def _target_card(self, endpoint: HDMIEndpoint) -> dict[str, Any]:
        for card in self._pactl_cards():
            if card.get("name") == endpoint.pipewire_card:
                return card
        raise DDPlusError("the selected HDMI card is no longer present")

    def _default_sink(self) -> str:
        return self._user_run(["pactl", "get-default-sink"]).strip()

    def _sink_names(self) -> set[str]:
        output = self._user_run(["pactl", "--format=json", "list", "sinks"])
        try:
            value = json.loads(output)
        except json.JSONDecodeError as error:
            raise DDPlusError("pactl sink response is invalid") from error
        if not isinstance(value, list):
            raise DDPlusError("pactl sink response has an unexpected shape")
        return {
            str(item["name"])
            for item in value
            if isinstance(item, Mapping) and isinstance(item.get("name"), str)
        }

    def _installed_state(self) -> Optional[dict[str, Any]]:
        if not self.state_file.exists():
            return None
        try:
            state = json.loads(self.state_file.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as error:
            raise DDPlusError(f"installed state is unreadable: {error}") from error
        if not isinstance(state, dict) or state.get("schema") != STATE_SCHEMA:
            raise DDPlusError("installed state has an unsupported schema")
        return state

    def _endpoint_from_state(self, state: Mapping[str, Any]) -> HDMIEndpoint:
        raw = state.get("endpoint")
        if not isinstance(raw, Mapping):
            raise DDPlusError("installed state has no endpoint")
        try:
            endpoint = HDMIEndpoint(
                endpoint_id=str(raw["endpoint_id"]),
                card_index=int(raw["card_index"]),
                device_index=int(raw["device_index"]),
                port_index=int(raw["port_index"]),
                pipewire_card=str(raw["pipewire_card"]),
                monitor_name=str(raw["monitor_name"]),
                supports_ddplus_51=bool(raw["supports_ddplus_51"]),
                supports_ddplus_71=bool(raw["supports_ddplus_71"]),
            )
        except (KeyError, TypeError, ValueError) as error:
            raise DDPlusError("installed endpoint state is malformed") from error
        if endpoint.endpoint_id != f"card{endpoint.card_index}-device{endpoint.device_index}":
            raise DDPlusError("installed endpoint identity is inconsistent")
        return endpoint

    def _verify_owned_files(self, state: Mapping[str, Any]) -> None:
        expected = {
            self.profile_path: state.get("profile_sha256"),
            self.wireplumber_path: state.get("wireplumber_sha256"),
        }
        for path, digest in expected.items():
            if not isinstance(digest, str) or not path.is_file() or path.is_symlink():
                raise DDPlusError(f"managed file is missing or unsafe: {path}")
            if sha256_file(path) != digest:
                raise DDPlusError(f"managed file was modified: {path}")
        block = state.get("asound_block")
        if not isinstance(block, str):
            raise DDPlusError("installed state has no ALSA block")
        contents = self.asoundrc.read_text(encoding="utf-8") if self.asoundrc.exists() else ""
        if block not in contents:
            raise DDPlusError("managed ALSA block is missing or modified")

    def _profile_status(self, endpoint: HDMIEndpoint) -> tuple[list[dict[str, Any]], Optional[str]]:
        card = self._target_card(endpoint)
        profiles = card_profiles(card)
        current = active_profile(card)
        result = []
        for profile_id in PROFILE_IDS:
            entry = profiles.get(profile_id)
            result.append(
                {
                    "id": profile_id,
                    "label": PROFILE_LABELS[profile_id],
                    "stock": profile_id in STOCK_PROFILE_IDS,
                    "available": entry is not None and profile_available(entry),
                    "active": current == profile_id,
                }
            )
        return result, current

    def status(self) -> dict[str, Any]:
        error = self.compatibility_error()
        if self.journal_file.exists():
            error = "an interrupted audio transaction requires recovery"
        endpoints: list[HDMIEndpoint] = []
        try:
            if error is None:
                endpoints = self.discover_endpoints()
        except DDPlusError as discovery_error:
            error = str(discovery_error)
        state: Optional[dict[str, Any]] = None
        installed = False
        endpoint: Optional[HDMIEndpoint] = None
        profiles: list[dict[str, Any]] = []
        active: Optional[str] = None
        try:
            state = self._installed_state()
            if state is not None:
                self._verify_owned_files(state)
                endpoint = self._endpoint_from_state(state)
                installed = True
            elif len(endpoints) == 1:
                endpoint = endpoints[0]
            if endpoint is not None:
                profiles, active = self._profile_status(endpoint)
        except DDPlusError as state_error:
            error = str(state_error)
        return {
            "version": PLUGIN_VERSION,
            "installed": installed,
            "compatibility_error": error,
            "endpoint": asdict(endpoint) if endpoint else None,
            "endpoints": [asdict(item) for item in endpoints],
            "profiles": profiles,
            "active_profile": active,
            "default_sink": self._safe_default_sink(),
            "restart_required": False,
        }

    def _safe_default_sink(self) -> Optional[str]:
        try:
            return self._default_sink()
        except DDPlusError:
            return None

    def _validate_payload(self) -> tuple[str, dict[str, Any]]:
        try:
            manifest = json.loads(self.payload_manifest.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as error:
            raise DDPlusError(f"runtime payload manifest is unavailable: {error}") from error
        if not isinstance(manifest, dict) or manifest.get("schema") != 1:
            raise DDPlusError("runtime payload manifest has an unsupported schema")
        version = manifest.get("runtime_version")
        files = manifest.get("files")
        links = manifest.get("symlinks", {})
        if not isinstance(version, str) or not re.fullmatch(r"[0-9A-Za-z][0-9A-Za-z._-]*", version):
            raise DDPlusError("runtime payload version is invalid")
        if not isinstance(files, Mapping) or not isinstance(links, Mapping):
            raise DDPlusError("runtime payload manifest is malformed")
        for relative, digest in files.items():
            if not _safe_relative(str(relative)) or not re.fullmatch(r"[0-9a-f]{64}", str(digest)):
                raise DDPlusError("runtime payload manifest contains an unsafe file record")
            path = self.payload_dir / str(relative)
            if not path.is_file() or path.is_symlink() or sha256_file(path) != digest:
                raise DDPlusError(f"runtime payload checksum failed: {relative}")
        for relative, target in links.items():
            if not _safe_relative(str(relative)) or not isinstance(target, str):
                raise DDPlusError("runtime payload manifest contains an unsafe symlink record")
            path = self.payload_dir / str(relative)
            if not path.is_symlink() or os.readlink(path) != target:
                raise DDPlusError(f"runtime payload symlink failed: {relative}")
            resolved = path.resolve()
            try:
                resolved.relative_to(self.payload_dir.resolve())
            except ValueError as error:
                raise DDPlusError(f"runtime payload symlink escapes: {relative}") from error
        return version, manifest

    def _publish_release(self, version: str) -> Path:
        release = self.install_base / "releases" / version
        if release.exists():
            self._verify_release_against_payload(release)
        else:
            release.parent.mkdir(parents=True, exist_ok=True)
            stage = Path(tempfile.mkdtemp(prefix=".release-", dir=release.parent))
            try:
                shutil.copytree(self.payload_dir, stage, dirs_exist_ok=True, symlinks=True)
                self._verify_release_against_payload(stage)
                os.replace(stage, release)
            finally:
                if stage.exists():
                    shutil.rmtree(stage)
        self._chown_tree(release)
        self.install_base.mkdir(parents=True, exist_ok=True)
        temporary = self.install_base / f".current-{os.getpid()}"
        if temporary.exists() or temporary.is_symlink():
            temporary.unlink()
        temporary.symlink_to(Path("releases") / version)
        os.replace(temporary, self.current_link)
        return release

    def _verify_release_against_payload(self, release: Path) -> None:
        manifest = json.loads(self.payload_manifest.read_text(encoding="utf-8"))
        for relative, digest in manifest["files"].items():
            path = release / relative
            if not path.is_file() or path.is_symlink() or sha256_file(path) != digest:
                raise DDPlusError(f"installed runtime differs from payload: {relative}")
        for relative, target in manifest.get("symlinks", {}).items():
            path = release / relative
            if not path.is_symlink() or os.readlink(path) != target:
                raise DDPlusError(f"installed runtime symlink differs: {relative}")

    def _chown_tree(self, root: Path) -> None:
        try:
            account = pwd.getpwnam(self.deck_user)
        except KeyError:
            return
        for path in [root, *root.rglob("*")]:
            try:
                os.chown(path, account.pw_uid, account.pw_gid, follow_symlinks=False)
            except PermissionError as error:
                raise DDPlusError(f"cannot assign runtime ownership: {path}") from error

    def _atomic_write_user(self, path: Path, contents: str, mode: int = 0o644) -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        fd, temporary_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
        temporary = Path(temporary_name)
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as output:
                output.write(contents)
                output.flush()
                os.fsync(output.fileno())
            os.chmod(temporary, mode)
            try:
                account = pwd.getpwnam(self.deck_user)
                os.chown(temporary, account.pw_uid, account.pw_gid)
            except KeyError:
                pass
            os.replace(temporary, path)
        finally:
            if temporary.exists():
                temporary.unlink()

    def _write_json(self, path: Path, value: Mapping[str, Any], mode: int = 0o600) -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        encoded = json.dumps(value, indent=2, sort_keys=True) + "\n"
        fd, temporary_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
        temporary = Path(temporary_name)
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as output:
                output.write(encoded)
                output.flush()
                os.fsync(output.fileno())
            os.chmod(temporary, mode)
            os.replace(temporary, path)
        finally:
            if temporary.exists():
                temporary.unlink()

    def _restart_audio(self) -> None:
        units = ["pipewire.service", "wireplumber.service", "pipewire-pulse.service"]
        self._user_run(["systemctl", "--user", "restart", *units], timeout=30.0)
        deadline = time.monotonic() + 12.0
        last_error = "audio services did not become ready"
        while time.monotonic() < deadline:
            try:
                self._user_run(["systemctl", "--user", "is-active", "--quiet", *units])
                self._pactl_cards()
                return
            except DDPlusError as error:
                last_error = str(error)
                time.sleep(0.1)
        raise DDPlusError(last_error)

    def _select(self, endpoint: HDMIEndpoint, profile_id: str) -> None:
        if profile_id not in PROFILE_IDS:
            raise DDPlusError("the requested profile is not one of the five managed choices")
        card = self._target_card(endpoint)
        available = card_profiles(card).get(profile_id)
        if available is None or not profile_available(available):
            raise DDPlusError(f"profile is not available on this HDMI link: {PROFILE_LABELS[profile_id]}")
        previous_profile = active_profile(card)
        previous_default = self._default_sink()
        try:
            self._user_run(["pactl", "set-card-profile", endpoint.pipewire_card, profile_id])
            expected_sink = endpoint.sink_for_profile(profile_id)
            deadline = time.monotonic() + 10.0
            while time.monotonic() < deadline:
                current = active_profile(self._target_card(endpoint))
                if current == profile_id and expected_sink in self._sink_names():
                    self._user_run(["pactl", "set-default-sink", expected_sink])
                    return
                time.sleep(0.1)
            raise DDPlusError("the selected profile did not create its expected sink")
        except DDPlusError:
            if previous_profile:
                try:
                    self._user_run(
                        ["pactl", "set-card-profile", endpoint.pipewire_card, previous_profile]
                    )
                    if previous_default in self._sink_names():
                        self._user_run(["pactl", "set-default-sink", previous_default])
                except DDPlusError:
                    pass
            raise

    def _restore_choice(
        self, endpoint: HDMIEndpoint, previous_profile: Optional[str], previous_default: str
    ) -> None:
        profiles = card_profiles(self._target_card(endpoint))
        desired = (
            previous_profile
            if previous_profile in profiles and profile_available(profiles[previous_profile])
            else PROFILE_IDS[0]
        )
        self._user_run(["pactl", "set-card-profile", endpoint.pipewire_card, desired])
        deadline = time.monotonic() + 10.0
        while time.monotonic() < deadline:
            if active_profile(self._target_card(endpoint)) == desired:
                break
            time.sleep(0.1)
        else:
            raise DDPlusError(f"could not restore the previous HDMI profile: {desired}")
        if previous_default and previous_default in self._sink_names():
            self._user_run(["pactl", "set-default-sink", previous_default])

    def install(self, endpoint_id: str) -> dict[str, Any]:
        self.state_dir.mkdir(parents=True, exist_ok=True)
        with self.lock_file.open("a+") as lock:
            fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
            if self.journal_file.exists():
                raise DDPlusError("recover the interrupted transaction before installing")
            error = self.compatibility_error()
            if error:
                raise DDPlusError(error)
            endpoints = {item.endpoint_id: item for item in self.discover_endpoints()}
            endpoint = endpoints.get(endpoint_id)
            if endpoint is None:
                raise DDPlusError("the selected HDMI/eARC endpoint is no longer available")
            if not endpoint.supports_ddplus_71:
                raise DDPlusError("the selected endpoint does not advertise DD+ 7.1")
            version, _ = self._validate_payload()
            state = self._installed_state()
            if state is not None:
                self._verify_owned_files(state)
                current_endpoint = self._endpoint_from_state(state)
                if current_endpoint.endpoint_id == endpoint.endpoint_id and state.get("runtime_version") == version:
                    return self.status()
                base_asound = remove_managed_block(
                    self.asoundrc.read_text(encoding="utf-8"), str(state["asound_block"])
                )
            else:
                if self.wireplumber_path.exists() or self.wireplumber_path.is_symlink():
                    raise DDPlusError("the plugin WirePlumber path already exists but is not owned")
                if self.profile_path.exists() or self.profile_path.is_symlink():
                    raise DDPlusError("the generated profile path already exists but is not owned")
                base_asound = self.asoundrc.read_text(encoding="utf-8") if self.asoundrc.exists() else ""

            card_before = self._target_card(endpoint)
            previous_profile = active_profile(card_before)
            previous_default = self._default_sink()
            stock_before = {
                item for item in STOCK_PROFILE_IDS if item in card_profiles(card_before)
            }
            release = self._publish_release(version)
            plugin_path = release / "lib/alsa-lib/libasound_module_pcm_steamos_eac3_71.so"
            self.runner.run([str(release / "bin/pcm-eac3-71-selftest")], timeout=20.0)
            block = render_asound_block(plugin_path)
            profile_contents = render_profile_set(endpoint)
            wireplumber_contents = render_wireplumber(endpoint, self.profile_path)
            asound_contents = add_managed_block(base_asound, block)
            journal = {
                "schema": STATE_SCHEMA,
                "operation": "install",
                "asound_existed": self.asoundrc.exists(),
                "asound_before": self.asoundrc.read_text(encoding="utf-8") if self.asoundrc.exists() else "",
                "wireplumber_existed": self.wireplumber_path.exists(),
                "wireplumber_before": self.wireplumber_path.read_text(encoding="utf-8") if self.wireplumber_path.exists() else "",
                "profile_existed": self.profile_path.exists(),
                "profile_before": self.profile_path.read_text(encoding="utf-8") if self.profile_path.exists() else "",
                "previous_profile": previous_profile,
                "previous_default": previous_default,
                "endpoint": asdict(endpoint),
            }
            self._write_json(self.journal_file, journal)
            try:
                self._atomic_write_user(self.profile_path, profile_contents)
                self._atomic_write_user(self.asoundrc, asound_contents)
                self._atomic_write_user(self.wireplumber_path, wireplumber_contents)
                self._restart_audio()
                card_after = self._target_card(endpoint)
                profiles_after = card_profiles(card_after)
                lost_stock = sorted(stock_before - set(profiles_after))
                if lost_stock:
                    raise DDPlusError(f"stock profiles disappeared: {', '.join(lost_stock)}")
                for custom in CUSTOM_PROFILE_IDS:
                    if custom not in profiles_after or not profile_available(profiles_after[custom]):
                        raise DDPlusError(f"new DD+ profile is unavailable: {custom}")
                self._restore_choice(endpoint, previous_profile, previous_default)
                new_state = {
                    "schema": STATE_SCHEMA,
                    "plugin_version": PLUGIN_VERSION,
                    "runtime_version": version,
                    "endpoint": asdict(endpoint),
                    "asound_block": block,
                    "profile_sha256": sha256_file(self.profile_path),
                    "wireplumber_sha256": sha256_file(self.wireplumber_path),
                    "stock_profiles_before": sorted(stock_before),
                    "installed_at": int(time.time()),
                }
                self._write_json(self.state_file, new_state)
                self.journal_file.unlink(missing_ok=True)
            except Exception:
                self._restore_journal(journal)
                raise
            return self.status()

    def _restore_journal(self, journal: Mapping[str, Any], *, clear: bool = True) -> None:
        if bool(journal.get("asound_existed")):
            self._atomic_write_user(self.asoundrc, str(journal.get("asound_before", "")))
        else:
            self.asoundrc.unlink(missing_ok=True)
        if bool(journal.get("wireplumber_existed")):
            self._atomic_write_user(
                self.wireplumber_path, str(journal.get("wireplumber_before", ""))
            )
        else:
            self.wireplumber_path.unlink(missing_ok=True)
        if bool(journal.get("profile_existed")):
            self._atomic_write_user(
                self.profile_path, str(journal.get("profile_before", ""))
            )
        else:
            self.profile_path.unlink(missing_ok=True)
        self._restart_audio()
        endpoint_raw = journal.get("endpoint")
        if isinstance(endpoint_raw, Mapping):
            endpoint = self._endpoint_from_state({"endpoint": endpoint_raw})
            self._restore_choice(
                endpoint,
                str(journal["previous_profile"]) if journal.get("previous_profile") else None,
                str(journal.get("previous_default", "")),
            )
        # A journal is a recovery instruction, not temporary clutter. Remove
        # it only after both files and the previous runtime choice are proven.
        if clear:
            self.journal_file.unlink(missing_ok=True)

    def _load_journal(self) -> dict[str, Any]:
        try:
            journal = json.loads(self.journal_file.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as error:
            raise DDPlusError(f"transaction journal is unreadable: {error}") from error
        if (
            not isinstance(journal, dict)
            or journal.get("schema") != STATE_SCHEMA
            or journal.get("operation") not in {"install", "uninstall"}
        ):
            raise DDPlusError("transaction journal has an unsupported schema")
        for key in ("asound_before", "wireplumber_before", "profile_before"):
            if not isinstance(journal.get(key), str) or len(str(journal[key])) > 2_000_000:
                raise DDPlusError(f"transaction journal has invalid {key}")
        self._endpoint_from_state({"endpoint": journal.get("endpoint")})
        return journal

    def recover_pending(self) -> bool:
        """Finish or roll back a transaction interrupted by a process crash."""
        self.state_dir.mkdir(parents=True, exist_ok=True)
        with self.lock_file.open("a+") as lock:
            fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
            if not self.journal_file.exists():
                return False
            journal = self._load_journal()
            operation = str(journal["operation"])
            state = self._installed_state()
            if operation == "install" and state is not None:
                try:
                    self._verify_owned_files(state)
                except DDPlusError:
                    pass
                else:
                    self.journal_file.unlink()
                    return True
            if operation == "uninstall" and state is None:
                asound = self.asoundrc.read_text(encoding="utf-8") if self.asoundrc.exists() else ""
                if (
                    not self.wireplumber_path.exists()
                    and not self.profile_path.exists()
                    and MANAGED_BEGIN not in asound
                    and MANAGED_END not in asound
                ):
                    endpoint = self._endpoint_from_state({"endpoint": journal["endpoint"]})
                    self._restart_audio()
                    profiles = card_profiles(self._target_card(endpoint))
                    if any(profile in profiles for profile in CUSTOM_PROFILE_IDS):
                        raise DDPlusError("interrupted uninstall still exposes custom profiles")
                    previous = journal.get("previous_profile")
                    self._restore_choice(
                        endpoint,
                        str(previous) if previous else None,
                        str(journal.get("previous_default", "")),
                    )
                    self.journal_file.unlink()
                    return True

            self._restore_journal(journal, clear=False)
            if operation == "uninstall" and state is None:
                state_before = journal.get("state_before")
                if not isinstance(state_before, Mapping):
                    raise DDPlusError("uninstall journal cannot restore its ownership state")
                self._write_json(self.state_file, dict(state_before))
            self.journal_file.unlink()
            return True

    def select_profile(self, profile_id: str) -> dict[str, Any]:
        self.state_dir.mkdir(parents=True, exist_ok=True)
        with self.lock_file.open("a+") as lock:
            fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
            if self.journal_file.exists():
                raise DDPlusError("recover the interrupted transaction before switching profiles")
            state = self._installed_state()
            if state is None:
                raise DDPlusError("install the DD+ profiles first")
            self._verify_owned_files(state)
            endpoint = self._endpoint_from_state(state)
            if profile_id == PROFILE_IDS[4]:
                live = {item.endpoint_id: item for item in self.discover_endpoints()}.get(endpoint.endpoint_id)
                if live is None or not live.supports_ddplus_71:
                    raise DDPlusError("the live HDMI ELD no longer confirms DD+ 7.1")
            self._select(endpoint, profile_id)
            return self.status()

    def uninstall(self) -> dict[str, Any]:
        self.state_dir.mkdir(parents=True, exist_ok=True)
        with self.lock_file.open("a+") as lock:
            fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
            if self.journal_file.exists():
                raise DDPlusError("recover the interrupted transaction before removal")
            state = self._installed_state()
            if state is None:
                return self.status()
            self._verify_owned_files(state)
            endpoint = self._endpoint_from_state(state)
            card = self._target_card(endpoint)
            previous_profile = active_profile(card)
            previous_default = self._default_sink()
            if previous_profile in CUSTOM_PROFILE_IDS:
                self._select(endpoint, PROFILE_IDS[0])
            current_asound = self.asoundrc.read_text(encoding="utf-8")
            restored_asound = remove_managed_block(current_asound, str(state["asound_block"]))
            journal = {
                "schema": STATE_SCHEMA,
                "operation": "uninstall",
                "asound_existed": True,
                "asound_before": current_asound,
                "wireplumber_existed": True,
                "wireplumber_before": self.wireplumber_path.read_text(encoding="utf-8"),
                "profile_existed": True,
                "profile_before": self.profile_path.read_text(encoding="utf-8"),
                "previous_profile": previous_profile,
                "previous_default": previous_default,
                "endpoint": asdict(endpoint),
                "state_before": state,
            }
            self._write_json(self.journal_file, journal)
            try:
                if restored_asound:
                    self._atomic_write_user(self.asoundrc, restored_asound)
                else:
                    self.asoundrc.unlink(missing_ok=True)
                self.wireplumber_path.unlink()
                self.profile_path.unlink()
                self._restart_audio()
                card_after = self._target_card(endpoint)
                profiles = card_profiles(card_after)
                if any(item in profiles for item in CUSTOM_PROFILE_IDS):
                    raise DDPlusError("custom DD+ profiles remain after removal")
                raw_stock = state.get("stock_profiles_before", [])
                if (
                    not isinstance(raw_stock, list)
                    or any(item not in STOCK_PROFILE_IDS for item in raw_stock)
                ):
                    raise DDPlusError("installed state has an invalid stock-profile baseline")
                missing_stock = sorted(item for item in raw_stock if item not in profiles)
                if missing_stock:
                    raise DDPlusError(f"stock profiles are missing after removal: {', '.join(missing_stock)}")
                self._restore_choice(endpoint, previous_profile, previous_default)
                self.state_file.unlink()
                self.journal_file.unlink(missing_ok=True)
            except Exception:
                self._restore_journal(journal)
                raise
            return self.status()


def _safe_relative(value: str) -> bool:
    path = Path(value)
    return bool(value) and not path.is_absolute() and ".." not in path.parts and "." not in path.parts
