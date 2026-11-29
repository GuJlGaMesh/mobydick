let fs = require("fs");
let common = require("core.common");
let exec = require("core.exec");
let checks = require("config.warp_recovery");
let constants = require("singbox.constants");

let paths = { dir: "/var/run/forkop/warp" };
const SERVICE = "forkop-warp";
const LOOPBACK = constants.SERVICE_MIXED_INBOUND_ADDRESS;
const PORT = constants.WARP_BRIDGE_PORT;
const DNS_ADDRESS = "127.107.0.1";
const BOOTSTRAP_ADDRESS = "127.107.0.2";
const DNS_TAG = "main-dns";
const BOOTSTRAP_TAG = "main-bootstrap";
const PROBE_USER = "probe";

function valid_id(id) {
    return match(id, /^[A-Za-z0-9_-]+$/) != null;
}

function path(id) {
    if (!valid_id(id))
        die("Invalid WARP tunnel section name");
    return paths.dir + "/" + id + ".conf";
}

function cache_path(id, profile) {
    return path(id) + "." + checks.check_password(sprintf("%J", [
        profile.id, profile.auth_token, profile.private_key, profile.license_key
    ])) + ".db";
}

function ids() {
    let plan = common.read_json_file(paths.dir + "/instances.json");
    return type(plan) == "array" ? filter(plan, valid_id) : [];
}

function secret() {
    let file = paths.dir + "/secret";
    let value = fs.readfile(file);
    if (value != null)
        return value;
    if (!common.ensure_dir(common.parent_dir(paths.dir)) ||
        !(fs.mkdir(paths.dir, 0700) || fs.lstat(paths.dir)?.type == "directory") ||
        !fs.chmod(paths.dir, 0700))
        die("Failed to create the private WARP runtime directory");
    let random = fs.open("/dev/urandom", "r");
    let bytes = random == null ? null : random.read(24);
    if (random != null)
        random.close();
    if (length(bytes) != 24)
        die("Failed to generate the WARP loopback password");
    value = b64enc(bytes);
    if (!common.write_file_atomic(file, value))
        die("Failed to save the WARP loopback password");
    return value;
}

function probe_password(password, profile_id) {
    return password + checks.check_password(profile_id);
}

function socks(tag, address, port, user) {
    return { type: "socks", tag, server: address, server_port: port, bind_interface: "lo",
        ...(user ?? {}) };
}

// DNS for proxied destinations and DNS for dialing a server have different defaults.
// Hand both kinds back to the main core, which owns the configured upstreams and hosts.
function dns_bridge(config, rules, tag, address, server) {
    push(config.inbounds, { type: "direct", tag, listen: address, listen_port: PORT, network: "tcp" });
    push(rules, { inbound: tag, action: "hijack-dns" });
    let hosts = filter(config.dns.rules, (rule) => rule.server == constants.HOSTS_DNS_SERVER_TAG && rule.domain)[0];
    return [ ...(hosts ? [ { ...hosts, inbound: tag } ] : []), { inbound: tag, action: "route", server } ];
}

function isolated_config(config, endpoint, id, address, password, cascade_users, cascade_routes) {
    let outbounds = [];
    if (endpoint.detour) {
        push(cascade_users, { username: id, password });
        push(cascade_routes, { inbound: constants.WARP_DETOUR_INBOUND_TAG, auth_user: id, action: "route", outbound: endpoint.detour });
        push(outbounds, socks("main-detour", LOOPBACK, PORT, { username: id, password, udp_over_tcp: true }));
        endpoint.detour = "main-detour";
    }
    if (endpoint.profile.detour) {
        push(outbounds, socks("main-profile", LOOPBACK, constants.WARP_PROFILES_MIXED_INBOUND_PORT));
        endpoint.profile.detour = "main-profile";
    }

    let servers = [ { type: "tcp", tag: DNS_TAG, server: DNS_ADDRESS, server_port: PORT, bind_interface: "lo" } ];
    let resolver = DNS_TAG;
    if (config.route.default_domain_resolver != config.dns.final) {
        push(servers, { type: "tcp", tag: BOOTSTRAP_TAG, server: BOOTSTRAP_ADDRESS, server_port: PORT, bind_interface: "lo" });
        resolver = BOOTSTRAP_TAG;
    }

    return {
        log: config.log,
        inbounds: [ { type: "socks", tag: "warp-in", listen: address, listen_port: PORT,
            users: [ { username: id, password }, { username: PROBE_USER, password: probe_password(password, endpoint.profile.id) } ] } ],
        dns: { servers, final: DNS_TAG, strategy: config.dns.strategy, timeout: config.dns.timeout },
        outbounds,
        endpoints: [ endpoint ],
        route: { final: endpoint.tag, default_domain_resolver: resolver, default_mark: config.route.default_mark,
            ...(config.route.default_interface ? { default_interface: config.route.default_interface } : {}) },
        experimental: { cache_file: { enabled: true, path: cache_path(id, endpoint.profile), store_warp_config: true } }
    };
}

