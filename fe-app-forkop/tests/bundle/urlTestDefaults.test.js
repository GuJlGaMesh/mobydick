import { beforeEach, describe, expect, it } from 'vitest';

import { coreFeatures } from '../lib/coreFeatures.js';
import { createHarness } from '../lib/luciForm.js';

let harness;

function add(type, sid, values) {
  harness.uci.add('forkop', type, sid);
  Object.assign(harness.store.get(sid), values);
}

beforeEach(() => {
  harness = createHarness();
  harness.bundle.setCoreFeatures(coreFeatures());
  add('section', 'sec', { action: 'connection', enabled: '1' });
});

function urlTestOption() {
  const map = new harness.form.Map('forkop');
  const grid = map.section(harness.form.GridSection, 'section');
  delete grid.load;
  harness.bundle.createSectionContent(grid);
  return grid.children.find((option) => option.option === 'urltest');
}

function valueIn(dialog, name) {
  return dialog.map.data.get(dialog.map.config, 'settings', name);
}

describe('a new URLTest starts on the stable speed settings', () => {
  it('measures downloads with a pool instead of one latency probe', async () => {
    const dialog = await harness.openDialog(urlTestOption(), 'sec', '', {
      adding: true,
    });

    expect(valueIn(dialog, 'check_mode')).toBe('download');
    expect(valueIn(dialog, 'pool_size')).toBe('10');
    expect(valueIn(dialog, 'reaction_interval')).toBe('10s');
    expect(valueIn(dialog, 'scan_interval')).toBe('1h');
    expect(valueIn(dialog, 'idle_interval')).toBe('30m');
  });

  it('keeps a group saved before download mode as a latency URLTest', async () => {
    add('urltest', 'old', { section: 'sec', name: 'Old' });

    const dialog = await harness.openDialog(urlTestOption(), 'sec', 'old');

    expect(valueIn(dialog, 'check_mode')).toBe('latency');
    expect(valueIn(dialog, 'pool_size')).toBe('0');
    expect(valueIn(dialog, 'reaction_interval')).toBe('30s');
  });

  it('keeps an existing download group as it was saved', async () => {
    add('urltest', 'speed', {
      section: 'sec',
      name: 'Speed',
      check_mode: 'download',
      pool_size: '6',
      reaction_interval: '10s',
    });

    const dialog = await harness.openDialog(urlTestOption(), 'sec', 'speed');

    expect(valueIn(dialog, 'check_mode')).toBe('download');
    expect(valueIn(dialog, 'pool_size')).toBe('6');
    expect(valueIn(dialog, 'reaction_interval')).toBe('10s');
  });
});
