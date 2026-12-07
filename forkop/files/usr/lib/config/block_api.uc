let common = require("core.common");
let connections = require("config.connections");
let rulesets = require("singbox.rulesets");

const CONFIG = require("core.constants").FORKOP_CONFIG_NAME;

function sections(cursor, settings) {
    let reference = trim(common.option(settings, "block_api_section", ""));
    let name = reference || "block";
    let by_id = cursor.get_all(CONFIG, name);
    let block_id = by_id?.[".type"] == "section" && by_id.action == "block";
    if (reference != "" && block_id)
        return [ by_id ];

    let matches = [];
    cursor.foreach(CONFIG, "section", function(section) {
        if (section.action == "block" && connections.section_display_name(section) == name)
            push(matches, section);
    });
    if (length(matches) == 0 && block_id)
        push(matches, by_id);
    return matches;
}

// Holding FakeIP while a section is disabled is useful for domain-only rules.
// Other rules may require a change to the kernel capture table as well.
function live_target(settings, section) {
    if (section?.action != "block" || length(common.list_option(settings, "block_api_clients")) == 0)
        return null;
    let destinations = connections.destinations(section);
    if (length(destinations.domain) + length(destinations.domain_suffix) == 0 ||
        length(destinations.domain_keyword) || length(destinations.domain_regex) || length(destinations.ip_cidr) ||
        length(connections.rule_sets(section)) || length(connections.rule_sets_with_subnets(section)) ||
        length(connections.community_lists(section)) || connections.rule_ports_csv(section) != "" ||
        connections.device_matchers(section, "source_ip_cidr").selected ||
        connections.device_matchers(section, "fully_routed_ips").selected)
        return null;

    let name = section[".name"];
    let tag = "block-api-" + rulesets.custom_reference_tag(sprintf("%J", [ name, destinations.domain, destinations.domain_suffix ]));
    return { name, tag, domain: destinations.domain, domain_suffix: destinations.domain_suffix };
}

return { sections, live_target };
