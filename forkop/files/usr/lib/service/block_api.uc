let fs = require("fs");
let block_api_config = require("config.block_api");
let common = require("core.common");
let constants = require("core.constants");
let exec = require("core.exec");
let lock = require("service.lock");
let live_block_api = require("singbox.block_api");

const CONFIG = constants.FORKOP_CONFIG_NAME;
const MAX_BODY_BYTES = 128;
const RELOAD_EVENT = { type: "config.change", data: { package: CONFIG } };

let paths = { lock: "/var/run/forkop/block-api.lock", runtime_lock: constants.FORKOP_RUNTIME_LOCK };

function error_reply(status, error) {
    return { status, body: { error } };
}

function allowed_client(settings, address) {
    let remote = iptoarr(address ?? "");
    if (remote == null)
        return false;
    let remote_key = join(".", remote);
    for (let client in common.list_option(settings, "block_api_clients")) {
        let allowed = iptoarr(client);
        if (allowed != null && join(".", allowed) == remote_key)
            return true;
    }
    return false;
}

function save_state(cursor, name, changed, enabled) {
    return !changed || (cursor.set(CONFIG, name, "enabled", enabled ? "1" : "0") && cursor.commit(CONFIG));
}

function switch_live(cursor, target, changed, enabled) {
    let owner = common.own_pid();
    if (!lock.acquire(paths.runtime_lock, owner))
        return error_reply("409 Conflict", "Forkop is applying another configuration");
    let reply;
    try {
        if (!save_state(cursor, target.name, changed, enabled))
            reply = error_reply("500 Internal Server Error", "Could not save the block section");
        else if (live_block_api.apply(target, enabled))
            reply = { status: "200 OK", body: { enabled, changed } };
        else
            reply = { status: "503 Service Unavailable", body: { enabled, changed, error: "State saved but the live Block rule could not be confirmed" } };
    }
    catch (e) {
        warn(e.message, "\n");
        reply = error_reply("500 Internal Server Error", "Could not update the live Block rule");
    }
    lock.release(paths.runtime_lock, owner);
    return reply;
}

function block_config(cursor, address, enabled) {
    let settings = cursor.get_all(CONFIG, "settings");
    if (!allowed_client(settings, address))
        return error_reply("403 Forbidden", "Client address is not allowed");

    if (enabled != null) {
        // libuci also reads the default delta directory. Do not commit any changes staged there.
        let changes = cursor.changes(CONFIG);
        if (changes == null)
            return error_reply("500 Internal Server Error", "Could not check for pending UCI changes");
        if (length(changes[CONFIG] ?? []) > 0)
            return error_reply("409 Conflict", "Forkop has pending UCI changes");
    }

    let matches = block_api_config.sections(cursor, settings);
    if (length(matches) == 0)
        return error_reply("404 Not Found", "The block section was not found");
    if (length(matches) > 1)
        return error_reply("409 Conflict", "Multiple Block sections have this name");

    let section = matches[0];
    let name = section[".name"];
    let current = common.bool_option(section, "enabled", true);
    if (enabled == null)
        return { status: "200 OK", body: { enabled: current } };

    let changed = current != enabled;
    let target = block_api_config.live_target(settings, section);
    if (target != null && live_block_api.configured(settings, target))
        return switch_live(cursor, target, changed, enabled);
    if (!save_state(cursor, name, changed, enabled))
        return error_reply("500 Internal Server Error", "Could not save the block section");

    // Request the normal procd reload even on retries, without holding the HTTP connection open.
    let body = { enabled, changed };
    if (!exec.ok([ "ubus", "-t", "2", "call", "service", "event", sprintf("%J", RELOAD_EVENT) ]))
        return { status: "503 Service Unavailable", body: { ...body, error: "State saved but reload could not be requested" } };
    return { status: "202 Accepted", body };
}

function get_enabled(address) {
    let cursor = require("uci").cursor();
    // Loading by absolute path reads the committed file without UCI deltas.
    if (cursor == null || !cursor.load("/etc/config/" + CONFIG))
        return error_reply("500 Internal Server Error", "Could not load the Forkop configuration");
    return block_config(cursor, address, null);
}

function save_and_request_reload(savedir, address, enabled) {
    // Keep a failed commit's delta out of the system UCI staging directory.
    let delta = savedir + "/" + CONFIG;
    if (fs.stat(delta) != null && !fs.unlink(delta))
        return error_reply("500 Internal Server Error", "Could not clear the block request's UCI changes");
    let cursor = require("uci").cursor("/etc/config", savedir);
    if (cursor == null || !cursor.load(CONFIG))
        return error_reply("500 Internal Server Error", "Could not load the Forkop configuration");
    return block_config(cursor, address, enabled);
}

function set_enabled(address, enabled) {
    let owner = common.own_pid();
    if (!lock.acquire(paths.lock, owner))
        return error_reply("409 Conflict", "Another block request is in progress");

    let savedir = paths.lock + ".uci";
    let reply;
    try {
        reply = save_and_request_reload(savedir, address, enabled);
    }
    catch (e) {
        warn(e.message, "\n");
        reply = error_reply("500 Internal Server Error", "Could not update the block section");
    }
    fs.unlink(savedir + "/" + CONFIG);
    fs.rmdir(savedir);
    lock.release(paths.lock, owner);
    return reply;
}

function handle_request(env, read_body) {
    if (env.PATH_INFO)
        return error_reply("404 Not Found", "Unknown path");
    if (env.REQUEST_METHOD != "GET" && env.REQUEST_METHOD != "POST")
        return error_reply("405 Method Not Allowed", "Use GET or POST");
    if (env.HTTP_ORIGIN != null)
        return error_reply("403 Forbidden", "Use a direct HTTP client");
    if (env.REQUEST_METHOD == "GET")
        return get_enabled(env.REMOTE_ADDR);
    let content_type = lc(trim(split(env.CONTENT_TYPE ?? "", ";")[0] ?? ""));
    if (content_type != "application/json")
        return error_reply("415 Unsupported Media Type", "Use application/json");

    let content_length = env.CONTENT_LENGTH ?? "";
    if (!match(content_length, /^[0-9]+$/))
        return error_reply("400 Bad Request", "Provide a JSON request body with Content-Length");
    let size = int(content_length, 10);
    if (size <= 0)
        return error_reply("400 Bad Request", "Provide a JSON request body");
    if (size > MAX_BODY_BYTES)
        return error_reply("413 Content Too Large", "The request body is too large");

    let body = read_body(size);
    let request = length(body ?? "") == size ? common.parse_json(body) : null;
    if (type(request) != "object" || type(request.enabled) != "bool" || length(keys(request)) != 1)
        return error_reply("400 Bad Request", "Provide an enabled boolean");
    return set_enabled(env.REMOTE_ADDR, request.enabled);
}

function run() {
    let reply;
    try {
        reply = handle_request(getenv(), (size) => fs.stdin.read(size));
    }
    catch (e) {
        warn(e.message, "\n");
        reply = error_reply("500 Internal Server Error", "Could not process the block request");
    }

    print("Status: ", reply.status, "\r\n");
    if (reply.status == "405 Method Not Allowed")
        print("Allow: GET, POST\r\n");
    print("Content-Type: application/json\r\nCache-Control: no-store\r\n\r\n");
    common.write_json(reply.body);
    return 0;
}

return { paths, handle_request, run };