// Keep the public outbound tag and the main core's selectors, routes and capture.
// Each opted-in WARP endpoint gets a loopback SOCKS hop supporting both TCP and UDP.
function isolate(config, tunnels, password) {
    let ordered = sort(values(tunnels));
    if (length(ordered) == 0)
        return {};
    if (length(ordered) > 65533)
        die("Too many isolated WARP tunnels");

    let instances = {};
    let cascade_users = [];
    let cascade_routes = [];
    config.endpoints = filter(config.endpoints, (endpoint) => {
        let id = tunnels[endpoint.tag];
        if (id == null)
            return true;
        let slot = index(ordered, id) + 3;
        let address = sprintf("127.107.%d.%d", int(slot / 256), slot % 256);
        instances[id] = isolated_config(config, endpoint, id, address, password, cascade_users, cascade_routes);
        push(config.outbounds, socks(endpoint.tag, address, PORT, { username: id, password, udp_over_tcp: true }));
        return false;
    });

    let rules = [];
    let dns_rules = dns_bridge(config, rules, constants.WARP_DNS_INBOUND_TAG, DNS_ADDRESS, config.dns.final);
    if (config.route.default_domain_resolver != config.dns.final)
        push(dns_rules, ...dns_bridge(config, rules, constants.WARP_BOOTSTRAP_INBOUND_TAG,
            BOOTSTRAP_ADDRESS, config.route.default_domain_resolver));
    if (length(cascade_users) > 0) {
        let tag = constants.WARP_DETOUR_INBOUND_TAG;
        push(config.inbounds, { type: "socks", tag, listen: LOOPBACK, listen_port: PORT, users: cascade_users });
        push(rules, ...cascade_routes, { inbound: tag, action: "reject" });
    }
    config.route.rules = [ ...rules, ...config.route.rules ];
    config.dns.rules = [ ...dns_rules, ...config.dns.rules ];
    return instances;
}

function write_plan(instances) {
    let plan = paths.dir + "/instances.json";
    if (length(instances) == 0) {
        fs.unlink(plan);
        return;
    }
    let text = sprintf("%J\n", keys(instances));
    if (fs.readfile(plan) != text && !common.write_file_atomic(plan, text))
        die("Failed to save the WARP service configuration");
}

function clean_cache(id) {
    let config = path(id);
    if (fs.stat(config + ".previous") != null)
        return;
    let active = common.read_json_file(config)?.experimental?.cache_file?.path;
    // The core keeps WARP data in a directory next to the Bolt database.
    for (let file in fs.glob(config + ".*.db*")) {
        if (file != active && (active == null || index(file, active + ".") != 0))
            common.remove_tree(file);
    }
    for (let file in fs.glob(config + ".*.tmp"))
        fs.unlink(file);
}

function remove_unused(tunnels) {
    for (let name in fs.lsdir(paths.dir) ?? []) {
        let id = match(name, /^([A-Za-z0-9_-]+)\.conf(?:\.|$)/)?.[1];
        if (id != null && index(tunnels, id) < 0)
            common.remove_tree(paths.dir + "/" + name);
    }
}

function instance(id) {
    let config = path(id);
    return { command: [ "/usr/bin/sing-box", "--disable-color", "-c", config, "run" ],
        file: [ config ], respawn: [ "3600", "5", "0" ], stderr: true };
}

function call(method, options) {
    return exec.ok([ "ubus", "call", "service", method, sprintf("%J", { name: SERVICE, ...options }) ]);
}

function stop() {
    if (fs.stat(paths.dir) != null)
        call("delete", {});
}

function sync(tunnels) {
    if (length(tunnels) == 0) {
        stop();
        return true;
    }
    let instances = {};
    for (let id in tunnels)
        instances[id] = instance(id);
    return call("set", { instances });
}

// procd compares the declared file's contents and replaces only this instance.
function apply(id) {
    return call("add", { instances: { [id]: instance(id) } });
}

function pid(id) {
    let services = common.parse_json(exec.output([ "ubus", "call", "service", "list", sprintf("%J", { name: SERVICE }) ]));
    let process = services?.[SERVICE]?.instances?.[id];
    return process?.running ? (process.pid ?? 0) : 0;
}

return { paths, isolate, secret, path, cache_path, clean_cache, remove_unused, ids, write_plan, stop, sync, apply, pid,
    probe_password, PROBE_USER };
