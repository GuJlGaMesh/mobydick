import {
  DEFAULT_DOWNLOAD_TEST_URL,
  FORKOP_UCI_PACKAGE,
  LATENCY_TEST_URL_OPTIONS,
} from '../../../constants';
import { validateUrlField } from '../../../validators/validateUrl';
import {
  childItemNameCheck,
  isExistingChildItem,
  parentSectionIdForItem,
} from '../../cbi/childItems';
import { childPendingSettingsStore } from '../../cbi/itemSettings';
import {
  addDynamicListItem,
  updateDynamicListItemLabel,
} from '../../cbi/listItems';
import { normalizeDynamicListItems } from '../../cbi/listValues';
import { showChildItemSettingsModal } from '../../cbi/modal';
import { message } from '../../../validators/messages';
import {
  addExpectedStatusOption,
  addGroupHealthCheckTailOptions,
} from './healthCheck';
import {
  addServerFilterOptions,
  groupServerFilterDescriptions,
} from './serverFilters';
import {
  nextSectionChildName,
  validateSectionChildListName,
} from './outboundNames';
import { currentOptionValue, optionMapValue } from './subscriptions/model';
import {
  singBoxDurationSeconds,
  validateRequiredSingBoxDuration,
} from '../../../validators/validateSingBoxDuration';

function validateUrlTestTolerance(value: unknown) {
  const normalized = `${value ?? ''}`.trim();
  if (!normalized) {
    return message.required();
  }
  return /^[0-9]+$/.test(normalized) && Number(normalized) <= 10000
    ? true
    : message.wholeNumber(0, 10000);
}

function urlTestSettingsKeys() {
  return [
    'name',
    'check_mode',
    'check_interval',
    'pool_size',
    'scan_interval',
    'idle_interval',
    'reaction_interval',
    'tolerance',
    'testing_url',
    'download_url',
    'expected_status',
    'idle_timeout',
    'interrupt_exist_connections',
    'server_filter_mode',
    'include_outbounds',
    'include_regex',
    'exclude_outbounds',
    'exclude_types',
    'exclude_regex',
  ];
}

export function urlTestChildDefaults() {
  return {
    check_mode: 'download',
    check_interval: '3m',
    pool_size: '10',
    scan_interval: '1h',
    idle_interval: '30m',
    reaction_interval: '10s',
    download_url: DEFAULT_DOWNLOAD_TEST_URL,
    tolerance: '50',
    testing_url: 'https://www.gstatic.com/generate_204',
    expected_status: '*',
    idle_timeout: '30m',
    interrupt_exist_connections: '0',
    server_filter_mode: 'all',
  };
}

function defaultUrlTestSettings(name: string, existing = false) {
  return {
    name: `${name || ''}`,
    ...urlTestChildDefaults(),
    // Groups saved before download mode became the default carry no check_mode; keep reading them
    // as the latency URLTest the backend still builds for them.
    ...(existing
      ? { check_mode: 'latency', pool_size: '0', reaction_interval: '30s' }
      : {}),
  };
}

