import { useEffect, useRef, useState, type FormEvent } from 'react';
import { api } from '../../api';
import { Modal } from '../../components/Modal';
import { useToast } from '../../components/Toasts';
import { Badge, Field, Loading, Spinner } from '../../components/ui';
import { copyText } from '../../hooks';
import { useApp } from '../../store';
import type { BridgeJob, BridgeSetup } from '../../types';

const active = (job: BridgeJob | null | undefined) => job?.phase === 'applying' || job?.phase === 'confirm';

/** Gives up on a request that the network swallowed, so that the next poll tries again. */
function within<T>(promise: Promise<T>, ms: number): Promise<T> {
  return Promise.race([promise, new Promise<T>((_, reject) => window.setTimeout(() => reject(new Error('timeout')), ms))]);
}

/**
 * Under the Bridged/NAT choice on Linux: a way to set up a bridge while the host has none. The dialog stays open
 * once the bridge appears, to say how it went.
 */
export function BridgeHint() {
  const app = useApp();
  const [open, setOpen] = useState(false);
  return (
    <>
      {!app.interfaces.length && (
        <>
          {' '}Bridged needs a Linux bridge that holds the LAN port.{' '}
          <button type="button" className="link" onClick={() => setOpen(true)}>Set one up…</button>
        </>
      )}
      {open && <BridgeDialog onClose={() => setOpen(false)} />}
    </>
  );
}

/**
 * Moves a wired port onto a new bridge (`bridge-add` on the server, as root). The change is kept once this page
 * reaches Proxmacs again over the bridge; otherwise NetworkManager puts the old settings back after a minute. A page
 * that reaches Proxmacs another way (on the host itself, over Wi-Fi) can't tell whether the bridge works, and asks.
 */
