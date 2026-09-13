'use strict';
// Client for the Manta FPS Service (127.0.0.1:8086, NDJSON stream).
// FPS shown/streamed is the FOREGROUND process's present rate — the doc's
// method: a fullscreen/borderless game is the foreground window while played.
// No foreground match, no service, or stale data → null (never invented).
const net = require('net');
const { spawn } = require('child_process');

const PORT = 8086;
const STALE_MS = 3000;
// shell/system processes never count as "the game"
const EXCLUDE = new Set(['dwm.exe', 'explorer.exe', 'searchhost.exe',
  'shellexperiencehost.exe', 'startmenuexperiencehost.exe', 'textinputhost.exe',
  'lockapp.exe', 'taskmgr.exe']);

// persistent PowerShell emitting the foreground window's PID once per second
const FG_PS = `
Add-Type @'
using System;using System.Runtime.InteropServices;
public class FG{
 [DllImport("user32.dll")]public static extern IntPtr GetForegroundWindow();
 [DllImport("user32.dll")]public static extern uint GetWindowThreadProcessId(IntPtr h,out uint pid);}
'@
while($true){$h=[FG]::GetForegroundWindow();$p=0;[void][FG]::GetWindowThreadProcessId($h,[ref]$p);Write-Output $p;Start-Sleep -Milliseconds 1000}
`.trim();

class FpsClient {
  constructor() {
    this.connected = false;
    this.latest = null;        // {ts, procs:[{pid,name,fps,ft,low1,n}]}
    this.fgPid = 0;
    this.sock = null;
    this.fgProc = null;
    this.disposed = false;
  }

  start() {
    if (process.platform !== 'win32') return;
    this.connect();
    this.watchForeground();
  }

  connect() {
    if (this.disposed) return;
    const sock = net.connect(PORT, '127.0.0.1');
    this.sock = sock;
    let buf = '';
    sock.on('connect', () => { this.connected = true; });
    sock.on('data', d => {
      buf += d;
      let i;
      while ((i = buf.indexOf('\n')) >= 0) {
        const line = buf.slice(0, i); buf = buf.slice(i + 1);
        try { this.latest = JSON.parse(line); } catch (e) {}
      }
    });
    const retry = () => {
      this.connected = false;
      if (!this.disposed) setTimeout(() => this.connect(), 5000);
    };
    sock.on('error', retry);
    sock.on('close', () => { if (this.connected) retry(); });
  }

  watchForeground() {
    if (this.disposed) return;
    const ps = spawn('powershell', ['-NoProfile', '-Command', FG_PS], { stdio: ['ignore', 'pipe', 'ignore'] });
    this.fgProc = ps;
    let buf = '';
    ps.stdout.on('data', d => {
      buf += d;
      const lines = buf.split(/\r?\n/); buf = lines.pop();
      const last = lines.filter(Boolean).pop();
      if (last) this.fgPid = parseInt(last, 10) || 0;
    });
    ps.on('exit', () => { if (!this.disposed) setTimeout(() => this.watchForeground(), 5000); });
  }

  // -> {value, ft, low1, name} | null
  sample() {
    const l = this.latest;
    if (!this.connected || !l || Date.now() - l.ts > STALE_MS) return null;
    const p = l.procs.find(p => p.pid === this.fgPid);
    if (!p || EXCLUDE.has((p.name || '').toLowerCase())) return null;
    return { value: p.fps, ft: p.ft, low1: p.low1, name: p.name };
  }

  status() { return { connected: this.connected }; }

  dispose() {
    this.disposed = true;
    try { this.sock && this.sock.destroy(); } catch (e) {}
    try { this.fgProc && this.fgProc.kill(); } catch (e) {}
  }
}

module.exports = { FpsClient };
