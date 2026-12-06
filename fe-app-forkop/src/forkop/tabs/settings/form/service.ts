import { FORKOP_UCI_PACKAGE } from '../../../../constants';
import { validateIP } from '../../../../validators/validateIp';
import { keepUnavailableSectionChoice } from '../../../cbi/choices';
import { getConfigListValues, getUciSectionLabel } from '../../../cbi/uci';
import { validateSingBoxPath } from '../validators';

export function addServiceOptions(section: CBISection) {
  let o = section.option(form.Value, 'config_path', _('Config File Path'));
  o.value('/etc/sing-box/config.json', 'Flash (/etc/sing-box/config.json)');
  o.value('/tmp/sing-box/config.json', 'RAM (/tmp/sing-box/config.json)');
  o.default = '/etc/sing-box/config.json';
  o.validate = function (_section_id: string, value: string) {
    return validateSingBoxPath(value, 'config.json');
  };

  o = section.option(form.Value, 'cache_path', _('Cache File Path'));
  o.value('/tmp/sing-box/cache.db', 'RAM (/tmp/sing-box/cache.db)');
  o.value(
    '/usr/share/sing-box/cache.db',
    'Flash (/usr/share/sing-box/cache.db)',
  );
  o.default = '/tmp/sing-box/cache.db';
  o.validate = function (_section_id: string, value: string) {
    return validateSingBoxPath(value, 'cache.db');
  };

  o = section.option(
    form.ListValue,
    'log_level',
    _('Log Level'),
    _('sing-box log level'),
  );
  o.value('trace', 'Trace');
  o.value('debug', 'Debug');
  o.value('info', 'Info');
  o.value('warn', 'Warn');
  o.value('error', 'Error');
  o.value('fatal', 'Fatal');
  o.value('panic', 'Panic');
  o.default = 'warn';
  o.rmempty = false;

  const blockApiSection = section.option(
    form.ListValue,
    'block_api_section',
    _('Block API section'),
  );
  blockApiSection.optional = true;
  blockApiSection.load = function (sectionId: string) {
    this.keylist = [];
    this.vallist = [];
    this.value('', `${_('Default')} (block)`);
    for (const rule of this.map.data.sections(FORKOP_UCI_PACKAGE, 'section')) {
      if (rule.action === 'block') {
        this.value(rule['.name'], getUciSectionLabel(rule));
      }
    }
    const stored = this.map.data.get(
      FORKOP_UCI_PACKAGE,
      sectionId,
      this.option,
    );
    keepUnavailableSectionChoice(this, stored);
    return stored ?? '';
  };

  const blockApiClients = section.option(
    form.DynamicList,
    'block_api_clients',
    _('Block API client IPs'),
    _(
      'Allow these IP addresses to call POST /cgi-bin/forkop-block. An empty list disables access.',
    ),
  );
  blockApiClients.placeholder = _('IP address only');
  blockApiClients.rmempty = true;
  blockApiClients.load = (sectionId: string) =>
    getConfigListValues(sectionId, 'block_api_clients');
  blockApiClients.validate = (_sectionId: string, value: string) =>
    value ? validateIP(value) : true;
}
