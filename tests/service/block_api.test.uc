let t = require("t");
let stub = require("stub");
let fixture = require("fixture");
let uci = require("uci");
let api = require("service.block_api");
let block_config = require("config.block_api");
let live_api = require("singbox.block_api");
let common = require("core.common");

const CLIENT = "192.168.1.50";

function seed_rules(settings, sections) {
    api.paths.lock = stub.tmpdir() + "/block-api.lock";
    api.paths.runtime_lock = stub.tmpdir() + "/runtime.lock";
    fixture.seed({ settings, section: sections });
}

function seed(settings, action) {
    seed_rules(settings, [
        { ".name": "block", action, enabled: "1" },
        { ".name": "other", action: "block", enabled: "1" }
    ]);
}

function request(body, env) {
    return api.handle_request({
        REQUEST_METHOD: "POST",
        REMOTE_ADDR: CLIENT,
        CONTENT_TYPE: "application/json",
        CONTENT_LENGTH: "" + length(body),
        ...(env ?? {})
    }, (size) => substr(body, 0, size));
}

t.test("the block API denies requests without an allowed source and rejects browser POSTs", () => {
    seed({}, "block");
    t.matches(request('{"enabled":false}').status, /^403 /);

    seed({ block_api_clients: [ CLIENT ] }, "block");
    t.matches(request('{"enabled":false}', { REMOTE_ADDR: "192.168.1.51" }).status, /^403 /);
    t.matches(request('{"enabled":false}', { HTTP_ORIGIN: "null" }).status, /^403 /);
    t.matches(request('{"enabled":false}', { REQUEST_METHOD: "PUT" }).status, /^405 /);
    t.matches(request('{"enabled":"false"}').status, /^400 /);
    t.eq(uci.__commits(), []);
});

t.test("GET reads the selected rule without reading a body, writing UCI or requesting a reload", () => {
    seed({ block_api_clients: [ CLIENT ], block_api_section: "other" }, "block");
    let cursor = uci.cursor();
    cursor.set("forkop", "other", "enabled", "0");
    cursor.commit("forkop");
    stub.commands([]);
    let reply = api.handle_request({ REQUEST_METHOD: "GET", REMOTE_ADDR: CLIENT },
        () => die("GET must not read a body"));
    let denied = request("", { REQUEST_METHOD: "GET", REMOTE_ADDR: "192.168.1.51" });
    let commands = stub.calls();
    stub.restore();

    t.eq(reply, { status: "200 OK", body: { enabled: false } });
    t.matches(denied.status, /^403 /);
    t.eq(uci.__commits(), [ "forkop" ]);
    t.eq(commands, []);
});

t.test("GET uses the default Block rule and refuses a missing or invalid rule", () => {
    seed({ block_api_clients: [ CLIENT ] }, "block");
    t.eq(request("", { REQUEST_METHOD: "GET" }), { status: "200 OK", body: { enabled: true } });

    for (let selected in [ "block", "removed" ]) {
        seed({ block_api_clients: [ CLIENT ], block_api_section: selected }, "bypass");
        t.matches(request("", { REQUEST_METHOD: "GET" }).status, /^404 /);
    }
});

t.test("the default matches the LuCI name before the legacy UCI identifier", () => {
    seed_rules({ block_api_clients: [ CLIENT ] }, [
        { ".name": "block", label: "Other rule", action: "block", enabled: "1" },
        { ".name": "section_827162", label: "block", action: "block", enabled: "0" }
    ]);
    t.eq(request("", { REQUEST_METHOD: "GET" }), { status: "200 OK", body: { enabled: false } });

    stub.commands([ [ "ubus -t 2 call service event", {} ] ]);
    let applied = request('{"enabled":true}');
    stub.restore();

    t.eq(applied, { status: "202 Accepted", body: { enabled: true, changed: true } });
    let cursor = uci.cursor();
    t.eq(cursor.get("forkop", "section_827162", "enabled"), "1");
    t.eq(cursor.get("forkop", "block", "enabled"), "1");
});

t.test("the API accepts a configured LuCI name and ignores non-Block rules", () => {
    seed_rules({ block_api_clients: [ CLIENT ], block_api_section: "Family controls" }, [
        { ".name": "skip", label: "Family controls", action: "bypass", enabled: "1" },
        { ".name": "section_2", label: "Family controls", action: "block", enabled: "0" }
    ]);
    t.eq(request("", { REQUEST_METHOD: "GET" }), { status: "200 OK", body: { enabled: false } });
});

