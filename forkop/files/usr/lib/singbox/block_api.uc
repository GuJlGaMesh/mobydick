let fs = require("fs");
let common = require("core.common");
let constants = require("singbox.constants");

function ruleset(target) {
    return { type: "local", tag: target.tag, format: "source", path: "/var/run/forkop/" + target.tag + ".json" };
}

function write(target, enabled, force) {
    let path = ruleset(target).path;
    let rules = enabled ? [ { network: [ "tcp", "udp" ] } ] : [];
    let text = sprintf("%J\n", { version: 1, rules });
    return (!force && fs.readfile(path) == text) || common.write_file_atomic(path, text);
}

function configured(settings, target) {
    let config = common.read_json_file(constants.config_path(settings));
    let definition = ruleset(target);
    return length(filter(config?.route?.rule_set ?? [], (entry) =>
        entry.tag == definition.tag && entry.type == definition.type && entry.path == definition.path)) == 1;
}

function revision(clash, controller, path) {
    let reply = clash.exchange(controller, "GET", path, { connect_seconds: 1, seconds: 1 });
    if (reply?.status != 200)
        return null;
    let value = common.parse_json(reply.body)?.revision;
    return type(value) == "int" ? value : null;
}

function matches_host(target, host) {
    host = lc(trim(common.as_string(host)));
    if (substr(host, -1) == ".")
        host = substr(host, 0, length(host) - 1);
    if (index(target.domain, host) >= 0)
        return true;
    for (let suffix in target.domain_suffix) {
        let boundary = substr(suffix, 0, 1) == "." ? suffix : "." + suffix;
        if (host == suffix || substr(host, -length(boundary)) == boundary)
            return true;
    }
    return false;
}

function close_matches(clash, controller, target) {
    let reply = clash.exchange(controller, "GET", "/connections", { connect_seconds: 1, seconds: 1 });
    if (reply?.status != 200)
        return false;
    let payload = common.parse_json(reply.body);
    if (type(payload) != "object")
        return false;
    let connections = common.array_or_empty(payload.connections);
    let closed = true;
    for (let connection in connections) {
        if (!matches_host(target, connection.metadata?.host) || !match(connection.id ?? "", /^[a-zA-Z0-9_-]+$/))
            continue;
        let result = clash.exchange(controller, "DELETE", "/connections/" + connection.id, { connect_seconds: 1, seconds: 1 });
        if (result?.status != 204 && result?.status != 404)
            closed = false;
    }
    return closed;
}

function apply(target, enabled) {
    let clash = require("singbox.clash_api");
    let controller = clash.controller();
    let path = "/providers/rules/" + target.tag;
    let before = revision(clash, controller, path);
    if (before == null || !write(target, enabled, true))
        return false;

    for (let i = 0; i < 20; i++) {
        sleep(50);
        let current = revision(clash, controller, path);
        if (current == null)
            return false;
        if (current > before)
            return !enabled || close_matches(clash, controller, target);
    }
    return false;
}

return { ruleset, write, configured, apply };
