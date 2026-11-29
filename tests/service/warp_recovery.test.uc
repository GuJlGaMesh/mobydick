let t = require("t");
let fixture = require("fixture");
let q = require("sbconfig");
let config_checks = require("config.warp_recovery");
let recovery = require("service.warp_recovery");
let generator = require("singbox.generator");
let amnezia = require("singbox.amnezia");
let fs = require("fs");
let exec = require("core.exec");
let runtime = require("singbox.runtime");
let warp = require("singbox.warp");
let health = require("service.health");
let netstat = require("core.netstat");
let uci = require("core.uci");
let stub = require("stub");

t.test("the section supplies YouTube and explicit domain targets, or the tunnel can set its own URLs", () => {
    let section = { community_lists: [ "youtube" ], destinations: "full:example.org\n.googlevideo.com" };
    t.eq(config_checks.check_urls(section, {}), [
        "https://www.youtube.com/robots.txt",
        "https://i.ytimg.com/vi/jNQXAC9IVRw/default.jpg",
        "https://redirector.googlevideo.com/report_mapping?di=no",
        "https://example.org/"
    ]);
    let override = "https://video.example.org/check?region=test&port=443";
    t.eq(config_checks.check_urls(section, { warp_check_url: [ override, override ] }), [ override ]);
    t.eq(config_checks.valid_check_url(override), true);
    t.eq(config_checks.valid_check_url("https://token@example.org/check"), false);
    t.eq(config_checks.check_urls({ destinations: "regex:.*\\.local$" }, {}), []);
});

function isolated_config() {
    warp.paths.dir = stub.tmpdir();
    let tunnels = {};
    let config = generator.build({ service_address: "192.168.1.1", warp_tunnels: tunnels });
    let instances = warp.isolate(config, tunnels, "test-password");
    for (let id, instance in instances)
        fs.writefile(warp.path(id), sprintf("%J\n", instance));
    return { config, instances };
}

t.test("only opted-in WARP tunnels get separate configurations with stable outbound tags", () => {
    let profile = { kind: "warp", warp_profile_id: "test-id", warp_profile_auth_token: "test-token", warp_profile_private_key: "test-key" };
    fixture.seed({ settings: fixture.settings(),
        section: [
            { ".name": "video", enabled: "1", action: "connection", community_lists: [ "youtube" ] },
            { ".name": "disabled", enabled: "0", action: "connection", community_lists: [ "youtube" ] }
        ],
        tunnel: [
            { ...profile, ".name": "first", name: "First", section: "video", warp_auto_recovery: "1" },
            { ...profile, ".name": "second", name: "Second", section: "video", warp_auto_recovery: "1", warp_check_url: "https://example.org/check" },
            { ...profile, ".name": "manual", name: "Manual", section: "video" },
            { ...profile, ".name": "inactive", name: "Inactive", section: "disabled", warp_auto_recovery: "1" }
        ]
    });
    let isolated = isolated_config();
    let config = isolated.config;
    let instances = isolated.instances;
    t.eq(keys(instances), [ "first", "second" ]);
    t.eq(q.tags(config.endpoints), [ "video/Manual" ]);
    for (let id, tunnel in instances) {
        let inbound = tunnel.inbounds[0];
        let outbound = q.outbound(config, tunnel.endpoints[0].tag);
        t.eq([ outbound.type, outbound.server, outbound.server_port, outbound.username, outbound.udp_over_tcp ],
            [ "socks", inbound.listen, inbound.listen_port, id, true ]);
    }
    t.ok(instances.first.inbounds[0].listen != instances.second.inbounds[0].listen);
    t.eq(q.inbound(config, "service-warp-dns-in").listen, "127.107.0.1");
    t.eq(q.route_rule(config, (rule) => rule.inbound == "service-warp-dns-in").action, "hijack-dns");
    t.eq(map(recovery.active_targets(keys(instances)), (target) => [ target.id, length(target.urls) ]),
        [ [ "first", 3 ], [ "second", 1 ] ]);
    instances.first.endpoints[0].profile.id = "unapplied";
    fs.writefile(warp.path("first"), sprintf("%J\n", instances.first));
    t.eq(map(recovery.active_targets(keys(instances)), (target) => target.id), [ "second" ]);
});