function addUrlTestItemOptions(
  itemSection: CBISection,
  options: Partial<ChildItemDialogContext> = {},
) {
  const parentSectionForItem =
    typeof options.parentSectionId === 'function'
      ? options.parentSectionId
      : parentSectionIdForItem;

  let o = itemSection.option(form.Value, 'name', _('Group name'));
  o.load = function (itemId: string) {
    return optionMapValue(this, itemId, 'name') || '';
  };
  o.validate = childItemNameCheck(options);

  o = itemSection.option(form.ListValue, 'check_mode', _('Check mode'));
  o.value('latency', _('Latency'));
  o.value('download', _('Download speed'));
  o.default = 'latency';

  o = itemSection.option(
    form.Value,
    'testing_url',
    _('Check URL'),
    _('Latency measurement for every server'),
  );
  o.default = 'https://www.gstatic.com/generate_204';
  o.retain = true;
  o.depends('check_mode', 'latency');
  LATENCY_TEST_URL_OPTIONS.forEach((value: string) => o.value(value));
  o.validate = function (_itemId: string, value: unknown) {
    return validateUrlField(value);
  };

  const expectedStatus = addExpectedStatusOption(itemSection);
  expectedStatus.retain = true;
  expectedStatus.depends('check_mode', 'latency');

  o = itemSection.option(
    form.Value,
    'download_url',
    _('Test file URL'),
    _(
      'Each check downloads 512 KiB through every node selected by the group filters. The URL must return a 512 KiB file or support HTTP Range.',
    ),
  );
  o.default = DEFAULT_DOWNLOAD_TEST_URL;
  o.retain = true;
  o.depends('check_mode', 'download');
  o.validate = function (_itemId: string, value: unknown) {
    return validateUrlField(value);
  };

  o = itemSection.option(
    form.Value,
    'pool_size',
    _('Speed test pool size'),
    _(
      'Measure only this many fastest nodes each round, and scan every node again on the interval below. 0 measures every node every round.',
    ),
  );
  o.default = '0';
  o.retain = true;
  o.rmempty = true;
  o.depends('check_mode', 'download');
  o.validate = function (_itemId: string, value: unknown) {
    const text = `${value ?? ''}`.trim();
    if (text === '') return true;
    if (!/^[0-9]+$/.test(text)) return _('Enter a whole number');
    return Number(text) > 64 ? _('Use 64 nodes or fewer') : true;
  };

  o = itemSection.option(
    form.Value,
    'scan_interval',
    _('Full scan interval'),
    _(
      'How often to measure every node again to find a better one. Used when the pool size is above 0.',
    ),
  );
  o.default = '1h';
  o.retain = true;
  o.depends('check_mode', 'download');
  o.validate = function (_itemId: string, value: unknown) {
    const valid = validateRequiredSingBoxDuration(value);
    if (valid !== true) return valid;
    return singBoxDurationSeconds(value)! < 60
      ? _('Full scans need an interval of at least one minute')
      : true;
  };

  o = itemSection.option(
    form.Value,
    'idle_interval',
    _('Idle check interval'),
    _(
      'How often to check while the section has no open connections. The first connection starts a check right away.',
    ),
  );
  o.default = '30m';
  o.retain = true;
  o.depends('check_mode', 'download');
  o.validate = function (itemId: string, value: unknown) {
    const valid = validateRequiredSingBoxDuration(value);
    if (valid !== true) return valid;
    if (singBoxDurationSeconds(value)! < 60)
      return _('The idle interval needs at least one minute');
    const check = singBoxDurationSeconds(
      currentOptionValue(this, itemId, 'check_interval'),
    );
    return check != null && singBoxDurationSeconds(value)! < check
      ? _('The idle interval cannot be shorter than the check interval')
      : true;
  };

  o = itemSection.option(
    form.Value,
    'reaction_interval',
    _('New connection reaction'),
    _(
      'How soon to start a check after a connection appears. Lower reacts faster and costs more CPU.',
    ),
  );
  o.default = '30s';
  o.retain = true;
  o.depends('check_mode', 'download');
  o.validate = function (_itemId: string, value: unknown) {
    const valid = validateRequiredSingBoxDuration(value);
    if (valid !== true) return valid;
    const seconds = singBoxDurationSeconds(value)!;
    return seconds < 5 || seconds > 60
      ? _('Use a reaction interval between 5 and 60 seconds')
      : true;
  };

  o = itemSection.option(
    form.Value,
    'check_interval',
    _('Check interval'),
    _('How often every server of the group is checked'),
  );
  o.default = '3m';
  o.validate = function (itemId: string, value: unknown) {
    const valid = validateRequiredSingBoxDuration(value);
    if (valid !== true) return valid;
    return currentOptionValue(this, itemId, 'check_mode') === 'download' &&
      singBoxDurationSeconds(value)! < 60
      ? _('Download checks need an interval of at least one minute')
      : true;
  };

  o = itemSection.option(
    form.Value,
    'tolerance',
    _('Latency difference'),
    _('Switching threshold in ms at which to move to a faster server'),
  );
  o.default = '50';
  o.retain = true;
  o.depends('check_mode', 'latency');
  o.validate = function (_itemId: string, value: unknown) {
    return validateUrlTestTolerance(value);
  };

  for (const option of addGroupHealthCheckTailOptions(
    itemSection,
    '30m',
    'check_interval',
  )) {
    option.retain = true;
    option.depends('check_mode', 'latency');
  }

  addServerFilterOptions(itemSection, parentSectionForItem, {
    groupContext: true,
    modeLabel: _('Server filter'),
    modeDescription: _('Which servers end up in the group'),
    modes: [
      { value: 'all', label: _('All servers') },
      { value: 'exclude', label: _('All except selected') },
      { value: 'include', label: _('Only selected') },
    ],
    ...groupServerFilterDescriptions(),
  });
}

export function showUrlTestSettingsModal(
  _section_id: string,
  itemValue: unknown,
  option: CBIOption,
  widget: CBIWidget,
  itemNode: Element | null,
  context: ChildItemModalContext = {},
) {
  const defaultName = context.adding
    ? nextSectionChildName(_section_id, 'URLTest')
    : '';
  return showChildItemSettingsModal(_section_id, itemValue, option, {
    typeName: 'urltest',
    valueOption: 'name',
    keys: urlTestSettingsKeys(),
    itemNode,
    defaults: (_name, existing) =>
      defaultUrlTestSettings(defaultName, existing),
    addOptions: addUrlTestItemOptions,
    validateName: (value: unknown) =>
      validateSectionChildListName(
        _section_id,
        'urltest',
        widget,
        itemNode,
        value,
      ),
    title: (name: string) => {
      const normalized = `${name || ''}`.trim();
      return !normalized || /^urltest-[a-z0-9]+-\d+$/.test(normalized)
        ? _('URLTest settings')
        : _('URLTest: %s').format(normalized);
    },
    afterSave: (
      itemId: string,
      inputValue: unknown,
      settings: ChildSettings,
      existing: boolean,
    ) => {
      const displayName = `${settings.name || inputValue || ''}`.trim();

      if (existing) {
        updateDynamicListItemLabel(itemNode, displayName);
        return;
      }

      if (context.adding) {
        addDynamicListItem(widget, displayName, displayName);
      } else {
        updateDynamicListItemLabel(itemNode, displayName);
      }
    },
  });
}

export function validateUrlTestItemsBeforeSave(
  section_id: string,
  values: unknown,
  option: CBIOption,
) {
  const store = childPendingSettingsStore(option, section_id);

  for (const value of normalizeDynamicListItems(values)) {
    const itemId = `${value || ''}`;
    let name = '';

    if (isExistingChildItem(section_id, itemId, 'urltest')) {
      name = `${uci.get(FORKOP_UCI_PACKAGE, itemId, 'name') || ''}`;
    } else if (store[itemId]) {
      name = `${store[itemId].name || ''}`;
    }

    if (!`${name || ''}`.trim()) {
      return message.item(_('URLTest'), message.fixSettings());
    }
  }

  return true;
}