export function BridgeDialog({ onClose }: { onClose: () => void }) {
  const { reloadInterfaces } = useApp();
  const { report } = useToast();
  const [setup, setSetup] = useState<BridgeSetup | null>(null);
  const [device, setDevice] = useState('');
  const [name, setName] = useState('');
  const [job, setJob] = useState<BridgeJob | null>(null);
  const [watching, setWatching] = useState(false);
  const [lost, setLost] = useState(false);
  const [copied, setCopied] = useState(false);
  const closeRef = useRef(onClose);
  closeRef.current = onClose;

  useEffect(() => {
    api<BridgeSetup>('GET', '/api/host/bridge').then((s) => {
      setSetup(s);
      setDevice((s.candidates.find((c) => c.default) ?? s.candidates[0])?.device ?? '');
      setName(s.name);
      // A setup that this page started before it was reloaded still needs it to confirm.
      if (active(s.job)) {
        setJob(s.job);
        setWatching(true);
      }
    }, (e) => { report(e); closeRef.current(); });
  }, [report]);

  useEffect(() => {
    if (!watching) return;
    let stopped = false;
    let timer = 0;
    const tick = async () => {
      try {
        let current = (await within(api<BridgeSetup>('GET', '/api/host/bridge'), 4000)).job;
        setLost(false);
        // This page reached Proxmacs over the new bridge, which is what keeps it.
        if (current?.phase === 'confirm' && current.overBridge) current = await within(api<BridgeJob>('POST', '/api/host/bridge/confirm'), 30000);
        setJob(current);
        if (!active(current)) {
          stopped = true;
          setWatching(false);
          if (current?.phase === 'done') void reloadInterfaces();
          return;
        }
      } catch {
        setLost(true);
      }
      if (!stopped) timer = window.setTimeout(tick, 1500);
    };
    timer = window.setTimeout(tick, 1000);
    return () => { stopped = true; window.clearTimeout(timer); };
  }, [watching, reloadInterfaces]);

  const start = async (e: FormEvent) => {
    e.preventDefault();
    e.stopPropagation(); // The dialog may sit in another form (Create VM): React bubbles through the portal.
    try {
      setJob(await api<BridgeJob>('POST', '/api/host/bridge', { device, name: name.trim() }));
      setWatching(true);
    } catch (err) {
      report(err);
    }
  };

  const keep = async () => {
    try {
      setJob(await api<BridgeJob>('POST', '/api/host/bridge/confirm'));
    } catch (err) {
      report(err);
    }
  };

  const candidate = setup?.candidates.find((c) => c.device === device);
  const address = candidate?.addresses[0]?.split('/')[0];
  const command = setup ? `${setup.command.split(' bridge-add ')[0]} bridge-add ${device}${name.trim() && name.trim() !== 'br0' ? ` --name ${name.trim()}` : ''}` : '';
  const copy = async () => {
    setCopied(await copyText(command));
    window.setTimeout(() => setCopied(false), 1500);
  };
  const ready = setup?.supported && setup.candidates.length > 0;

  return (
    <Modal title="Set up a bridge" onClose={onClose}>
      <form onSubmit={start}>
        <div className="modal-body">
          {!setup ? <Loading /> : job ? <Progress job={job} lost={lost} /> : !setup.supported ? <p>{setup.reason}</p> : !ready ? (
            <p>No wired port is connected through NetworkManager, so there is nothing to bridge. (Wi-Fi can't be bridged.)</p>
          ) : (
            <>
              <p>
                Bridged VMs reach the LAN through a Linux bridge that holds the host's wired port. Proxmacs creates one
                and moves the port's settings onto it, MAC address included, so this host keeps its address
                {address ? <> (<span className="mono">{address}</span>)</> : null}.
              </p>
              <Field label="Port">
                <select value={device} onChange={(e) => setDevice(e.target.value)}>
                  {setup.candidates.map((c) => (
                    <option key={c.device} value={c.device}>
                      {c.device} ({c.connection}{c.addresses.length ? `, ${c.addresses.join(', ')}` : ''}){c.default ? ' — default' : ''}
                    </option>
                  ))}
                </select>
              </Field>
              <Field label="Bridge name">
                <input type="text" className="mono" required spellCheck={false} autoComplete="off" pattern="[A-Za-z0-9][A-Za-z0-9_.\-]{0,14}"
                  value={name} onChange={(e) => setName(e.target.value)} />
              </Field>
              <p className="hint">
                The network drops for a few seconds. Keep this window open: once it reaches Proxmacs again, it keeps the
                bridge. If it can't within a minute, the host goes back to its old settings by itself.
              </p>
              {!setup.privileged && (
                <p className="hint">
                  Proxmacs may not change this host's network: its install.sh allows that. Or run this on the host,
                  which asks you to keep the bridge:{' '}
                  <span className="copy-line">
                    <span className="mono">{command}</span>{' '}
                    <button type="button" className="link" onClick={copy}>{copied ? 'Copied' : 'Copy'}</button>
                  </span>
                </p>
              )}
            </>
          )}
        </div>
        <div className="modal-footer">
          {!active(job) && <button type="button" className="btn" onClick={onClose}>{job ? 'Close' : 'Cancel'}</button>}
          {job?.phase === 'confirm' && job.overBridge === false && (
            <button type="button" className="btn primary" onClick={keep}>Keep {job.bridge}</button>
          )}
          {!job && ready && (
            <button type="submit" className="btn primary" disabled={!setup.privileged}>Set up {name.trim() || 'bridge'}</button>
          )}
        </div>
      </form>
    </Modal>
  );
}

function Progress({ job, lost }: { job: BridgeJob; lost: boolean }) {
  if (job.phase === 'done') return <p><Badge kind="ok">done</Badge> {job.message}</p>;
  if (job.phase === 'failed' || job.phase === 'undone') return <p><Badge kind="err">{job.phase}</Badge> {job.message}</p>;
  if (job.phase === 'confirm' && job.overBridge === false) {
    return (
      <>
        <p>
          <Badge kind="warn">check</Badge> {job.bridge} is up{job.addresses.length ? <> with <span className="mono">{job.addresses.join(', ')}</span></> : null},
          but this page doesn't reach Proxmacs over it, so it can't tell whether the network still works there.
        </p>
        <p className="hint">
          Check that the host answers on its LAN address, then keep the bridge.
          {job.secondsLeft != null && ` Otherwise the old settings come back in ${job.secondsLeft} s.`}
        </p>
      </>
    );
  }
  return (
    <>
      <p><Spinner /> {job.phase === 'confirm' ? `Keeping ${job.bridge}…` : `Moving ${job.device} onto ${job.bridge}…`}</p>
      <p className="hint">
        {lost
          ? 'The network is down for a moment: waiting for the host to answer again.'
          : 'Keep this window open until the bridge is kept.'}
        {job.secondsLeft != null && ` Without an answer, the old settings come back in ${job.secondsLeft} s.`}
      </p>
    </>
  );
}
