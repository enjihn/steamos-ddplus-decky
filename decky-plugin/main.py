"""Decky backend for additive SteamOS Dolby Digital Plus profiles."""

from __future__ import annotations

import asyncio
from pathlib import Path
from typing import Any, Callable

import decky

from ddplus_manager import DDPlusError, DDPlusManager


EVENT_STATUS = "ddplus_status_changed"


class Plugin:
    async def _main(self) -> None:
        self._lock = asyncio.Lock()
        self._manager = DDPlusManager(
            plugin_dir=Path(decky.DECKY_PLUGIN_DIR),
            state_dir=Path(decky.DECKY_PLUGIN_RUNTIME_DIR),
            deck_user=decky.DECKY_USER,
            deck_home=Path(decky.DECKY_USER_HOME),
        )
        try:
            recovered = await asyncio.to_thread(self._manager.recover_pending)
            if recovered:
                decky.logger.warning("recovered an interrupted SteamOS DD+ transaction")
        except Exception as error:
            decky.logger.error(
                "SteamOS DD+ transaction recovery requires attention: %s", error
            )
        decky.logger.info(
            "SteamOS DD+ loaded; no audio configuration changes occur until Install is selected"
        )

    async def _unload(self) -> None:
        decky.logger.info("SteamOS DD+ unloaded; installed profiles remain available")

    async def _uninstall(self) -> None:
        try:
            async with self._lock:
                await asyncio.to_thread(self._manager.uninstall)
            decky.logger.info("SteamOS DD+ removed its user-local audio integration")
        except Exception as error:  # Preserve evidence and files on any ownership conflict.
            decky.logger.error(
                "SteamOS DD+ could not safely remove its integration: %s", error
            )

    async def get_status(self) -> dict[str, Any]:
        return await asyncio.to_thread(self._manager.status)

    async def install_profiles(self, endpoint_id: str) -> dict[str, Any]:
        return await self._action(
            lambda: self._manager.install(endpoint_id),
            "DD+ profiles installed",
        )

    async def select_profile(self, profile_id: str) -> dict[str, Any]:
        return await self._action(
            lambda: self._manager.select_profile(profile_id),
            "Audio profile selected",
        )

    async def remove_profiles(self) -> dict[str, Any]:
        return await self._action(
            self._manager.uninstall,
            "DD+ profiles removed",
        )

    async def _action(
        self,
        operation: Callable[[], dict[str, Any]],
        success_message: str,
    ) -> dict[str, Any]:
        async with self._lock:
            try:
                status = await asyncio.to_thread(operation)
                result = {
                    "ok": True,
                    "message": success_message,
                    "status": status,
                }
            except DDPlusError as error:
                decky.logger.warning("SteamOS DD+ action refused: %s", error)
                result = {
                    "ok": False,
                    "message": str(error),
                    "status": await asyncio.to_thread(self._manager.status),
                }
            except Exception as error:
                decky.logger.exception("SteamOS DD+ action failed")
                result = {
                    "ok": False,
                    "message": f"unexpected failure: {error}",
                    "status": await asyncio.to_thread(self._manager.status),
                }
        await decky.emit(EVENT_STATUS, result["status"])
        return result