t.test("an HTTP check needs a successful transfer with an actual body over the tunnel's SOCKS proxy", () => {
    let target = { inbound: { listen: "127.107.0.3", listen_port: 4537,
        users: [ {}, { password: warp.probe_password("test-password", "old-profile") } ] } };
    let argv = recovery.probe_command(target, "https://example.org/health");
    t.eq(argv[index(argv, "--proxy") + 1], "socks5h://127.107.0.3:4537");
    t.eq(argv[index(argv, "--proxy-user") + 1], "probe:" + warp.probe_password("test-password", "old-profile"));
    t.ok(config_checks.check_password("old-profile") != config_checks.check_password("new-profile"));
    t.eq(argv[index(argv, "--noproxy") + 1], "");
    t.eq(recovery.received_body({ status: 0, stdout: "206 4096" }), true);
    t.eq(recovery.received_body({ status: 0, stdout: "204 0" }), false);
    t.eq(recovery.received_body({ status: 0, stdout: "200 0" }), false);
    t.eq(recovery.received_body({ status: 0, stdout: "403 1024" }), false);
    t.eq(recovery.received_body({ status: 18, stdout: "200 1024" }), false, "the body was truncated");
    t.eq(recovery.received_body({ status: 97, stdout: "000 0" }), false, "the proxy could not dial the service");
});

t.test("failures must repeat on one URL and a failed recovery is backed off", () => {
    let state = { failures: [], not_before: 0, retry: 300000 };
    for (let result in [ [ false, true ], [ true, false ], [ false, true ], [ false, true ] ])
        t.eq(recovery.observe(state, result, 0), -1);
    t.eq(recovery.observe(state, [ false, true ], 0), 0);
    state.not_before = 300000;
    state.retry = 600000;
    t.eq(recovery.observe(state, [ false, true ], 120000), -1);
    t.eq(recovery.observe(state, [ false, true ], 300000), 0);
    t.eq(recovery.observe(state, [ true, true ], 300001), -1);
    t.eq([ state.retry, state.not_before ], [ 300000, 0 ]);
});

t.test("automatic WARP obfuscation fits a plain WireGuard peer", () => {
    let values = amnezia.generate_warp();
    t.eq(amnezia.problem(values, amnezia.ONE_SIDED_KEYS), "");
    let settings = amnezia.object(values, amnezia.ONE_SIDED_KEYS);
    t.ok(settings.jc >= 3 && settings.jc <= 6);
    t.ok(length(settings.i1) > 0);
    t.eq(settings.s1, null);
});

