// Manta Link — Decky frontend: Quick Access panel with the send toggle,
// pad status and a compact live readout. Values the Deck can't provide
// arrive as null and render as "—", never 0.
import {
  PanelSection,
  PanelSectionRow,
  ToggleField,
  ButtonItem,
  staticClasses,
} from "@decky/ui";
import { callable, definePlugin } from "@decky/api";
import { useEffect, useState } from "react";

type Telemetry = {
  cpu?: number | null; gpu?: number | null; ram?: number | null;
  vram?: number | null; cpuTemp?: number | null; gpuTemp?: number | null;
  cpuPower?: number | null; gpuPower?: number | null;
  fps?: number | null; low1?: number | null;
};
type Status = { sending: boolean; pads: number; telemetry: Telemetry };

const getStatus = callable<[], Status>("get_status");
const setSend = callable<[boolean], boolean>("set_send");
const setupMangohud = callable<[], string>("setup_mangohud");

const f = (v: number | null | undefined, suffix = "", digits = 0) =>
  v === null || v === undefined ? "—" : v.toFixed(digits) + suffix;

function Content() {
  const [st, setSt] = useState<Status | null>(null);
  const [mango, setMango] = useState<string>("");

  useEffect(() => {
    let live = true;
    const poll = async () => {
      try { const s = await getStatus(); if (live) setSt(s); } catch (e) { /* backend restarting */ }
    };
    poll();
    const t = setInterval(poll, 2000);
    return () => { live = false; clearInterval(t); };
  }, []);

  const tele = st?.telemetry ?? {};
  return (
    <>
      <PanelSection title="MANTA LINK">
        <PanelSectionRow>
          <ToggleField
            label="Send to Manta"
            description={
              st === null ? "…"
                : !st.pads ? "No pad — connect Manta by USB (wired mode)"
                : st.sending ? `Streaming to ${st.pads} pad${st.pads > 1 ? "s" : ""} at 1 Hz`
                : `${st.pads} pad${st.pads > 1 ? "s" : ""} connected`
            }
            checked={st?.sending ?? false}
            onChange={async (v) => { await setSend(v); setSt(await getStatus()); }}
          />
        </PanelSectionRow>
      </PanelSection>

      <PanelSection title="TELEMETRY">
        <PanelSectionRow>
          <div className={staticClasses.Text}>
            CPU {f(tele.cpu, "%")} · {f(tele.cpuTemp, "°C")} · {f(tele.cpuPower, " W")}
          </div>
        </PanelSectionRow>
        <PanelSectionRow>
          <div className={staticClasses.Text}>
            GPU {f(tele.gpu, "%")} · {f(tele.gpuTemp, "°C")} · {f(tele.gpuPower, " W")}
          </div>
        </PanelSectionRow>
        <PanelSectionRow>
          <div className={staticClasses.Text}>
            RAM {f(tele.ram, "%")} · VRAM {f(tele.vram, "%")}
          </div>
        </PanelSectionRow>
        <PanelSectionRow>
          <div className={staticClasses.Text}>
            FPS {f(tele.fps)} · 1% low {f(tele.low1)}
          </div>
        </PanelSectionRow>
      </PanelSection>

      <PanelSection title="FPS SOURCE">
        <PanelSectionRow>
          <ButtonItem layout="below" onClick={async () => setMango(await setupMangohud())}>
            Set up MangoHud logging
          </ButtonItem>
        </PanelSectionRow>
        {mango && (
          <PanelSectionRow>
            <div className={staticClasses.Text}>{mango}</div>
          </PanelSectionRow>
        )}
        <PanelSectionRow>
          <div className={staticClasses.Text} style={{ fontSize: "11px", opacity: 0.6 }}>
            FPS needs per-frame logs. If none appear, add "mangohud %command%" to
            the game's launch options.
          </div>
        </PanelSectionRow>
      </PanelSection>
    </>
  );
}

export default definePlugin(() => ({
  name: "Manta Link",
  titleView: <div className={staticClasses.Title}>Manta Link</div>,
  content: <Content />,
  icon: <span>🎮</span>,
  onDismount() {},
}));
