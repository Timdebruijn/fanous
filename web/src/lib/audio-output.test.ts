// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md
import { describe, expect, it } from 'vitest';
import type { AudioOutputDeviceDoc } from './docs';
import { deviceChoices, outputState } from './audio-output';

const devices: AudioOutputDeviceDoc[] = [
  { uid: 'BuiltInSpeakerDevice', name: 'MacBook Pro Speakers', channels: 2, default: true },
  { uid: 'usb:1', name: 'UMC404HD', channels: 4 },
];

describe('audio output', () => {
  it('lists the system default first, every device, and a chosen one that is gone', () => {
    expect(deviceChoices(devices, null)).toEqual([
      { value: '', text: 'System default (MacBook Pro Speakers)' },
      { value: 'BuiltInSpeakerDevice', text: 'MacBook Pro Speakers · 2 ch' },
      { value: 'usb:1', text: 'UMC404HD · 4 ch' },
    ]);
    expect(deviceChoices([], 'usb:2').map((c) => c.text)).toEqual(['System default', 'usb:2 (not connected)']);
  });
  it('says where the sound plays, or that it plays nowhere', () => {
    const output = { device: null, offsetMs: 0, state: 'default' as const, error: null };
    expect(outputState(output, devices)).toEqual({ tone: 'green', text: 'Playing on MacBook Pro Speakers' });
    expect(outputState({ ...output, device: 'usb:1', state: 'connected' }, devices).text).toBe('Playing on UMC404HD');
    expect(outputState({ ...output, device: 'usb:2', state: 'missing' }, devices).tone).toBe('red');
    expect(outputState({ ...output, error: 'AVAudioEngine error -10875' }, devices)).toEqual({ tone: 'red', text: 'Not playing: AVAudioEngine error -10875' });
  });
});