t.test("recovery replaces only the verified instance and removes retired or failed caches", () => {
    for (let outcome in [ "saved", "empty", "stale", "interrupted" ]) {
        let settings = fixture.settings({ warp_profiles_via_proxy: "1", warp_profiles_via_proxy_section: "proxy" });
        fixture.seed({ settings,
            section: [
                { ".name": "video", enabled: "1", action: "connection", destinations: "example.org" },
                { ".name": "proxy", label: "Registration proxy", enabled: "1", action: "connection",
                    destinations: "other.example.org", outbound_jsons: [ "{\"type\":\"direct\"}" ] }
            ],
            tunnel: { ".name": "warp", kind: "warp", name: "WARP", section: "video", warp_auto_recovery: "1",
                warp_profile_id: "old-id", warp_profile_auth_token: "old-token", warp_profile_private_key: "old-key",
                warp_profile_license_key: "license", warp_port: "2408", amnezia_i2: "<r 2>" }
        });
        let config = isolated_config().config;
        let target = recovery.active_targets([ "warp" ])[0];
        let paths = { config: warp.paths.dir + "/forkop.uci", lock: warp.paths.dir + "/start.lock" };
        let path = warp.paths.dir + "/main.json";
        let main_config = sprintf("%J\n", config);
        fs.writefile(path, main_config);
        fs.writefile(paths.config, "same UCI settings");
        let old_cache = target.config.experimental.cache_file.path;
        fs.writefile(old_cache, "old cached profile");
        fs.mkdir(old_cache + ".rule-sets", 0700);
        fs.writefile(old_cache + ".rule-sets/profile", "old profile content");

        let switched = [];
        let trial_cache;
        health.sing_box_service_running = () => true;
        netstat.proc_socket_listening = () => true;
        warp.pid = () => 100 + length(switched);
        warp.apply = (id) => {
            t.eq(id, "warp");
            t.eq(fs.readfile(path), main_config);
            let config = json(fs.readfile(warp.path(id)));
            push(switched, config.endpoints[0].profile.id);
            if (outcome == "interrupted" && length(switched) == 2)
                return false;
            return true;
        };
        runtime.warp_profile = (values, timeout) => {
            t.eq(values, settings);
            t.ok(timeout > 0);
            if (outcome == "stale")
                fs.writefile(paths.config, "new UCI settings");
            return { id: "new-id", auth_token: "new-token", private_key: "new-key" };
        };
        exec.capture_parallel = (commands) => {
            let argv = commands[0];
            t.eq(argv[index(argv, "--proxy-user") + 1], "probe:" + warp.probe_password("test-password", "new-id"));
            t.eq(fs.stat(warp.path("warp") + ".previous")?.type, "file");
            fs.writefile(trial_cache, "candidate cache");
            fs.mkdir(trial_cache + ".rule-sets", 0700);
            fs.writefile(trial_cache + ".rule-sets/profile", "candidate profile content");
            return [ { status: 0, stdout: outcome == "saved" ? "200 64" : "200 0" } ];
        };
        runtime.check = (text) => {
            let candidate = json(text);
            t.eq(q.endpoint(candidate, "video/WARP").profile.license_key, "license");
            t.eq(q.endpoint(candidate, "video/WARP").profile.detour, "main-profile");
            t.eq(q.inbound(candidate, "warp-in").users[0].password, "test-password");
            t.eq(uci.get("forkop.warp.warp_profile_id"), "old-id");
            trial_cache = candidate.experimental.cache_file.path;
        };
        let ok = outcome == "saved";
        t.eq(recovery.recover(paths, { settings, config, path, main_config, uci_text: "same UCI settings" }, target), ok);
        if (outcome == "interrupted") {
            t.eq(fs.stat(warp.path("warp") + ".previous")?.type, "file");
            t.eq(recovery.settle("warp"), true);
        }
        t.eq(switched, { saved: [ "new-id" ], empty: [ "new-id", "old-id" ], stale: [],
            interrupted: [ "new-id", "old-id", "old-id" ] }[outcome]);
        t.eq(fs.stat(warp.path("warp") + ".previous"), null);
        t.eq(fs.stat(old_cache + ".rule-sets")?.type, ok ? null : "directory");
        if (trial_cache != null)
            t.eq(fs.stat(trial_cache + ".rule-sets")?.type, ok ? "directory" : null);
        t.eq(fs.readfile(path), main_config);
        uci.reset();
        t.eq(uci.get("forkop.warp.warp_profile_id"), ok ? "new-id" : "old-id");
        t.eq(uci.get("forkop.warp.warp_profile_auth_token"), ok ? "new-token" : "old-token");
        t.eq(uci.get("forkop.warp.warp_profile_license_key"), "license");
        t.eq(uci.get("forkop.warp.warp_port"), "2408");
        t.eq(uci.get("forkop.warp.amnezia_i2"), ok ? "" : "<r 2>");
    }
});

t.done();
