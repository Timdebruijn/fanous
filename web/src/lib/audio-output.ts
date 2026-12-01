// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md
// Pure helpers for the Outputs screen's Audio tab (B4, DESIGN §12.1): the device choices and the state line.
import type { AudioOutputDeviceDoc, AudioOutputDoc } from './docs';

/** The Device select: the system default first (value ''), every connected device, and a chosen one that is not
 * connected, so the select can show it. */
export function deviceChoices(devices: AudioOutputDeviceDoc[], chosen: string | null): { value: string; text: string }[] {
  const fallback = devices.find((d) => d.default);
  const choices = [{ value: '', text: fallback ? `System default (${fallback.name})` : 'System default' }];
  for (const d of devices) choices.push({ value: d.uid, text: `${d.name} · ${d.channels} ch` });
  if (chosen && !devices.some((d) => d.uid === chosen)) choices.push({ value: chosen, text: `${chosen} (not connected)` });
  return choices;
}

/** What plays where, and the tone of the line. */
export function outputState(output: AudioOutputDoc, devices: AudioOutputDeviceDoc[]): { tone: 'green' | 'red'; text: string } {
  if (output.state === 'missing') return { tone: 'red', text: 'Not connected: no sound plays. Connect the device, or choose another.' };
  if (output.error) return { tone: 'red', text: `Not playing: ${output.error}` };
  const device = output.device === null ? devices.find((d) => d.default) : devices.find((d) => d.uid === output.device);
  return { tone: 'green', text: device ? `Playing on ${device.name}` : 'Playing on the system default' };
}
