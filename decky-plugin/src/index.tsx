import {
  ButtonItem,
  PanelSection,
  PanelSectionRow,
  staticClasses,
} from "@decky/ui";
import {
  addEventListener,
  callable,
  definePlugin,
  removeEventListener,
  toaster,
} from "@decky/api";
import { useCallback, useEffect, useState } from "react";

interface Endpoint {
  endpoint_id: string;
  card_index: number;
  device_index: number;
  port_index: number;
  pipewire_card: string;
  monitor_name: string;
  supports_ddplus_51: boolean;
  supports_ddplus_71: boolean;
}

interface AudioProfile {
  id: string;
  label: string;
  stock: boolean;
  available: boolean;
  active: boolean;
}

interface PluginStatus {
  version: string;
  installed: boolean;
  compatibility_error: string | null;
  endpoint: Endpoint | null;
  endpoints: Endpoint[];
  profiles: AudioProfile[];
  active_profile: string | null;
  default_sink: string | null;
  restart_required: boolean;
}

interface ActionResult {
  ok: boolean;
  message: string;
  status: PluginStatus;
}

const getStatus = callable<[], PluginStatus>("get_status");
const installProfiles = callable<[endpointId: string], ActionResult>("install_profiles");
const selectProfile = callable<[profileId: string], ActionResult>("select_profile");
const removeProfiles = callable<[], ActionResult>("remove_profiles");
const EVENT_STATUS = "ddplus_status_changed";

function AudioIcon() {
  return (
    <svg aria-hidden="true" fill="none" height="1em" viewBox="0 0 32 32" width="1em">
      <path d="M5 12h6l7-6v20l-7-6H5z" stroke="currentColor" strokeLinejoin="round" strokeWidth="2.5" />
      <path d="M22 11c1.3 1.3 2 3 2 5s-.7 3.7-2 5M25.5 7.5c2.4 2.4 3.6 5.2 3.6 8.5s-1.2 6.1-3.6 8.5" stroke="currentColor" strokeLinecap="round" strokeWidth="2.1" />
    </svg>
  );
}

function Content() {
  const [status, setStatus] = useState<PluginStatus | null>(null);
  const [busy, setBusy] = useState<string | null>(null);
  const [removeArmed, setRemoveArmed] = useState(false);

  const refresh = useCallback(async () => {
    try {
      setStatus(await getStatus());
    } catch (error) {
      toaster.toast({
        title: "SteamOS DD+",
        body: error instanceof Error ? error.message : String(error),
      });
    }
  }, []);

  useEffect(() => {
    void refresh();
    const listener = addEventListener<[status: PluginStatus]>(
      EVENT_STATUS,
      (next) => setStatus(next),
    );
    return () => removeEventListener(EVENT_STATUS, listener);
  }, [refresh]);

  const act = useCallback(
    async (name: string, operation: () => Promise<ActionResult>) => {
      setBusy(name);
      setRemoveArmed(false);
      try {
        const result = await operation();
        setStatus(result.status);
        toaster.toast({ title: "SteamOS DD+", body: result.message });
      } catch (error) {
        toaster.toast({
          title: "SteamOS DD+",
          body: error instanceof Error ? error.message : String(error),
        });
        await refresh();
      } finally {
        setBusy(null);
      }
    },
    [refresh],
  );

  if (status === null) {
    return (
      <PanelSection title="HDMI audio">
        <PanelSectionRow>Inspecting SteamOS audio…</PanelSectionRow>
      </PanelSection>
    );
  }

  const endpointText = status.endpoint
    ? `${status.endpoint.monitor_name} · HDMI PCM ${status.endpoint.card_index},${status.endpoint.device_index}`
    : "No installed HDMI endpoint";

  return (
    <>
      <PanelSection title="HDMI audio">
        <PanelSectionRow>
          <div style={{ lineHeight: 1.35 }}>
            <div>{status.installed ? "DD+ profiles installed" : "DD+ profiles not installed"}</div>
            <div style={{ fontSize: "0.8em", opacity: 0.72 }}>{endpointText}</div>
            {status.compatibility_error !== null && (
              <div style={{ color: "#ffb4a8", fontSize: "0.82em", marginTop: "0.4em" }}>
                {status.compatibility_error}
              </div>
            )}
          </div>
        </PanelSectionRow>
      </PanelSection>

      {!status.installed && (
        <PanelSection title="Add profiles">
          {status.endpoints.length === 0 ? (
            <PanelSectionRow>
              <div style={{ fontSize: "0.82em", opacity: 0.72 }}>
                Connect an HDMI/eARC device that advertises Dolby Digital Plus 7.1.
              </div>
            </PanelSectionRow>
          ) : (
            status.endpoints.map((endpoint) => (
              <PanelSectionRow key={endpoint.endpoint_id}>
                <ButtonItem
                  disabled={busy !== null || !endpoint.supports_ddplus_71}
                  layout="below"
                  onClick={() => void act("install", () => installProfiles(endpoint.endpoint_id))}
                >
                  {busy === "install"
                    ? "Restarting the audio stack…"
                    : `Install for ${endpoint.monitor_name}`}
                </ButtonItem>
              </PanelSectionRow>
            ))
          )}
          <PanelSectionRow>
            <div style={{ fontSize: "0.78em", opacity: 0.68 }}>
              Installation briefly restarts PipeWire. The current stock profile is restored afterward.
            </div>
          </PanelSectionRow>
        </PanelSection>
      )}

      {status.installed && (
        <>
          <PanelSection title="Output format">
            {status.profiles.map((profile) => (
              <PanelSectionRow key={profile.id}>
                <ButtonItem
                  disabled={busy !== null || !profile.available || profile.active}
                  layout="below"
                  onClick={() => void act(profile.id, () => selectProfile(profile.id))}
                >
                  {profile.active ? `✓ ${profile.label}` : profile.label}
                </ButtonItem>
              </PanelSectionRow>
            ))}
            <PanelSectionRow>
              <div style={{ fontSize: "0.78em", opacity: 0.68 }}>
                Stock stereo and LPCM remain Valve profiles. Switching formats never rewrites the installation.
              </div>
            </PanelSectionRow>
          </PanelSection>

          <PanelSection title="Maintenance">
            <PanelSectionRow>
              <ButtonItem
                disabled={busy !== null}
                layout="below"
                onClick={() => {
                  if (!removeArmed) {
                    setRemoveArmed(true);
                    return;
                  }
                  void act("remove", removeProfiles);
                }}
              >
                {busy === "remove"
                  ? "Restoring stock audio…"
                  : removeArmed
                    ? "Confirm removal"
                    : "Remove DD+ profiles"}
              </ButtonItem>
            </PanelSectionRow>
            {removeArmed && (
              <PanelSectionRow>
                <div style={{ color: "#ffb4a8", fontSize: "0.78em" }}>
                  This removes only plugin-owned files, restarts PipeWire, and selects a stock output.
                </div>
              </PanelSectionRow>
            )}
          </PanelSection>
        </>
      )}
    </>
  );
}

export default definePlugin(() => ({
  name: "SteamOS DD+",
  titleView: <div className={staticClasses.Title}>SteamOS DD+</div>,
  content: <Content />,
  icon: <AudioIcon />,
}));