t.test("the API refuses to switch an ambiguous LuCI name", () => {
    seed_rules({ block_api_clients: [ CLIENT ] }, [
        { ".name": "section_1", label: "block", action: "block" },
        { ".name": "section_2", label: "block", action: "block" }
    ]);
    t.matches(request("", { REQUEST_METHOD: "GET" }).status, /^409 /);
    t.matches(request('{"enabled":false}').status, /^409 /);
    t.eq(uci.__commits(), []);
});

t.test("the block API saves only the named rule and requests a reload on retries", () => {
    seed({ block_api_clients: [ CLIENT ] }, "block");
    stub.commands([ [ "ubus -t 2 call service event", {} ] ]);
    let disabled = request('{"enabled":false}');
    let retried = request('{"enabled":false}');
    let commands = stub.calls();
    stub.restore();

    t.eq(disabled, { status: "202 Accepted", body: { enabled: false, changed: true } });
    t.eq(retried, { status: "202 Accepted", body: { enabled: false, changed: false } });
    t.eq(uci.__commits(), [ "forkop" ]);
    let cursor = uci.cursor();
    t.eq([ cursor.get("forkop", "block", "enabled"), cursor.get("forkop", "other", "enabled") ], [ "0", "1" ]);
    t.eq(map(commands, (entry) => json(entry.argv[6])), [
        { type: "config.change", data: { package: "forkop" } },
        { type: "config.change", data: { package: "forkop" } }
    ]);
});

t.test("the selected Block rule can be turned off and on without changing the default rule", () => {
    seed({ block_api_clients: [ CLIENT ], block_api_section: "other" }, "block");
    stub.commands([ [ "ubus -t 2 call service event", {} ] ]);
    let disabled = request('{"enabled":false}');
    let cursor = uci.cursor();
    let after_disable = [ cursor.get("forkop", "block", "enabled"), cursor.get("forkop", "other", "enabled") ];
    let enabled = request('{"enabled":true}');
    stub.restore();

    t.eq(disabled, { status: "202 Accepted", body: { enabled: false, changed: true } });
    t.eq(after_disable, [ "1", "0" ]);
    t.eq(enabled, { status: "202 Accepted", body: { enabled: true, changed: true } });
    t.eq(uci.cursor().get("forkop", "other", "enabled"), "1");
});

t.test("a prepared domain-only rule switches without requesting a service reload", () => {
    let settings = { config_path: stub.tmpdir() + "/sing-box.json", block_api_clients: [ CLIENT ] };
    let section = { ".name": "section_827162", label: "block", action: "block", destinations: "target.example", enabled: "0" };
    seed_rules(settings, [ section ]);
    let target = block_config.live_target(settings, section);
    t.ok(common.write_file(settings.config_path, sprintf("%J", { route: { rule_set: [ live_api.ruleset(target) ] } })));
    let calls = [];
    let previous = live_api.apply;
    live_api.apply = (rule, enabled) => { push(calls, [ rule.tag, enabled ]); return true; };
    stub.commands([]);
    let enabled = request('{"enabled":true}');
    let disabled = request('{"enabled":false}');
    let commands = stub.calls();
    stub.restore();
    live_api.apply = previous;

    t.eq(enabled, { status: "200 OK", body: { enabled: true, changed: true } });
    t.eq(disabled, { status: "200 OK", body: { enabled: false, changed: true } });
    t.eq(calls, [ [ target.tag, true ], [ target.tag, false ] ]);
    t.eq(commands, []);
    t.eq(uci.cursor().get("forkop", section[".name"], "enabled"), "0");
});

t.test("the block API refuses a selected rule that no longer has the Block action", () => {
    for (let selected in [ "block", "removed" ]) {
        seed({ block_api_clients: [ CLIENT ], block_api_section: selected }, "bypass");
        t.matches(request('{"enabled":false}').status, /^404 /);
        t.eq(uci.__commits(), []);
    }
});

t.test("the block API requires action block and reports a saved state if it cannot request reload", () => {
    seed({ block_api_clients: [ CLIENT ] }, "bypass");
    t.matches(request('{"enabled":false}').status, /^404 /);
    t.eq(uci.__commits(), []);

    seed({ block_api_clients: [ CLIENT ] }, "block");
    stub.commands([ [ "ubus -t 2 call service event", { status: 1 } ] ]);
    let unavailable = request('{"enabled":false}');
    stub.restore();
    t.matches(unavailable.status, /^503 /);
    t.eq(unavailable.body.enabled, false);
    t.eq(uci.cursor().get("forkop", "block", "enabled"), "0");
});

t.done();
