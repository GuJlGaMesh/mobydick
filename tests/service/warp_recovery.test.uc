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

t.test("watching a WARP tunnel creates a loopback route pinned to each opted-in tunnel", () => {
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
    let config = generator.build({ service_address: "192.168.1.1" });
    let tag = "service-warp-check-in";
    let inbound = q.inbound(config, tag);
    t.eq([ inbound.type, inbound.listen, inbound.listen_port ], [ "socks", "127.0.0.1", 4537 ]);
    t.eq(map(inbound.users, (user) => user.username), [ "first", "second" ]);
    t.eq(map(filter(config.route.rules, (rule) => rule.inbound == tag), (rule) => [ rule.auth_user, rule.action, rule.outbound ]), [
        [ "first", "route", "video/First" ], [ "second", "route", "video/Second" ], [ null, "reject", null ]
    ]);
    t.eq(map(recovery.active_targets(config), (target) => [ target.id, length(target.urls) ]), [ [ "first", 3 ], [ "second", 1 ] ]);
    config.endpoints[0].profile.id = "unapplied";
    t.eq(map(recovery.active_targets(config), (target) => target.id), [ "second" ]);
});

t.test("an HTTP check needs a successful transfer with an actual body over the tunnel's SOCKS proxy", () => {
    let target = { id: "warp_a", endpoint: { profile: { id: "old-profile" } } };
    let argv = recovery.probe_command(target, "https://example.org/health");
    t.eq(argv[index(argv, "--proxy") + 1], "socks5h://127.0.0.1:4537");
    t.eq(argv[index(argv, "--proxy-user") + 1], "warp_a:" + config_checks.check_password("old-profile"));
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

t.test("recovery probes with the trial profile and commits only its verified credentials and obfuscation", () => {
    for (let ok in [ true, false ]) {
        let settings = fixture.settings({ warp_profiles_via_proxy: "1", warp_profiles_via_proxy_section: "proxy" });
        fixture.seed({ settings,
            section: [
                { ".name": "video", enabled: "1", action: "connection", destinations: "example.org" },
                { ".name": "proxy", label: "Profile requests", enabled: "1", action: "connection",
                    destinations: "other.example.org", outbound_jsons: [ "{\"type\":\"direct\"}" ] }
            ],
            tunnel: { ".name": "warp", kind: "warp", name: "WARP", section: "video", warp_auto_recovery: "1",
                warp_profile_id: "old-id", warp_profile_auth_token: "old-token", warp_profile_private_key: "old-key",
                warp_profile_license_key: "license", warp_port: "2408", amnezia_i2: "<r 2>" }
        });
        let config = generator.build({ service_address: "192.168.1.1" });
        let target = recovery.active_targets(config)[0];
        let path = stub.tmpdir() + "/forkop.uci";
        fs.writefile(path, "same UCI settings");
        runtime.warp_profile = (values, timeout) => {
            t.eq(values, settings);
            t.ok(timeout > 0);
            return { id: "new-id", auth_token: "new-token", private_key: "new-key" };
        };
        exec.capture_parallel = (commands) => {
            let argv = commands[0];
            t.eq(argv[index(argv, "--proxy-user") + 1], "warp:" + config_checks.check_password("new-id"));
            return [ { status: 0, stdout: ok ? "200 64" : "200 0" } ];
        };
        let lifecycle = { paths: { config: path }, try_warp_config: (snapshot, text, verify) => {
            let candidate = json(text);
            t.eq(q.endpoint(candidate, "video/WARP").profile.license_key, "license");
            t.eq(q.endpoint(candidate, "video/WARP").profile.detour, "Profile requests");
            t.eq(q.inbound(candidate, "service-warp-check-in").users[0].password, config_checks.check_password("new-id"));
            t.eq(uci.get("forkop.warp.warp_profile_id"), "old-id");
            return verify();
        } };
        t.eq(recovery.recover(lifecycle, { settings, config, uci_text: "same UCI settings" }, target), ok);
        uci.reset();
        t.eq(uci.get("forkop.warp.warp_profile_id"), ok ? "new-id" : "old-id");
        t.eq(uci.get("forkop.warp.warp_profile_auth_token"), ok ? "new-token" : "old-token");
        t.eq(uci.get("forkop.warp.warp_profile_license_key"), "license");
        t.eq(uci.get("forkop.warp.warp_port"), "2408");
        t.eq(uci.get("forkop.warp.amnezia_i2"), ok ? "" : "<r 2>");
    }
});

t.done();
