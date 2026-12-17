import { useApp } from './store';
import type { Host } from './types';

/** What differs between a Mac (Tart) and a Linux host (QEMU/KVM): wording, mostly. */
export interface Platform {
  linux: boolean;
  /** "this Mac" or "this host", inside a sentence. */
  machine: string;
  /** "This Mac" or "This host", to start one. */
  Machine: string;
  /** The OS's name for the host summary. */
  os: string;
  /** The engine that runs VMs. */
  engine: string;
  /** The switch that starts a VM without anyone opening Proxmacs. */
  autostart: string;
  /** "on login" or "at boot", for sentences about it. */
  autostartWhen: string;
  /** How local backups and clones are copied. */
  clones: string;
}

const MAC: Platform = {
  linux: false, machine: 'this Mac', Machine: 'This Mac', os: 'macOS', engine: 'Tart',
  autostart: 'Start on login', autostartWhen: 'on login', clones: 'instant APFS clones',
};

const LINUX: Platform = {
  linux: true, machine: 'this host', Machine: 'This host', os: 'Linux', engine: 'QEMU',
  autostart: 'Start at boot', autostartWhen: 'at boot', clones: 'instant clones (reflinks on Btrfs or XFS)',
};

export function platformOf(host: Host | null | undefined): Platform {
  return host?.platform === 'linux' ? LINUX : MAC;
}

export function usePlatform(): Platform {
  return platformOf(useApp().host);
}
