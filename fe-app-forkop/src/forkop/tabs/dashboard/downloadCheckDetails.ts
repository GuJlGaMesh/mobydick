import { E } from '../../../helpers/element';
import { prettyBytes } from '../../../helpers/prettyBytes';
import { showToast } from '../../../helpers/showToast';
import { createPollChain } from '../../helpers/pollChain';
import { ForkopShellMethods } from '../../methods';
import { Forkop } from '../../types';

function measurementText(sample?: Forkop.DownloadMeasurement) {
  if (!sample) return _('No measurement yet');
  if (sample.bytes_per_second > 0)
    return prettyBytes(sample.bytes_per_second) + '/s';
  if (sample.exit_code === 28) return _('Download timed out');
  if (sample.http_status && ![200, 206].includes(sample.http_status)) {
    return _('HTTP %s').replace('%s', String(sample.http_status));
  }
  if (sample.exit_code && sample.exit_code !== 18) {
    return _('Download failed (curl %s)').replace(
      '%s',
      String(sample.exit_code),
    );
  }
  return _('Incomplete download (%s)').replace('%s', prettyBytes(sample.bytes));
}

function clockTime(seconds?: number) {
  return seconds ? new Date(seconds * 1000).toLocaleTimeString() : '—';
}

export function createDownloadCheckDetails(info: Forkop.UrlTestInfo) {
  let status: Forkop.DownloadCheckStatus = { phase: 'waiting' };
  let routes: Forkop.DownloadCheckStatus['routes'] = null;
  let readFailed = false;
  let requesting = false;
  let lastLiveRead = 0;
  const names = new Map(
    info.outbounds.map((member) => [member.code, member.displayName]),
  );
  const name = (tag: string) => names.get(tag) || tag;
  const busy = () =>
    requesting || status.phase === 'queued' || status.phase === 'running';
  const content = E('div', {});
  const button = E(
    'button',
    {
      type: 'button',
      class: 'btn cbi-button cbi-button-action',
      click: async () => {
        requesting = true;
        draw();
        try {
          const response = await ForkopShellMethods.runDownloadCheck(info.code);
          if (response.success) {
            status = response.data;
          } else {
            showToast(
              _(
                'Could not start the download check. Apply the settings or start Forkop.',
              ),
              'error',
            );
          }
        } finally {
          requesting = false;
          draw();
          poll.now();
        }
      },
    },
    _('Check now'),
  ) as HTMLButtonElement;
  const element = E(
    'div',
    { class: 'fkp_dashboard-page__urltest-details__outbounds' },
    [button, content],
  );

  function describe() {
    if (readFailed) return _('Download check results are unavailable');
    if (status.phase === 'queued') return _('Download check queued');
    if (status.phase === 'running') {
      return _('Checking %s (%s)')
        .replace('%s', () => name(status.measuring || ''))
        .replace('%s', () => `${(status.done || 0) + 1}/${status.total || 0}`);
    }
    if (status.phase === 'unavailable')
      return _('Waiting for the core or eligible nodes');
    if (status.confirming) {
      return _('Confirming the speed advantage of %s').replace('%s', () =>
        name(status.confirming!),
      );
    }
    return status.phase === 'waiting'
      ? _('Waiting for the first download check')
      : '';
  }

  function detail(label: string, value: string) {
    return E('div', { class: 'fkp_dashboard-page__urltest-details__param' }, [
      E('dt', {}, label),
      E('dd', {}, value),
    ]);
  }

  function draw() {
    button.disabled = busy();
    const statusText = describe();
    const measurements = new Map(
      (status.measurements || []).map((sample) => [sample.tag, sample]),
    );
    // The round measures the pool only: show those first, fastest first, and leave the rest as
    // nodes without a measurement instead of mixing them into subscription order.
    const measured = (status.measurements || [])
      .slice()
      .sort((a, b) => (b.bytes_per_second || 0) - (a.bytes_per_second || 0));
    const measuredTags = new Set(measured.map((sample) => sample.tag));
    const order = [
      ...measured.map((sample) => sample.tag),
      ...Array.from(names.keys()).filter((tag) => !measuredTags.has(tag)),
    ];
    const connections = routes?.connections;
    const openRoutes = connections
      ? Object.entries(connections)
          .map(([tag, count]) => `${name(tag)} (${count})`)
          .join(', ')
      : '';
    content.replaceChildren(
      ...(statusText ? [E('p', { role: 'status' }, statusText)] : []),
      E('dl', { class: 'fkp_dashboard-page__urltest-details__params' }, [
        detail(_('Last download check'), clockTime(status.checked_at)),
        detail(_('Next download check'), clockTime(status.next_at)),
        detail(
          _('Route for new connections'),
          routes?.selected.map(name).join(' → ') || _('Unavailable'),
        ),
        detail(
          _('Open connections in this section'),
          connections
            ? openRoutes || _('No open connections')
            : _('Unavailable'),
        ),
      ]),
      E(
        'div',
        { class: 'fkp_dashboard-page__urltest-details__table' },
        Array.from(order, (tag) =>
          E('div', { class: 'fkp_dashboard-page__urltest-details__row' }, [
            E(
              'b',
              { class: 'fkp_dashboard-page__urltest-details__row-name' },
              name(tag),
            ),
            E(
              'span',
              { class: 'fkp_dashboard-page__urltest-details__row-meta' },
              measurementText(measurements.get(tag)),
            ),
          ]),
        ),
      ),
    );
  }

  const poll = createPollChain(
    async () => {
      if (
        !element.isConnected ||
        !document.body.classList.contains('modal-overlay-active')
      ) {
        poll.stop();
        return;
      }
      const live = Date.now() - lastLiveRead >= 10000;
      const response = await ForkopShellMethods.downloadCheckStatus(
        info.code,
        live,
      );
      if (!poll.active) return;
      readFailed = !response.success;
      if (response.success) {
        if (busy() && response.data.phase === 'complete') lastLiveRead = 0;
        status = response.data;
      }
      if (live) {
        routes = response.success ? response.data.routes : null;
        lastLiveRead = Date.now();
      }
      draw();
    },
    () => (busy() || status.confirming ? 1500 : 5000),
  );

  draw();
  return { element, start: () => poll.start(0), stop: () => poll.stop() };
}
